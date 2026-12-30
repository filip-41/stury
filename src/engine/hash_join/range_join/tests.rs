use super::*;
use crate::engine::hash_join::asof_keys::{
    AsOfEntry16, AsOfEntry32, NANOS_PER_DAY, ScaledTolerance, decode_f64, encode_f64_non_nan,
    encode_i64, encode_order_key_u64, encode_order_key_u128, gather_packed_column, hash_eq_keys,
    project_f64_ceil_i128, project_f64_floor_i128, resolve_asof_key_domain,
    within_scalar_tolerance, within_tol_u64,
};
use crate::engine::hash_join::asof_sort::{
    ScatterBufs, lsd_radix_sort_16, lsd_radix_sort_24, lsd_radix_sort_32,
};
use crate::engine::pipeline::CollectBatchSink;
use crate::engine::test_util::{CancelAfterN, CancelAfterSink, FlagCancel, make_outline_utf8_col};
use crate::host::{InlineExecutor, MemSpillIo, NeverCancel};
use crate::ir::{AsofSpec, AsofTolerance, FrameInterval};
use crate::model::columnar::TimeUnit;
use core::sync::atomic::AtomicBool;

fn batch_of(cols: Vec<ColumnVector<'static>>, n: usize) -> OwnedBatch {
    VectorBatch::dense(cols, n, 0)
}

fn col_i64(v: Vec<i64>) -> ColumnVector<'static> {
    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(v))
}

fn col_i64_val(v: Vec<i64>, val: ValidityBitmap) -> ColumnVector<'static> {
    ColumnVector::with_validity(LogicalType::Int64, ColumnData::FlatI64(v), Some(val))
}

fn col_i32(v: Vec<i32>) -> ColumnVector<'static> {
    ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(v))
}

fn col_f64(v: Vec<f64>) -> ColumnVector<'static> {
    ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(v))
}

fn col_u64(v: Vec<u64>) -> ColumnVector<'static> {
    ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(v))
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

fn total_rows(batches: &[OwnedBatch]) -> usize {
    batches.iter().map(VectorBatch::len).sum()
}

fn dec38(value: i128, scale: i8) -> ScalarValue {
    ScalarValue::Decimal128 {
        value,
        precision: 38,
        scale,
    }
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
    assert_eq!(spilled, 0);
    assert_eq!(total_rows(&out), expected_rows);
    (out, pool)
}

#[test]
fn canonical_f64_encoding_unifies_zero_rejects_nan_and_roundtrips() {
    assert_eq!(encode_f64_non_nan(f64::NAN), None);
    assert_eq!(
        encode_f64_non_nan(f64::from_bits(0x7FF8_0000_0000_0001)),
        None
    );
    assert_eq!(
        encode_f64_non_nan(f64::from_bits(0xFFF8_1234_5678_9ABC)),
        None
    );
    let pos0 = encode_f64_non_nan(0.0).unwrap();
    let neg0 = encode_f64_non_nan(-0.0).unwrap();
    assert_eq!(pos0, neg0);
    assert_eq!(pos0, 0x8000_0000_0000_0000);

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
    for w in encs.windows(2) {
        assert!(w[0] <= w[1]);
    }
    assert!(encs[0] < encs[1]);
    assert!(encs[8] < encs[9]);
    for &f in &ordered {
        let e = encode_f64_non_nan(f).unwrap();
        assert_eq!(decode_f64(e), if f == 0.0 { 0.0 } else { f });
    }
}

#[test]
fn f64_to_i128_floor_ceil_exact_beyond_2p53() {
    let two53 = (1i64 << 53) as f64;
    assert_eq!(project_f64_floor_i128(two53), 1i128 << 53);
    assert_eq!(project_f64_ceil_i128(two53), 1i128 << 53);
    assert!(project_f64_floor_i128(two53) < i128::from((1i64 << 53) + 1));
    assert_eq!(project_f64_floor_i128(1.7), 1);
    assert_eq!(project_f64_ceil_i128(1.7), 2);
    assert_eq!(project_f64_floor_i128(-1.7), -2);
    assert_eq!(project_f64_ceil_i128(-1.7), -1);
    assert!(project_f64_floor_i128(f64::NEG_INFINITY) < i128::from(i64::MIN));
    assert!(project_f64_ceil_i128(f64::INFINITY) > i128::from(i64::MAX));
}

#[test]
fn decimal_tolerance_scales_atomically_and_u64_sub_overflow_free() {
    let d_ty = LogicalType::Decimal {
        precision: 10,
        scale: 2,
    };
    let (domain, tol) = resolve_asof_key_domain(&d_ty, &d_ty, Some(AsofTolerance::Int(5)));
    assert_eq!(domain, PhysicalKeyDomain::Decimal64 { scale: 2 });
    assert_eq!(tol, ScaledTolerance::U64(500));

    let hi = encode_i64(i64::MAX);
    let lo = encode_i64(i64::MIN);
    assert!(within_tol_u64::<false>(
        hi,
        lo,
        ScaledTolerance::U64(u64::MAX),
        PhysicalKeyDomain::Int64,
    ));
    assert!(!within_tol_u64::<false>(
        hi,
        lo,
        ScaledTolerance::U64(u64::MAX - 1),
        PhysicalKeyDomain::Int64,
    ));
    assert!(within_tol_u64::<true>(
        !lo,
        !hi,
        ScaledTolerance::U64(u64::MAX),
        PhysicalKeyDomain::Int64,
    ));
}

#[test]
fn lsd_radix_sorts_handle_presorted_random_and_ties() {
    let mut v16: Vec<AsOfEntry16> = (0u32..200)
        .map(|i| AsOfEntry16 {
            order_key: encode_i64(i64::from((i * 37) % 13)),
            eq_key32: (i * 11) % 5,
            row_ref: PackedRowRef::pack(0, i),
        })
        .collect();
    let mut exp16 = v16.clone();
    exp16.sort_by_key(|e| (e.eq_key32, e.order_key, e.row_ref.0));
    let mut s16 = Vec::new();
    lsd_radix_sort_16(&mut v16, &mut s16);
    assert_eq!(
        v16.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
        exp16.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
    );
    // Re-running on already-sorted data takes the pre-sorted fast path idempotently.
    lsd_radix_sort_16(&mut v16, &mut s16);
    assert_eq!(
        v16.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
        exp16.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
    );

    let mut v24: Vec<AsOfEntry24> = (0u32..200)
        .map(|i| AsOfEntry24 {
            eq_key_or_hash: u64::from((i * 13) % 7),
            order_key: encode_i64(i64::from((i * 41) % 17)),
            row_ref: PackedRowRef::pack(0, i),
            aux_tag: 0,
        })
        .collect();
    let mut exp24 = v24.clone();
    exp24.sort_by_key(|e| (e.eq_key_or_hash, e.order_key, e.row_ref.0));
    let mut s24 = Vec::new();
    lsd_radix_sort_24(&mut v24, &mut s24);
    assert_eq!(
        v24.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
        exp24.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
    );
    lsd_radix_sort_24(&mut v24, &mut s24);
    assert_eq!(
        v24.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
        exp24.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
    );

    let mut v32: Vec<AsOfEntry32> = (0u32..120)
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
    let mut exp32 = v32.clone();
    exp32.sort_by_key(|e| (e.eq_u64, e.order_hi, e.order_lo, e.row_ref.0));
    let mut s32 = Vec::new();
    lsd_radix_sort_32(&mut v32, &mut s32);
    assert_eq!(
        v32.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
        exp32.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
    );
    lsd_radix_sort_32(&mut v32, &mut s32);
    assert_eq!(
        v32.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
        exp32.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
    );
}

// (Int64 left, Float64 right) routes to Generic and matches exact values across all ops.
#[test]
fn mixed_int_left_float_right_routes_generic_and_matches_exact() {
    assert_eq!(
        resolve_asof_key_domain(&LogicalType::Int64, &LogicalType::Float64, None).0,
        PhysicalKeyDomain::Generic
    );
    let lb = vec![batch_of(vec![col_i64(vec![5])], 1)];
    let rb = vec![batch_of(vec![col_f64(vec![4.9, 4.1])], 2)];
    let budget = BudgetPool::new(usize::MAX, None);
    let run = |cmp: AsofCmp| -> Option<f64> {
        let spec = asof_spec(JoinKind::AsofLeft, false, 0, 0, cmp, None);
        let (out, _) = run_asof_collect(
            &lb,
            &[LogicalType::Int64],
            &rb,
            &[LogicalType::Float64],
            &spec,
            &budget,
            7,
        )
        .unwrap();
        match out[0].columns[1].slice_row_typed_scalar(0) {
            ScalarValue::Float64(f) => Some(f),
            ScalarValue::Null => None,
            other => panic!("unexpected {other:?}"),
        }
    };
    assert_eq!(run(AsofCmp::Ge), Some(4.9));
    assert_eq!(run(AsofCmp::Gt), Some(4.9));
    assert_eq!(run(AsofCmp::Le), None);
    assert_eq!(run(AsofCmp::Lt), None);
}

// Decimal64 with different scales rescales instead of taking unscaled FlatI64 fast path.
#[test]
fn decimal64_cross_scale_rescales() {
    let l_ty = LogicalType::Decimal {
        precision: 10,
        scale: 2,
    };
    let r_ty = LogicalType::Decimal {
        precision: 10,
        scale: 4,
    };
    let (dom, _) = resolve_asof_key_domain(&l_ty, &r_ty, None);
    assert_eq!(dom, PhysicalKeyDomain::Decimal64 { scale: 4 });
    let lc = ColumnVector::new(l_ty.clone(), ColumnData::FlatI64(vec![100])); // 1.00
    let rc = ColumnVector::new(r_ty.clone(), ColumnData::FlatI64(vec![200])); // 0.0200
    assert_eq!(encode_order_key_u64(&lc, 0, dom), Some(encode_i64(10_000)));
    assert_eq!(encode_order_key_u64(&rc, 0, dom), Some(encode_i64(200)));

    let lb = vec![batch_of(vec![lc], 1)];
    let rb = vec![batch_of(vec![rc], 1)];
    let spec = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let budget = BudgetPool::new(usize::MAX, None);
    let (out, _) = run_asof_collect(&lb, &[l_ty], &rb, &[r_ty], &spec, &budget, 11).unwrap();
    assert_eq!(total_rows(&out), 1);
}

// Cross-type hash_eq_keys matches hash_col_row across equal logical values.
#[test]
fn hash_eq_keys_cross_type_parity() {
    let seed = 0x1234_5678_9abc_def0;
    let check = |a: ColumnVector<'static>, b: ColumnVector<'static>| {
        let ba = batch_of(vec![a], 1);
        let bb = batch_of(vec![b], 1);
        assert_eq!(
            hash_eq_keys(&ba, 0, &[0], seed),
            hash_eq_keys(&bb, 0, &[0], seed)
        );
    };
    check(
        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42])),
        ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(vec![42.0])),
    );
    check(
        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42])),
        ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(vec![42])),
    );
    check(
        ColumnVector::new(
            LogicalType::Decimal {
                precision: 10,
                scale: 2,
            },
            ColumnData::FlatI64(vec![150]),
        ),
        ColumnVector::new(
            LogicalType::Decimal {
                precision: 10,
                scale: 4,
            },
            ColumnData::FlatI64(vec![15_000]),
        ),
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
    let mut vc = VariantColumn::with_capacity(1);
    let mut raw = Vec::new();
    crate::model::columnar::variant_enc::encode_scalar(&mut raw, &ScalarValue::Int64(42));
    vc.values.push(StringView::try_new_inline(&raw).unwrap());
    check(
        ColumnVector::new(LogicalType::Variant, ColumnData::Variant(Box::new(vc))),
        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42])),
    );
    check(
        ColumnVector::new(
            LogicalType::Decimal {
                precision: 10,
                scale: 2,
            },
            ColumnData::FlatI64(vec![150]),
        ),
        ColumnVector::new(
            LogicalType::Decimal {
                precision: 10,
                scale: 2,
            },
            ColumnData::Constant {
                value: ScalarValue::Decimal128 {
                    value: 150,
                    precision: 10,
                    scale: 2,
                },
                len: 1,
            },
        ),
    );
}

// execute_asof_spilled handles Exact32 equality keys (Int32 / Date32 / Bool).
#[test]
fn spilled_exact32_keys() {
    let n = 64usize;
    let l_i32: Vec<i32> = (0..n as i32).map(|i| i % 4).collect();
    let l_ts: Vec<i64> = (0..n as i64).map(|i| i * 10).collect();
    let r_i32: Vec<i32> = (0..n as i32).map(|i| i % 4).collect();
    let r_ts: Vec<i64> = (0..n as i64).map(|i| i * 10 - 5).collect();

    let run_case = |eq_ty: LogicalType, l_eq: ColumnData<'static>, r_eq: ColumnData<'static>| {
        let lb = vec![batch_of(
            vec![
                ColumnVector::new(eq_ty.clone(), l_eq),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_ts.clone())),
            ],
            n,
        )];
        let rb = vec![batch_of(
            vec![
                ColumnVector::new(eq_ty.clone(), r_eq),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_ts.clone())),
            ],
            n,
        )];
        let schema = [eq_ty, LogicalType::Int64];
        let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![0], vec![0]);
        spec.asof = Some(AsofSpec {
            left_col: 1,
            right_col: 1,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let spill_io = Arc::new(MemSpillIo::new(4 << 20));
        let tight = BudgetPool::new(512, Some(spill_io));
        let (out, spilled) =
            run_asof_collect(&lb, &schema, &rb, &schema, &spec, &tight, 99).unwrap();
        assert!(spilled > 0);
        assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), n);
    };
    run_case(
        LogicalType::Int32,
        ColumnData::FlatI32(l_i32.clone()),
        ColumnData::FlatI32(r_i32.clone()),
    );
    run_case(
        LogicalType::Date32,
        ColumnData::FlatI32(l_i32),
        ColumnData::FlatI32(r_i32),
    );
    let l_b: Vec<u8> = (0..n).map(|i| (i & 1) as u8).collect();
    run_case(
        LogicalType::Bool,
        ColumnData::FlatBool(l_b.clone()),
        ColumnData::FlatBool(l_b),
    );
}

// WideI128 overflow routes to Generic and extreme scale deltas don't panic.
#[test]
fn wide_decimal_overflow_and_scale_delta() {
    let d30_0 = LogicalType::Decimal {
        precision: 30,
        scale: 0,
    };
    let d30_15 = LogicalType::Decimal {
        precision: 30,
        scale: 15,
    };
    assert_eq!(
        resolve_asof_key_domain(&d30_0, &d30_15, None).0,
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

// Date32 stays on Date32Days for > u64::MAX day tolerances; Timestamp64 large intervals scale to u128 nanos.
#[test]
fn temporal_u128_tolerance_scaling() {
    let huge_days = i128::from(u64::MAX) + 1;
    let (dom, tol) = resolve_asof_key_domain(
        &LogicalType::Date32,
        &LogicalType::Date32,
        Some(AsofTolerance::Int(huge_days)),
    );
    assert_eq!(dom, PhysicalKeyDomain::Date32Days);
    assert_eq!(tol, ScaledTolerance::None);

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
    let exp_ns = (i128::from(i32::MAX) * NANOS_PER_DAY) as u128;
    assert_eq!(ttol, ScaledTolerance::U128(exp_ns));
}

// Absent stays distinct from Null in gather_packed_column and execute_asof_spilled.
#[test]
fn absent_preserved_in_gather_and_spill() {
    let mut val = ValidityBitmap::all_valid(2);
    val.set_null(0);
    val.set_null(1);
    let mut abs = Box::new(ValidityBitmap::all_null(2));
    abs.set_valid(0);
    let col = ColumnVector::with_validity_and_absent(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![0, 0]),
        Some(val),
        Some(abs),
    );
    let b = batch_of(vec![col], 2);
    let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
    let cache = ArenaGatherCache::new(&arena, &[LogicalType::Int64]);
    let gathered = gather_packed_column(
        &cache,
        0,
        &LogicalType::Int64,
        &[PackedRowRef::pack(0, 0), PackedRowRef::pack(0, 1)],
        None,
    )
    .unwrap();
    assert!(gathered.is_absent(0));
    assert!(!gathered.is_absent(1));
    assert!(!gathered.is_valid(1));

    // Spilled ASOF preserves right-side Absent.
    let l_b = vec![batch_of(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![10]),
        )],
        1,
    )];
    let mut r_abs_val = ValidityBitmap::all_valid(1);
    r_abs_val.set_null(0);
    let r_abs_bm = Box::new(ValidityBitmap::all_valid(1));
    let r_b = vec![batch_of(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![5])),
            ColumnVector::with_validity_and_absent(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![0]),
                Some(r_abs_val),
                Some(r_abs_bm),
            ),
        ],
        1,
    )];
    let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
    spec.asof = Some(AsofSpec {
        left_col: 0,
        right_col: 0,
        cmp: AsofCmp::Ge,
        tolerance: None,
    });
    let spill_io = Arc::new(MemSpillIo::new(4 << 20));
    let tight = BudgetPool::new(16, Some(spill_io));
    let (out, spilled) = run_asof_collect(
        &l_b,
        &[LogicalType::Int64],
        &r_b,
        &[LogicalType::Int64, LogicalType::Int64],
        &spec,
        &tight,
        3,
    )
    .unwrap();
    assert!(spilled > 0);
    assert!(out[0].columns[2].is_absent(0));
}

// ScatterBufs handles num_parts == 1 cleanly without shift overflow.
#[test]
fn scatter_bufs_single_partition() {
    let mut sb = ScatterBufs::new(1, 0u32, 8);
    sb.push(0xFFFF_FFFF, 7);
    sb.push(42, 9);
    let parts = sb.finish();
    assert_eq!(parts, vec![vec![7, 9]]);
}

// splat_packed_row shares one backing buffer for out-of-line StringView & Variant.
#[test]
fn splat_packed_row_shares_out_of_line_buffer() {
    let long_s = "abcdefghijklmnopqrstuvwxyz_0123456789";
    let bk = BufferBacking::from_vec_with_budget(long_s.as_bytes().to_vec(), None).unwrap();
    let mut bufs = BufferBackingList::new();
    let _ = bufs.push(bk);
    let sv = StringView::new_outline(long_s.as_bytes(), 0, 0);
    let col = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: vec![sv],
            buffers: bufs,
        },
    );
    let b = batch_of(vec![col], 1);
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
    if let ColumnData::StringView { views, buffers } = &out.data {
        assert_eq!(buffers.len(), 1);
        assert_eq!(buffers.as_slice()[0].len(), long_s.len());
        assert_eq!(views.len(), 64);
        assert_eq!(views[63].as_bytes(buffers.as_slice()), long_s.as_bytes());
    } else {
        panic!("expected StringView");
    }
}

// PinnedBatchArena compacts non-monotonic or duplicate selection vectors.
#[test]
fn pinned_batch_arena_compacts_unsorted_sel() {
    let mut b = batch_of(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![10, 20, 30]),
        )],
        3,
    );
    b.sel = Some(vec![2, 0, 2]);
    let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
    assert!(arena.batch(0).sel.is_none());
    assert_eq!(arena.batch(0).raw_len, 3);
}

// Tier 3 collision subgroup splitting handles distinct keys with identical hash.
#[test]
fn tier32_forced_hash_collision_splits_subgroups() {
    let lb = vec![batch_of(
        vec![
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: vec![
                        StringView::try_new_inline(b"aaa").unwrap(),
                        StringView::try_new_inline(b"bbb").unwrap(),
                    ],
                    buffers: BufferBackingList::new(),
                },
            ),
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 20,
                    scale: 0,
                },
                ColumnData::FlatI128(vec![10, 10]),
            ),
        ],
        2,
    )];
    let rb = vec![batch_of(
        vec![
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: vec![
                        StringView::try_new_inline(b"bbb").unwrap(),
                        StringView::try_new_inline(b"aaa").unwrap(),
                    ],
                    buffers: BufferBackingList::new(),
                },
            ),
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 20,
                    scale: 0,
                },
                ColumnData::FlatI128(vec![5, 8]),
            ),
        ],
        2,
    )];
    let l_arena = PinnedBatchArena::from_batches(&lb).unwrap();
    let r_arena = PinnedBatchArena::from_batches(&rb).unwrap();
    let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![0], vec![0]);
    let asof = AsofSpec {
        left_col: 1,
        right_col: 1,
        cmp: AsofCmp::Ge,
        tolerance: None,
    };
    spec.asof = Some(asof);
    // Force identical eq_u64 AND identical aux_tag so only exact subgroup split saves it!
    let lp = vec![
        AsOfEntry32 {
            eq_u64: 1,
            order_hi: 0,
            order_lo: 10,
            row_ref: PackedRowRef::pack(0, 0),
            aux_tag: 7,
        },
        AsOfEntry32 {
            eq_u64: 1,
            order_hi: 0,
            order_lo: 10,
            row_ref: PackedRowRef::pack(0, 1),
            aux_tag: 7,
        },
    ];
    let rp = vec![
        AsOfEntry32 {
            eq_u64: 1,
            order_hi: 0,
            order_lo: 8,
            row_ref: PackedRowRef::pack(0, 1),
            aux_tag: 7,
        },
        AsOfEntry32 {
            eq_u64: 1,
            order_hi: 0,
            order_lo: 5,
            row_ref: PackedRowRef::pack(0, 0),
            aux_tag: 7,
        },
    ];
    let mut out = Vec::new();
    super::super::asof_join::merge_slice_32_for_test(
        &lp, &rp, &l_arena, &r_arena, &spec, asof, &mut out,
    );
    out.sort_unstable_by_key(|p| p.0.0);
    assert_eq!(out.len(), 2);
    // "aaa" (row 0) matches "aaa" (row 1); "bbb" (row 1) matches "bbb" (row 0).
    assert_eq!(out[0].1.unpack().1, 1);
    assert_eq!(out[1].1.unpack().1, 0);
}

// gallop_advance_ge handles exact threshold distances 15, 16, 17 and len 17, 18.
#[test]
fn gallop_advance_ge_threshold_boundaries() {
    for len in [17usize, 18, 32, 64] {
        let data: Vec<usize> = (0..len).collect();
        for target in [0usize, 15, 16, 17, len - 1, len] {
            if target > len {
                continue;
            }
            assert_eq!(
                gallop_advance_ge(&data, 0, |&x| x < target),
                target,
                "len={len}, target={target}"
            );
        }
    }
    // Non-zero start with distances 15, 16, 17.
    let data: Vec<usize> = (0..30).collect();
    for dist in [15usize, 16, 17] {
        assert_eq!(gallop_advance_ge(&data, 5, |&x| x < 5 + dist), 5 + dist);
    }
}

// execute_asof_spilled trims ValidityBitmap and absent bitmaps to exact row count.
#[test]
fn spilled_flush_truncates_bitmaps_to_batch_len() {
    // 4 left rows: 10 (matches r=5 valid), 20 (matches r=15 NULL), 30 (matches r=25 Absent),
    // and 1 (no right match -> NULL).
    let l_b = vec![batch_of(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![10, 20, 30, 1]),
        )],
        4,
    )];
    let mut r_val = ValidityBitmap::all_valid(3);
    r_val.set_null(1);
    r_val.set_null(2);
    let mut r_abs = Box::new(ValidityBitmap::all_null(3));
    r_abs.set_valid(2);
    let r_b = vec![batch_of(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![5, 15, 25])),
            ColumnVector::with_validity_and_absent(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![99, 0, 0]),
                Some(r_val),
                Some(r_abs),
            ),
        ],
        3,
    )];
    let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
    spec.asof = Some(AsofSpec {
        left_col: 0,
        right_col: 0,
        cmp: AsofCmp::Ge,
        tolerance: None,
    });
    let spill_io = Arc::new(MemSpillIo::new(4 << 20));
    let tight = BudgetPool::new(16, Some(spill_io));
    let (out, spilled) = run_asof_collect(
        &l_b,
        &[LogicalType::Int64],
        &r_b,
        &[LogicalType::Int64, LogicalType::Int64],
        &spec,
        &tight,
        11,
    )
    .unwrap();
    assert!(spilled > 0);
    assert_eq!(out.len(), 1);
    let b = &out[0];
    assert_eq!(b.len(), 4);
    assert_eq!(b.columns[2].validity().map(ValidityBitmap::len), Some(4));
    assert_eq!(b.columns[2].absent().map(ValidityBitmap::len), Some(4));
    // COUNT(r.col) over non-null, non-absent rows must be 1 (only row with r=5).
    let count_r_col = (0..b.len()).filter(|&i| b.columns[2].is_valid(i)).count();
    assert_eq!(count_r_col, 1);
    assert_eq!(b.columns[2].validity().unwrap().count_valid(), 1);
    assert_eq!(b.columns[2].absent().unwrap().count_valid(), 1);
}

// within_scalar_tolerance handles Date32/Timestamp64 and exact numeric precision.
#[test]
fn within_scalar_tolerance_temporal_and_exact_numeric() {
    let ts = |ticks: i64, unit: TimeUnit| ScalarValue::Timestamp64 {
        ticks,
        tz_id: 0,
        unit,
    };
    let d10 = |value: i128, scale: i8| ScalarValue::Decimal128 {
        value,
        precision: 10,
        scale,
    };
    let two_pow_63 = 9_223_372_036_854_775_808.0_f64;
    let cases = [
        // Date32 (days when !date_as_nanos, nanos when date_as_nanos).
        (
            ScalarValue::Date32(12),
            ScalarValue::Date32(10),
            AsofTolerance::Int(2),
            false,
            true,
        ),
        (
            ScalarValue::Date32(13),
            ScalarValue::Date32(10),
            AsofTolerance::Int(2),
            false,
            false,
        ),
        (
            ScalarValue::Date32(11),
            ts(10 * NANOS_PER_DAY as i64, TimeUnit::Nanosecond),
            AsofTolerance::Int(NANOS_PER_DAY),
            true,
            true,
        ),
        (
            ScalarValue::Date32(11),
            ts(10 * NANOS_PER_DAY as i64, TimeUnit::Nanosecond),
            AsofTolerance::Int(NANOS_PER_DAY - 1),
            true,
            false,
        ),
        // Timestamp64 with Float tolerance.
        (
            ts(105, TimeUnit::Millisecond),
            ts(100, TimeUnit::Millisecond),
            AsofTolerance::Float(5_000_000.0),
            true,
            true,
        ),
        // Exact Int64 / UInt64 / Int128 precision above 2^53.
        (
            ScalarValue::Int64(i64::MAX),
            ScalarValue::Int64(i64::MAX - 1),
            AsofTolerance::Int(0),
            false,
            false,
        ),
        (
            ScalarValue::Int64(i64::MAX),
            ScalarValue::Int64(i64::MAX - 1),
            AsofTolerance::Int(1),
            false,
            true,
        ),
        (
            ScalarValue::UInt64(u64::MAX),
            ScalarValue::UInt64(u64::MAX - 1),
            AsofTolerance::Int(0),
            false,
            false,
        ),
        (
            ScalarValue::UInt64(u64::MAX),
            ScalarValue::UInt64(u64::MAX - 1),
            AsofTolerance::Int(1),
            false,
            true,
        ),
        (
            ScalarValue::Int128(i128::MAX),
            ScalarValue::Int128(i128::MAX - 1),
            AsofTolerance::Int(0),
            false,
            false,
        ),
        (
            ScalarValue::Int128(i128::MAX),
            ScalarValue::Int128(i128::MAX - 5),
            AsofTolerance::Int(5),
            false,
            true,
        ),
        (
            ScalarValue::Int128(i128::MAX),
            ScalarValue::Int128(i128::MIN),
            AsofTolerance::Int(i128::MAX),
            false,
            false,
        ),
        // Cross-scale Decimal128 (both fitting and overflowing scale-up).
        (
            d10(1500, 2),
            d10(100, 1),
            AsofTolerance::Int(5),
            false,
            true,
        ),
        (
            d10(1501, 2),
            d10(100, 1),
            AsofTolerance::Int(5),
            false,
            false,
        ),
        (
            dec38(10_000_000_000_000_000_000_000_000_000_000_000_001, 1),
            dec38(1_000_000_000_000_000_000_000_000_000_000_000_000, 0),
            AsofTolerance::Int(0),
            false,
            false,
        ),
        // Decimal128 vs Int64.
        (
            d10(1001, 2),
            ScalarValue::Int64(9),
            AsofTolerance::Int(1),
            false,
            false,
        ),
        (
            d10(1000, 2),
            ScalarValue::Int64(9),
            AsofTolerance::Int(1),
            false,
            true,
        ),
        // Float64(2^63) vs Int64(i64::MAX) with Int(0) must be false (not rounded equal).
        (
            ScalarValue::Float64(two_pow_63),
            ScalarValue::Int64(i64::MAX),
            AsofTolerance::Int(0),
            false,
            false,
        ),
        (
            ScalarValue::Float64(two_pow_63),
            ScalarValue::Int64(i64::MAX),
            AsofTolerance::Int(1),
            false,
            true,
        ),
    ];
    for (a, b, tol, ns, exp) in cases {
        assert_eq!(within_scalar_tolerance(&a, &b, tol, ns), exp);
    }
}

// eq_rows_exact distinguishes Utf8("abc") from Binary(b"abc").
#[test]
fn eq_rows_exact_checks_logical_type_for_string_view() {
    let l_b = vec![batch_of(
        vec![ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![StringView::try_new_inline(b"abc").unwrap()],
                buffers: BufferBackingList::new(),
            },
        )],
        1,
    )];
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
    let r_utf8 = vec![batch_of(
        vec![ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![StringView::try_new_inline(b"abc").unwrap()],
                buffers: BufferBackingList::new(),
            },
        )],
        1,
    )];
    let la = PinnedBatchArena::from_batches(&l_b).unwrap();
    let ra_bin = PinnedBatchArena::from_batches(&r_bin).unwrap();
    let ra_utf8 = PinnedBatchArena::from_batches(&r_utf8).unwrap();
    assert!(!eq_rows_exact(
        &la,
        PackedRowRef::pack(0, 0),
        &[0],
        &ra_bin,
        PackedRowRef::pack(0, 0),
        &[0],
        &[false],
        crate::ir::CmpMode::Sql3vl,
    ));
    assert!(eq_rows_exact(
        &la,
        PackedRowRef::pack(0, 0),
        &[0],
        &ra_utf8,
        PackedRowRef::pack(0, 0),
        &[0],
        &[false],
        crate::ir::CmpMode::Sql3vl,
    ));
}

// multi-run k-way spill merge (> BATCH_SIZE rows) with cross-run tie-breaking.
#[test]
fn multi_run_kway_spill_tie_breaking_ge_vs_le() {
    let total = 2 * BATCH_SIZE + 17; // 4,113 rows -> 3 spill runs (2048 + 2048 + 17).
    let n_cols = 16usize; // 16 * 8 + 16 = 144 B/row -> run_cap clamps to BATCH_SIZE.
    let r_schema = vec![LogicalType::Int64; n_cols];
    let mut r_batches = Vec::new();
    let mut placed = 0usize;
    while placed < total {
        let chunk = (total - placed).min(BATCH_SIZE);
        let mut cols = Vec::with_capacity(n_cols);
        let mut keys = Vec::with_capacity(chunk);
        let mut tags = Vec::with_capacity(chunk);
        for i in 0..chunk {
            let g = placed + i;
            // Place duplicate tie key `1000` in run 0 (g=5), run 1 (g=2053), and run 2 (g=4101).
            if g == 5 || g == BATCH_SIZE + 5 || g == 2 * BATCH_SIZE + 5 {
                keys.push(1000i64);
                tags.push(g as i64);
            } else {
                // Scramble keys across runs so BinaryHeap must interleave all 3 runs.
                keys.push(((g * 17) % 5000) as i64 * 2);
                tags.push(-(g as i64));
            }
        }
        cols.push(ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(keys),
        ));
        cols.push(ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(tags),
        ));
        for _ in 2..n_cols {
            cols.push(ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![0i64; chunk]),
            ));
        }
        r_batches.push(batch_of(cols, chunk));
        placed += chunk;
    }
    let l_b = vec![batch_of(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![1000]),
        )],
        1,
    )];

    // Ge: ties break to LAST physical row across runs (run 2: tag = 2 * BATCH_SIZE + 5).
    let mut spec_ge = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
    spec_ge.asof = Some(AsofSpec {
        left_col: 0,
        right_col: 0,
        cmp: AsofCmp::Ge,
        tolerance: None,
    });
    let spill_io = Arc::new(MemSpillIo::new(16 << 20));
    let tight = BudgetPool::new(16, Some(spill_io));
    let (out_ge, spilled_ge) = run_asof_collect(
        &l_b,
        &[LogicalType::Int64],
        &r_batches,
        &r_schema,
        &spec_ge,
        &tight,
        23,
    )
    .unwrap();
    assert!(spilled_ge > 0);
    assert_eq!(out_ge.len(), 1);
    assert_eq!(out_ge[0].len(), 1);
    assert_eq!(
        out_ge[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Int64((2 * BATCH_SIZE + 5) as i64)
    );

    // Le: ties break to FIRST physical row across runs (run 0: tag = 5).
    let mut spec_le = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
    spec_le.asof = Some(AsofSpec {
        left_col: 0,
        right_col: 0,
        cmp: AsofCmp::Le,
        tolerance: None,
    });
    let (out_le, spilled_le) = run_asof_collect(
        &l_b,
        &[LogicalType::Int64],
        &r_batches,
        &r_schema,
        &spec_le,
        &tight,
        23,
    )
    .unwrap();
    assert!(spilled_le > 0);
    assert_eq!(out_le.len(), 1);
    assert_eq!(out_le[0].len(), 1);
    assert_eq!(
        out_le[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Int64(5)
    );
}

#[test]
fn dictionary_null_and_absent_preserved_in_gather_splat_and_spill() {
    use crate::model::columnar::DictKeys;
    let mut v_val = ValidityBitmap::all_valid(3);
    v_val.set_null(1);
    v_val.set_null(2);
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
    let dict_col = ColumnVector::new(
        dict_ty.clone(),
        ColumnData::Dictionary {
            keys: DictKeys::U16(vec![0, 1, 2]),
            values: dict_vals,
        },
    );
    let b = batch_of(vec![dict_col.clone()], 3);
    let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
    let cache = ArenaGatherCache::new(&arena, &[LogicalType::Int64]);

    // gather_packed_column preserves valid, Null, and Absent from Dictionary values.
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
    assert_eq!(gathered.slice_row_typed_scalar(0), ScalarValue::Int64(42));
    assert!(!gathered.is_valid(1) && !gathered.is_absent(1));
    assert!(gathered.is_absent(2));

    // splat_packed_row preserves Null and Absent from Dictionary values.
    let splat_null = splat_packed_row(
        &arena,
        0,
        &LogicalType::Int64,
        PackedRowRef::pack(0, 1),
        4,
        None,
    )
    .unwrap();
    assert!(!splat_null.is_valid(0) && !splat_null.is_absent(3));
    let splat_abs = splat_packed_row(
        &arena,
        0,
        &LogicalType::Int64,
        PackedRowRef::pack(0, 2),
        4,
        None,
    )
    .unwrap();
    assert!(splat_abs.is_absent(0) && splat_abs.is_absent(3));

    // execute_asof_spilled preserves Dictionary Null and Absent on left side.
    let lb = vec![batch_of(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10, 20, 30])),
            dict_col,
        ],
        3,
    )];
    let rb = vec![batch_of(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![5, 15, 25]),
        )],
        3,
    )];
    let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
    spec.asof = Some(AsofSpec {
        left_col: 0,
        right_col: 0,
        cmp: AsofCmp::Ge,
        tolerance: None,
    });
    let spill_io = Arc::new(MemSpillIo::new(4 << 20));
    let tight = BudgetPool::new(16, Some(spill_io));
    let (out, spilled) = run_asof_collect(
        &lb,
        &[LogicalType::Int64, dict_ty],
        &rb,
        &[LogicalType::Int64],
        &spec,
        &tight,
        31,
    )
    .unwrap();
    assert!(spilled > 0);
    assert_eq!(out[0].len(), 3);
    assert_eq!(
        out[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(42)
    );
    assert!(!out[0].columns[1].is_valid(1) && !out[0].columns[1].is_absent(1));
    assert!(out[0].columns[1].is_absent(2));
}

#[test]
fn float_tolerance_exact_above_2p53() {
    let ts_ns = |ticks: i64| ScalarValue::Timestamp64 {
        ticks,
        tz_id: 0,
        unit: TimeUnit::Nanosecond,
    };
    let t0 = 1_700_000_000_000_000_000i64;
    let t127 = 1_700_000_000_000_000_127i64;
    let t128 = 1_700_000_000_000_000_128i64;
    let t200 = 1_700_000_000_000_000_200i64;

    // within_tol_u64
    let ts_dom = PhysicalKeyDomain::Timestamp64 {
        unit: TimeUnit::Nanosecond,
    };
    assert!(within_tol_u64::<false>(
        encode_i64(t128),
        encode_i64(t127),
        ScaledTolerance::Float(100.0),
        ts_dom,
    ));
    assert!(!within_tol_u64::<false>(
        encode_i64(t200),
        encode_i64(t0),
        ScaledTolerance::Float(100.0),
        ts_dom,
    ));
    // Int64 > 2^53
    let i_hi = (1i64 << 54) + 3;
    let i_lo = (1i64 << 54) + 1;
    assert!(!within_tol_u64::<false>(
        encode_i64(i_hi),
        encode_i64(i_lo),
        ScaledTolerance::Float(1.0),
        PhysicalKeyDomain::Int64,
    ));
    assert!(within_tol_u64::<false>(
        encode_i64(i_hi),
        encode_i64(i_lo),
        ScaledTolerance::Float(2.0),
        PhysicalKeyDomain::Int64,
    ));
    // UInt64 > 2^53
    let u_hi = u64::MAX;
    let u_lo = u64::MAX - 2;
    assert!(!within_tol_u64::<false>(
        u_hi,
        u_lo,
        ScaledTolerance::Float(1.0),
        PhysicalKeyDomain::UInt64,
    ));
    assert!(within_tol_u64::<false>(
        u_hi,
        u_lo,
        ScaledTolerance::Float(2.0),
        PhysicalKeyDomain::UInt64,
    ));

    // within_scalar_tolerance
    assert!(within_scalar_tolerance(
        &ts_ns(t128),
        &ts_ns(t127),
        AsofTolerance::Float(100.0),
        true,
    ));
    assert!(!within_scalar_tolerance(
        &ts_ns(t200),
        &ts_ns(t0),
        AsofTolerance::Float(100.0),
        true,
    ));
    assert!(!within_scalar_tolerance(
        &ScalarValue::Int64(i_hi),
        &ScalarValue::Int64(i_lo),
        AsofTolerance::Float(1.0),
        false,
    ));
    assert!(!within_scalar_tolerance(
        &ScalarValue::UInt64(u_hi),
        &ScalarValue::UInt64(u_lo),
        AsofTolerance::Float(1.0),
        false,
    ));
}

#[test]
fn negative_scale_decimal128_tolerance_fallback() {
    let d10 = |value: i128, scale: i8| ScalarValue::Decimal128 {
        value,
        precision: 10,
        scale,
    };
    for (a, b, tol, exp) in [
        (dec38(5, 38), d10(0, -1), AsofTolerance::Int(1), true),
        (dec38(100, 0), d10(0, -1), AsofTolerance::Int(1), false),
        (dec38(-5, 38), d10(-1, -1), AsofTolerance::Int(9), false),
        (dec38(-5, 38), d10(-1, -1), AsofTolerance::Int(10), true),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol, false), exp);
    }
}

#[test]
fn splat_packed_row_variant_inline_outline_and_per_row_meta() {
    use crate::model::columnar::variant_enc::encode_scalar;
    // Build two distinct valid non-empty Variant metadata headers to force PerRow storage.
    let meta_a: [u8; 5] = [0x01, 0x01, 0x00, 0x01, b'a'];
    let meta_b: [u8; 5] = [0x01, 0x01, 0x00, 0x01, b'b'];
    let mut raw_inline = Vec::new();
    encode_scalar(&mut raw_inline, &ScalarValue::Int64(77));
    let long_str = "variant_outline_payload_0123456789_abcdef";
    let mut raw_outline = Vec::new();
    encode_scalar(&mut raw_outline, &ScalarValue::Utf8(long_str.into()));
    assert!(raw_outline.len() > 12);

    let mut vc = VariantColumn::with_capacity(2);
    let bk = BufferBacking::from_vec_with_budget(raw_outline.clone(), None).unwrap();
    let _ = vc.buffers.push(bk);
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

    let s_inline = splat_packed_row(
        &arena,
        0,
        &LogicalType::Variant,
        PackedRowRef::pack(0, 0),
        8,
        None,
    )
    .unwrap();
    if let ColumnData::Variant(out_vc) = &s_inline.data {
        assert_eq!(out_vc.meta_for_row(7), &meta_a);
        assert_eq!(out_vc.slice_row_typed_scalar(7), ScalarValue::Int64(77));
    } else {
        panic!("expected Variant");
    }

    let s_outline = splat_packed_row(
        &arena,
        0,
        &LogicalType::Variant,
        PackedRowRef::pack(0, 1),
        8,
        None,
    )
    .unwrap();
    if let ColumnData::Variant(out_vc) = &s_outline.data {
        assert_eq!(out_vc.meta_for_row(7), &meta_b);
        assert_eq!(out_vc.buffers.len(), 1);
        assert_eq!(
            out_vc.slice_row_typed_scalar(7),
            ScalarValue::Utf8(long_str.into())
        );
    } else {
        panic!("expected Variant");
    }
}

#[test]
fn semi_and_anti_between_overlapping_intervals() {
    let lb = vec![batch_of(vec![col_i64(vec![1, 5, 10, 15, 25])], 5)];
    let rb = vec![batch_of(
        vec![col_i64(vec![3, 6, 12]), col_i64(vec![11, 14, 16])],
        3,
    )];
    let range = between_spec(0, 0, 1);
    let budget = BudgetPool::new(usize::MAX, None);
    let run = |kind: JoinKind| -> Vec<i64> {
        let batches = run_range_collect(
            &lb,
            &[LogicalType::Int64],
            &rb,
            &[LogicalType::Int64, LogicalType::Int64],
            &JoinSpec::new(kind, vec![], vec![]),
            range,
            &budget,
            17,
        )
        .unwrap();
        let mut vals: Vec<i64> = batches
            .into_iter()
            .flat_map(|b| {
                (0..b.len()).map(move |i| match b.columns[0].slice_row_typed_scalar(i) {
                    ScalarValue::Int64(v) => v,
                    other => panic!("unexpected {other:?}"),
                })
            })
            .collect();
        vals.sort_unstable();
        vals
    };
    // Matched: 5 (in [3,11]), 10 (in [3,11] & [6,14]), 15 (in [12,16]). Unmatched: 1, 25.
    assert_eq!(run(JoinKind::Semi), vec![5, 10, 15]);
    assert_eq!(run(JoinKind::Anti), vec![1, 25]);
}

#[test]
fn left_f64_right_int_all_cmps_and_tolerances() {
    let lb = vec![batch_of(vec![col_f64(vec![10.5])], 1)];
    let rb = vec![batch_of(vec![col_i64(vec![9, 10, 11, 13])], 4)];
    let budget = BudgetPool::new(usize::MAX, None);
    let run = |cmp: AsofCmp, tol: Option<AsofTolerance>| -> Option<i64> {
        let spec = asof_spec(JoinKind::AsofLeft, false, 0, 0, cmp, tol);
        let (out, _) = run_asof_collect(
            &lb,
            &[LogicalType::Float64],
            &rb,
            &[LogicalType::Int64],
            &spec,
            &budget,
            5,
        )
        .unwrap();
        match out[0].columns[1].slice_row_typed_scalar(0) {
            ScalarValue::Int64(v) => Some(v),
            ScalarValue::Null => None,
            other => panic!("unexpected {other:?}"),
        }
    };
    assert_eq!(run(AsofCmp::Ge, None), Some(10));
    assert_eq!(run(AsofCmp::Gt, None), Some(10));
    assert_eq!(run(AsofCmp::Le, None), Some(11));
    assert_eq!(run(AsofCmp::Lt, None), Some(11));
    assert_eq!(run(AsofCmp::Ge, Some(AsofTolerance::Float(0.5))), Some(10));
    assert_eq!(run(AsofCmp::Ge, Some(AsofTolerance::Float(0.4))), None);
    assert_eq!(run(AsofCmp::Le, Some(AsofTolerance::Int(1))), Some(11));
    assert_eq!(run(AsofCmp::Le, Some(AsofTolerance::Int(0))), None);
}

#[cfg(feature = "std")]
#[test]
fn parallel_range_and_asof_tiers_execute_and_cancel() {
    struct FailingSink;
    impl BatchSink for FailingSink {
        fn push_batch(&mut self, _batch: OwnedBatch) -> Result<(), EngineError> {
            Err(EngineError::OutOfMemory)
        }
    }

    let exec = crate::host::ThreadPoolExecutor::new(4);
    let budget = BudgetPool::new(usize::MAX, None);
    let n = 5_000usize;
    let l_keys: Vec<i64> = (0..n as i64).map(|i| i % 64).collect();
    let l_ord: Vec<i64> = (0..n as i64).collect();
    let r_keys: Vec<i64> = (0..n as i64).map(|i| i % 64).collect();
    let r_lo: Vec<i64> = (0..n as i64).map(|i| i - 1).collect();
    let r_hi: Vec<i64> = (0..n as i64).map(|i| i + 1).collect();
    let lb = vec![batch_of(
        vec![col_i64(l_keys.clone()), col_i64(l_ord.clone())],
        n,
    )];
    let rb = vec![batch_of(
        vec![col_i64(r_keys.clone()), col_i64(r_lo), col_i64(r_hi)],
        n,
    )];
    let ls2 = [LogicalType::Int64, LogicalType::Int64];
    let rs3 = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];

    // Parallel range join (Inner + mid-run cancel + sink error).
    let rspec = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
    let range = between_spec(1, 1, 2);
    let out = run_range_with(
        &lb,
        &ls2,
        &rb,
        &rs3,
        &rspec,
        range,
        &budget,
        42,
        &exec,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(total_rows(&out), n);

    let mid_cancel = CancelAfterN::new(6);
    assert!(matches!(
        run_range_with(
            &lb,
            &ls2,
            &rb,
            &rs3,
            &rspec,
            range,
            &budget,
            42,
            &exec,
            &mid_cancel
        ),
        Err(EngineError::Cancelled)
    ));
    assert!(matches!(
        execute_range_merge_join(
            &lb,
            &ls2,
            &rb,
            &rs3,
            &rspec,
            range,
            &budget,
            42,
            &exec,
            &NeverCancel,
            &mut FailingSink,
        ),
        Err(EngineError::OutOfMemory)
    ));

    // Parallel ASOF Tier 16 (Exact32).
    let eq32: Vec<i32> = (0..n as i32).map(|i| i % 64).collect();
    let lb16 = vec![batch_of(
        vec![col_i32(eq32.clone()), col_i64(l_ord.clone())],
        n,
    )];
    let rb16 = vec![batch_of(vec![col_i32(eq32), col_i64(l_ord.clone())], n)];
    let aspec = asof_spec(JoinKind::AsofLeft, true, 1, 1, AsofCmp::Ge, None);
    let s16_ty = [LogicalType::Int32, LogicalType::Int64];
    let (s16, _) = run_asof_with(
        &lb16,
        &s16_ty,
        &rb16,
        &s16_ty,
        &aspec,
        &budget,
        7,
        &exec,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(total_rows(&s16), n);

    // Parallel ASOF Tier 24 (Exact64).
    let (s24, _) = run_asof_with(
        &lb,
        &ls2,
        &rb,
        &rs3,
        &aspec,
        &budget,
        7,
        &exec,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(total_rows(&s24), n);

    // Parallel ASOF Tier 32 (Decimal128).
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
    let lb32 = vec![batch_of(vec![col_i64(l_keys), dec_col()], n)];
    let rb32 = vec![batch_of(vec![col_i64(r_keys), dec_col()], n)];
    let (s32, _) = run_asof_with(
        &lb32,
        &[LogicalType::Int64, dec_ty.clone()],
        &rb32,
        &[LogicalType::Int64, dec_ty],
        &aspec,
        &budget,
        7,
        &exec,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(total_rows(&s32), n);

    // Parallel tiny-probe ASOF (|L| = 16, |R| = 5,000 >= 64 * 16).
    let lb_tiny = vec![batch_of(
        vec![col_i64((0..16).map(|i| i * 300).collect())],
        16,
    )];
    let rb_big = vec![batch_of(vec![col_i64(l_ord)], n)];
    let tspec = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let (st, _) = run_asof_with(
        &lb_tiny,
        &[LogicalType::Int64],
        &rb_big,
        &[LogicalType::Int64],
        &tspec,
        &budget,
        7,
        &exec,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(total_rows(&st), 16);
}

#[test]
fn exact_float_tolerance_mixed_int_float_and_int_tol_on_float_above_2p53() {
    let two53 = 1i64 << 53;
    let two53_f = two53 as f64;
    let two54_f = (1i64 << 54) as f64;
    let two127_f = f64::from_bits(0x47E0_0000_0000_0000);
    let two128_f = f64::from_bits(0x47F0_0000_0000_0000);

    for (a, b, tol, exp) in [
        // Mixed (Float64, Int64) and (Int64, Float64) above 2^53 with Float tolerance.
        (
            ScalarValue::Float64(two53_f + 2.0),
            ScalarValue::Int64(two53 + 1),
            AsofTolerance::Float(0.5),
            false,
        ),
        (
            ScalarValue::Float64(two53_f + 2.0),
            ScalarValue::Int64(two53 + 1),
            AsofTolerance::Float(1.0),
            true,
        ),
        (
            ScalarValue::Int64(two53 + 1),
            ScalarValue::Float64(two53_f),
            AsofTolerance::Float(1.5),
            true,
        ),
        (
            ScalarValue::Int64(two53 + 1),
            ScalarValue::Float64(two53_f),
            AsofTolerance::Float(0.5),
            false,
        ),
        // Fractional |h| < 2^52 and large |h| >= 2^127 edge cases.
        (
            ScalarValue::Float64(-0.3),
            ScalarValue::Int64(-1),
            AsofTolerance::Float(0.7),
            false,
        ),
        (
            ScalarValue::Float64(-1e-20),
            ScalarValue::Int64(-1),
            AsofTolerance::Float(1.0),
            true,
        ),
        (
            ScalarValue::Float64(-1e-20),
            ScalarValue::Int64(-1),
            AsofTolerance::Float(1.0 - f64::EPSILON / 2.0),
            false,
        ),
        (
            ScalarValue::Float64(two127_f),
            ScalarValue::Int128(i128::MAX),
            AsofTolerance::Float(0.5),
            false,
        ),
        (
            ScalarValue::Float64(two127_f),
            ScalarValue::Int128(i128::MAX),
            AsofTolerance::Float(1.0),
            true,
        ),
        (
            ScalarValue::Int128(i128::MAX),
            ScalarValue::Float64(-0.5),
            AsofTolerance::Float(two127_f),
            true,
        ),
        (
            ScalarValue::Int128(i128::MAX),
            ScalarValue::Float64(-1.5),
            AsofTolerance::Float(two127_f),
            false,
        ),
        (
            ScalarValue::Float64(two128_f),
            ScalarValue::Int128(i128::MIN),
            AsofTolerance::Float(two128_f + two127_f),
            true,
        ),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol, false), exp);
    }

    // End-to-end ASOF join: Float64(2^53 + 2.0) vs Int64(2^53 + 1) with Float(0.5) -> no match.
    let budget = BudgetPool::new(usize::MAX, None);
    let lb_fi = vec![batch_of(vec![col_f64(vec![two53_f + 2.0])], 1)];
    let rb_fi = vec![batch_of(vec![col_i64(vec![two53 + 1])], 1)];
    let spec_fi = asof_spec(
        JoinKind::AsofLeft,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Float(0.5)),
    );
    let (out_fi, _) = run_asof_collect(
        &lb_fi,
        &[LogicalType::Float64],
        &rb_fi,
        &[LogicalType::Int64],
        &spec_fi,
        &budget,
        1,
    )
    .unwrap();
    assert_eq!(
        out_fi[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Null
    );

    // End-to-end ASOF join: Int64(2^53 + 1) vs Float64(2^53) with Float(1.5) -> match, Float(0.5) -> no match.
    let lb_if = vec![batch_of(vec![col_i64(vec![two53 + 1])], 1)];
    let rb_if = vec![batch_of(vec![col_f64(vec![two53_f])], 1)];
    let mut spec_if = asof_spec(
        JoinKind::AsofLeft,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Float(1.5)),
    );
    let (out_if_match, _) = run_asof_collect(
        &lb_if,
        &[LogicalType::Int64],
        &rb_if,
        &[LogicalType::Float64],
        &spec_if,
        &budget,
        2,
    )
    .unwrap();
    assert_eq!(
        out_if_match[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Float64(two53_f)
    );
    spec_if.asof.as_mut().unwrap().tolerance = Some(AsofTolerance::Float(0.5));
    let (out_if_miss, _) = run_asof_collect(
        &lb_if,
        &[LogicalType::Int64],
        &rb_if,
        &[LogicalType::Float64],
        &spec_if,
        &budget,
        2,
    )
    .unwrap();
    assert_eq!(
        out_if_miss[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Null
    );

    // (Float64, Float64) with AsofTolerance::Int(> 2^53) stays exact on both fast & scalar paths.
    let tol_int = (1i128 << 54) + 3;
    let (dom_ff, stol_ff) = resolve_asof_key_domain(
        &LogicalType::Float64,
        &LogicalType::Float64,
        Some(AsofTolerance::Int(tol_int)),
    );
    assert_eq!(dom_ff, PhysicalKeyDomain::Float64);
    assert_eq!(stol_ff, ScaledTolerance::Int(tol_int));
    assert!(!within_tol_u64::<false>(
        encode_f64_non_nan(two54_f + 4.0).unwrap(),
        encode_f64_non_nan(0.0).unwrap(),
        stol_ff,
        dom_ff,
    ));
    assert!(within_tol_u64::<false>(
        encode_f64_non_nan(two54_f + 4.0).unwrap(),
        encode_f64_non_nan(1.0).unwrap(),
        stol_ff,
        dom_ff,
    ));
    let base_f = (5u64 << 54) as f64; // 10 * 2^53, exact in binary64 (ULP = 16.0).
    let dec_plus10 = ScalarValue::Decimal128 {
        value: (1i128 << 53) + 1, // 10 * 2^53 + 10
        precision: 20,
        scale: -1,
    };
    for (a, b, tol, exp) in [
        (
            ScalarValue::Float64(two54_f + 4.0),
            ScalarValue::Float64(0.0),
            AsofTolerance::Int(tol_int),
            false,
        ),
        (
            ScalarValue::Float64(two54_f + 4.0),
            ScalarValue::Float64(1.0),
            AsofTolerance::Int(tol_int),
            true,
        ),
        (
            ScalarValue::Float64(two53_f + 2.0),
            ScalarValue::Float64(1.0),
            AsofTolerance::Int(1i128 << 53),
            false,
        ),
        // Negative-scale Decimal vs Float64 scales into the exact s == 0 branch.
        (
            ScalarValue::Float64(base_f + 16.0),
            dec_plus10.clone(),
            AsofTolerance::Int(5),
            false,
        ),
        (
            ScalarValue::Float64(base_f + 16.0),
            dec_plus10.clone(),
            AsofTolerance::Int(6),
            true,
        ),
        (
            dec_plus10.clone(),
            ScalarValue::Float64(base_f),
            AsofTolerance::Int(9),
            false,
        ),
        (
            dec_plus10,
            ScalarValue::Float64(base_f),
            AsofTolerance::Int(10),
            true,
        ),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol, false), exp);
    }

    let lb_ff = vec![batch_of(vec![col_f64(vec![two54_f + 4.0])], 1)];
    let rb_ff = vec![batch_of(vec![col_f64(vec![0.0])], 1)];
    let spec_ff = asof_spec(
        JoinKind::AsofLeft,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Int(tol_int)),
    );
    let (out_ff, _) = run_asof_collect(
        &lb_ff,
        &[LogicalType::Float64],
        &rb_ff,
        &[LogicalType::Float64],
        &spec_ff,
        &budget,
        3,
    )
    .unwrap();
    assert_eq!(
        out_ff[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Null
    );
}

#[test]
fn decimal_diff_le_i128_sl_gt_sh_with_negative_sh() {
    let p36 = 10i128.pow(36);
    let p38 = 10i128.pow(38);
    for (a, b, tol, exp) in [
        // d = sl - sh = 38 (<= 38): sh = -2 (10 * 10^2 = 1000), sl = 36.
        (dec38(10, -2), dec38(p36, 36), 999, true),
        (dec38(10, -2), dec38(p36, 36), 998, false),
        (dec38(10, -2), dec38(p36 - 1, 36), 999, false),
        (dec38(10, -2), dec38(p36 - 1, 36), 1000, true),
        (dec38(10, -2), dec38(-1, 36), 1000, false),
        (dec38(10, -2), dec38(-1, 36), 1001, true),
        // d = sl - sh = 40 (>= 39): sh = -2 (1000), sl = 38 (both vl > 0 and vl < 0).
        (dec38(10, -2), dec38(p38, 38), 999, true),
        (dec38(10, -2), dec38(p38 - 1, 38), 999, false),
        (dec38(10, -2), dec38(-p38, 38), 1001, true),
        (dec38(10, -2), dec38(-p38, 38), 1000, false),
        (dec38(10, -2), dec38(-(p38 + 1), 38), 1001, false),
        // sh < -38 (p_sh == None) with d >= 39.
        (dec38(1, -40), dec38(1, 0), i128::MAX, false),
    ] {
        assert_eq!(
            within_scalar_tolerance(&a, &b, AsofTolerance::Int(tol), false),
            exp
        );
    }
}

#[test]
fn range_join_bnl_fallbacks_null_eq_rle_splat_and_invalid_kinds() {
    let mk_utf8 = |vals: &[&str]| make_outline_utf8_col(vals.iter().copied());

    // 1. Disallowed JoinKinds rejected by execute_range_merge_join.
    let one_l = vec![batch_of(vec![col_i64(vec![5])], 1)];
    let one_r = vec![batch_of(vec![col_i64(vec![1]), col_i64(vec![10])], 1)];
    let r_between = between_spec(0, 0, 1);
    let unlim = BudgetPool::new(usize::MAX, None);
    let i1 = [LogicalType::Int64];
    let i2 = [LogicalType::Int64, LogicalType::Int64];
    let i3 = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];
    for bad_kind in [
        JoinKind::Mark,
        JoinKind::Single,
        JoinKind::AsofInner,
        JoinKind::AsofLeft,
    ] {
        let spec = JoinSpec::new(bad_kind, vec![], vec![]);
        assert!(matches!(
            run_range_collect(&one_l, &i1, &one_r, &i2, &spec, r_between, &unlim, 1),
            Err(EngineError::InvalidPlan(_))
        ));
    }

    // 2. Tight-budget BNL fallback for primitive u64 (execute_range_bnl_zoned_u64) with
    //    non-overlapping zone-pruned batches and equality keys.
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
    let spec_eq = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
    let range_eq = between_spec(1, 1, 2);
    let collect_l_ords = |batches: Vec<OwnedBatch>| -> Vec<i64> {
        let mut v: Vec<i64> = batches
            .into_iter()
            .flat_map(|b| {
                (0..b.len()).map(move |i| match b.columns[1].slice_row_typed_scalar(i) {
                    ScalarValue::Int64(x) => x,
                    other => panic!("unexpected {other:?}"),
                })
            })
            .collect();
        v.sort_unstable();
        v
    };
    let bnl_vals = collect_l_ords(
        run_range_collect(
            &lb_u64, &i2, &rb_u64, &i3, &spec_eq, range_eq, &tight_u64, 7,
        )
        .unwrap(),
    );
    let fast_vals = collect_l_ords(
        run_range_collect(&lb_u64, &i2, &rb_u64, &i3, &spec_eq, range_eq, &unlim, 7).unwrap(),
    );
    assert_eq!(bnl_vals, vec![5, 15, 1000]);
    assert_eq!(bnl_vals, fast_vals);

    let range_ineq_u64 = ineq_spec(1, 1, AsofCmp::Ge);
    let bnl_ineq = collect_l_ords(
        run_range_collect(
            &lb_u64,
            &i2,
            &rb_u64,
            &i3,
            &spec_eq,
            range_ineq_u64,
            &tight_u64,
            7,
        )
        .unwrap(),
    );
    let fast_ineq = collect_l_ords(
        run_range_collect(
            &lb_u64,
            &i2,
            &rb_u64,
            &i3,
            &spec_eq,
            range_ineq_u64,
            &unlim,
            7,
        )
        .unwrap(),
    );
    assert_eq!(bnl_ineq, fast_ineq);

    // 3. Tight-budget generic BNL fallback (execute_range_generic_bnl) + execute_range_generic
    //    with has_eq && null_eq = [true] on Utf8 order keys.
    let mut l_eq_val = ValidityBitmap::all_valid(3);
    l_eq_val.set_null(0);
    l_eq_val.set_null(1);
    let lb_gen = vec![batch_of(
        vec![
            col_i64_val(vec![0, 0, 1], l_eq_val),
            mk_utf8(&["b", "z", "m"]),
        ],
        3,
    )];
    let mut r_eq_val = ValidityBitmap::all_valid(3);
    r_eq_val.set_null(0);
    let null_utf8_1 = || {
        ColumnVector::with_validity(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![StringView::try_new_inline(b"").unwrap()],
                buffers: BufferBackingList::new(),
            },
            Some(ValidityBitmap::all_null(1)),
        )
    };
    let all_null_r = batch_of(vec![col_i64(vec![9]), null_utf8_1(), null_utf8_1()], 1);
    let rb_gen = vec![
        all_null_r,
        batch_of(
            vec![
                col_i64_val(vec![0, 1, 2], r_eq_val),
                mk_utf8(&["a", "k", "a"]),
                mk_utf8(&["c", "n", "z"]),
            ],
            3,
        ),
    ];
    let mut spec_null_eq = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
    spec_null_eq.null_eq = vec![true];
    let gen_l_schema = [LogicalType::Int64, LogicalType::Utf8];
    let gen_r_schema = [LogicalType::Int64, LogicalType::Utf8, LogicalType::Utf8];
    let collect_utf8 = |batches: Vec<OwnedBatch>| -> Vec<alloc::string::String> {
        let mut v: Vec<alloc::string::String> = batches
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
    let gen_vals = collect_utf8(
        run_range_collect(
            &lb_gen,
            &gen_l_schema,
            &rb_gen,
            &gen_r_schema,
            &spec_null_eq,
            range_eq,
            &unlim,
            9,
        )
        .unwrap(),
    );
    assert_eq!(gen_vals, vec!["b", "m"]);

    let tight_gen = BudgetPool::new(arena_pair_bytes(&lb_gen, &rb_gen) + 1, None);
    let gbnl_vals = collect_utf8(
        run_range_collect(
            &lb_gen,
            &gen_l_schema,
            &rb_gen,
            &gen_r_schema,
            &spec_null_eq,
            range_eq,
            &tight_gen,
            9,
        )
        .unwrap(),
    );
    assert_eq!(gbnl_vals, gen_vals);

    let gbnl_ineq = collect_utf8(
        run_range_collect(
            &lb_gen,
            &gen_l_schema,
            &rb_gen,
            &gen_r_schema,
            &spec_null_eq,
            range_ineq_u64,
            &tight_gen,
            9,
        )
        .unwrap(),
    );
    assert_eq!(gbnl_ineq, vec!["b", "m", "z"]);

    // 4. RangeOutputEmitter full >= 2,048-row RLE splat path (both fixed-right Between and
    //    fixed-left Inequality) with Full outer join & out-of-line StringView payload.
    let n_big = BATCH_SIZE + 52;
    let big_l_vals: Vec<i64> = (1..=n_big as i64).chain(core::iter::once(50_000)).collect();
    let lb_splat = vec![batch_of(vec![col_i64(big_l_vals)], n_big + 1)];
    let long_payload = "rle_splat_out_of_line_payload_0123456789";
    let rb_splat = vec![batch_of(
        vec![
            col_i64(vec![0, 90_000]),
            col_i64(vec![10_000, 95_000]),
            mk_utf8(&[long_payload, "unmatched_right_payload_0123456789"]),
        ],
        2,
    )];
    let spec_full = JoinSpec::new(JoinKind::Full, vec![], vec![]);
    let fr_batches = run_range_collect(
        &lb_splat,
        &i1,
        &rb_splat,
        &[LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8],
        &spec_full,
        r_between,
        &unlim,
        13,
    )
    .unwrap();
    assert!(fr_batches.iter().any(|b| b.len() == BATCH_SIZE));
    // n_big matched + 1 unmatched left (50_000) + 1 unmatched right ([90_000, 95_000]).
    assert_eq!(total_rows(&fr_batches), n_big + 2);
    assert_eq!(
        fr_batches[0].columns[3].slice_row_typed_scalar(BATCH_SIZE - 1),
        ScalarValue::Utf8(long_payload.into())
    );

    // Fixed-left Inequality RLE splat path (`>= 2,048` right rows matching 1 left row).
    let lb_ineq = vec![batch_of(
        vec![
            col_i64(vec![10_000, -10]),
            mk_utf8(&[long_payload, "unmatched_left_payload_0123456789"]),
        ],
        2,
    )];
    let big_r_vals: Vec<i64> = (1..=n_big as i64).chain(core::iter::once(90_000)).collect();
    let rb_ineq = vec![batch_of(vec![col_i64(big_r_vals)], n_big + 1)];
    let r_ineq = ineq_spec(0, 0, AsofCmp::Ge);
    let fl_batches = run_range_collect(
        &lb_ineq,
        &[LogicalType::Int64, LogicalType::Utf8],
        &rb_ineq,
        &i1,
        &spec_full,
        r_ineq,
        &unlim,
        15,
    )
    .unwrap();
    assert!(fl_batches.iter().any(|b| b.len() == BATCH_SIZE));
    assert_eq!(total_rows(&fl_batches), n_big + 2);
    assert_eq!(
        fl_batches[0].columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
        ScalarValue::Utf8(long_payload.into())
    );

    // 5. Per-chunk CancelToken in finish_outer across > BATCH_SIZE unmatched rows.
    let lb_unmatched = vec![batch_of(
        vec![col_i64((0..(2 * BATCH_SIZE + 5) as i64).collect())],
        2 * BATCH_SIZE + 5,
    )];
    let empty_r: Vec<OwnedBatch> = Vec::new();
    let cancel_outer = CancelAfterN::new(3);
    assert!(matches!(
        run_range_with(
            &lb_unmatched,
            &i1,
            &empty_r,
            &i1,
            &JoinSpec::new(JoinKind::Left, vec![], vec![]),
            r_ineq,
            &unlim,
            19,
            &InlineExecutor,
            &cancel_outer,
        ),
        Err(EngineError::Cancelled)
    ));
}

#[test]
fn asof_spilled_tolerances_and_cross_scale_decimal64() {
    let spill_budget = || BudgetPool::new(16, Some(Arc::new(MemSpillIo::new(4 << 20))));

    // 1. Spilled Int64 with AsofTolerance::Int and AsofTolerance::Float.
    let lb_i = vec![batch_of(vec![col_i64(vec![10, 20, 30])], 3)];
    let rb_i = vec![batch_of(vec![col_i64(vec![4, 17, 29])], 3)];
    let mut spec_i = asof_spec(
        JoinKind::AsofLeft,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Int(5)),
    );
    let (out_int, spilled_int) = run_asof_collect(
        &lb_i,
        &[LogicalType::Int64],
        &rb_i,
        &[LogicalType::Int64],
        &spec_i,
        &spill_budget(),
        3,
    )
    .unwrap();
    assert!(spilled_int > 0);
    // 10-4=6 (>5 -> Null), 20-17=3 (<=5 -> 17), 30-29=1 (<=5 -> 29).
    let got_int: Vec<ScalarValue> = (0..out_int[0].len())
        .map(|r| out_int[0].columns[1].slice_row_typed_scalar(r))
        .collect();
    assert_eq!(
        got_int,
        vec![
            ScalarValue::Null,
            ScalarValue::Int64(17),
            ScalarValue::Int64(29)
        ]
    );

    spec_i.asof.as_mut().unwrap().tolerance = Some(AsofTolerance::Float(2.5));
    let (out_flt, spilled_flt) = run_asof_collect(
        &lb_i,
        &[LogicalType::Int64],
        &rb_i,
        &[LogicalType::Int64],
        &spec_i,
        &spill_budget(),
        3,
    )
    .unwrap();
    assert!(spilled_flt > 0);
    // 10-4=6 (Null), 20-17=3 (>2.5 -> Null), 30-29=1 (<=2.5 -> 29).
    let got_flt: Vec<ScalarValue> = (0..out_flt[0].len())
        .map(|r| out_flt[0].columns[1].slice_row_typed_scalar(r))
        .collect();
    assert_eq!(
        got_flt,
        vec![ScalarValue::Null, ScalarValue::Null, ScalarValue::Int64(29)]
    );

    // 2. Spilled Float64 with AsofTolerance::Int(> 2^53).
    let two54_f = (1i64 << 54) as f64;
    let lb_f = vec![batch_of(vec![col_f64(vec![two54_f + 4.0])], 1)];
    let rb_f = vec![batch_of(vec![col_f64(vec![0.0])], 1)];
    let spec_f = asof_spec(
        JoinKind::AsofLeft,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Int((1i128 << 54) + 3)),
    );
    let (out_ff, spilled_ff) = run_asof_collect(
        &lb_f,
        &[LogicalType::Float64],
        &rb_f,
        &[LogicalType::Float64],
        &spec_f,
        &spill_budget(),
        5,
    )
    .unwrap();
    assert!(spilled_ff > 0);
    assert_eq!(
        out_ff[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Null
    );
    let rb_f1 = vec![batch_of(vec![col_f64(vec![1.0])], 1)];
    let (out_ff1, spilled_ff1) = run_asof_collect(
        &lb_f,
        &[LogicalType::Float64],
        &rb_f1,
        &[LogicalType::Float64],
        &spec_f,
        &spill_budget(),
        5,
    )
    .unwrap();
    assert!(spilled_ff1 > 0);
    assert_eq!(
        out_ff1[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Float64(1.0)
    );

    // 3. Spilled cross-scale Decimal64 (scale 2 left vs scale 4 right) with Int & Float tol.
    let l_dec_ty = LogicalType::Decimal {
        precision: 10,
        scale: 2,
    };
    let r_dec_ty = LogicalType::Decimal {
        precision: 10,
        scale: 4,
    };
    let lb_d = vec![batch_of(
        vec![ColumnVector::new(
            l_dec_ty.clone(),
            ColumnData::FlatI64(vec![100, 500, 1000]),
        )],
        3,
    )];
    let rb_d = vec![batch_of(
        vec![ColumnVector::new(
            r_dec_ty.clone(),
            ColumnData::FlatI64(vec![8_000, 42_000, 80_000]),
        )],
        3,
    )];
    let mut spec_d = asof_spec(
        JoinKind::AsofLeft,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Int(1)),
    );
    let extract_dec = |out: &[OwnedBatch]| -> Vec<Option<i128>> {
        (0..out[0].len())
            .map(|r| match out[0].columns[1].slice_row_typed_scalar(r) {
                ScalarValue::Decimal128 { value, .. } => Some(value),
                ScalarValue::Null => None,
                other => panic!("unexpected {other:?}"),
            })
            .collect()
    };
    let (out_di, spilled_di) = run_asof_collect(
        &lb_d,
        core::slice::from_ref(&l_dec_ty),
        &rb_d,
        core::slice::from_ref(&r_dec_ty),
        &spec_d,
        &spill_budget(),
        7,
    )
    .unwrap();
    assert!(spilled_di > 0);
    // 1.00-0.8000=0.20 (match), 5.00-4.2000=0.80 (match), 10.00-8.0000=2.00 (>1 -> Null).
    assert_eq!(extract_dec(&out_di), vec![Some(8_000), Some(42_000), None]);

    spec_d.asof.as_mut().unwrap().tolerance = Some(AsofTolerance::Float(0.5));
    let (out_df, spilled_df) = run_asof_collect(
        &lb_d,
        core::slice::from_ref(&l_dec_ty),
        &rb_d,
        core::slice::from_ref(&r_dec_ty),
        &spec_d,
        &spill_budget(),
        7,
    )
    .unwrap();
    assert!(spilled_df > 0);
    // 1.00-0.8000=0.20 (<=0.5 -> match), 5.00-4.2000=0.80 (>0.5 -> Null), 10.00-8.0000=2.00 (Null).
    assert_eq!(extract_dec(&out_df), vec![Some(8_000), None, None]);
}

#[test]
fn arena_gather_cache_heterogeneous_encodings_and_validities() {
    use crate::model::columnar::DictKeys;

    // 1. Heterogeneous encodings across batches: FlatI64 + Constant + Dictionary.
    let mut dict_val_bm = ValidityBitmap::all_valid(2);
    dict_val_bm.set_null(1);
    let dict_vals = Arc::new(ColumnVector::with_validity(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![777, 0]),
        Some(dict_val_bm),
    ));
    let b0 = batch_of(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![10, 20, 30]),
        )],
        3,
    );
    let b1 = batch_of(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::Constant {
                value: ScalarValue::Int64(99),
                len: 2,
            },
        )],
        2,
    );
    let b2 = batch_of(
        vec![ColumnVector::new(
            LogicalType::Dict {
                key_bits: 16,
                value_type: Box::new(LogicalType::Int64),
            },
            ColumnData::Dictionary {
                keys: DictKeys::U16(vec![0, 1]),
                values: dict_vals,
            },
        )],
        2,
    );
    let het_batches = vec![b0, b1, b2];
    let het_arena = PinnedBatchArena::from_batches(&het_batches).unwrap();
    let het_cache = ArenaGatherCache::new(&het_arena, &[LogicalType::Int64]);
    let het_refs = [
        PackedRowRef::UNMATCHED,
        PackedRowRef::pack(0, 1),
        PackedRowRef::pack(1, 0),
        PackedRowRef::pack(2, 0),
        PackedRowRef::pack(2, 1),
        PackedRowRef::pack(0, 2),
    ];
    let gathered_het =
        gather_packed_column(&het_cache, 0, &LogicalType::Int64, &het_refs, None).unwrap();
    let got_het: Vec<ScalarValue> = (0..het_refs.len())
        .map(|i| gathered_het.slice_row_typed_scalar(i))
        .collect();
    assert_eq!(
        got_het,
        vec![
            ScalarValue::Null,
            ScalarValue::Int64(20),
            ScalarValue::Int64(99),
            ScalarValue::Int64(777),
            ScalarValue::Null,
            ScalarValue::Int64(30),
        ]
    );

    // 2. Mismatched `logical_type` across FlatI64 batches falls back cleanly to General.
    let m0 = batch_of(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![11, 22]),
        )],
        2,
    );
    let m1 = batch_of(
        vec![ColumnVector::new(
            LogicalType::Timestamp64 {
                unit: TimeUnit::Second,
                tz_id: 0,
            },
            ColumnData::FlatI64(vec![33, 44]),
        )],
        2,
    );
    let mis_batches = vec![m0, m1];
    let mis_arena = PinnedBatchArena::from_batches(&mis_batches).unwrap();
    let mis_cache = ArenaGatherCache::new(&mis_arena, &[LogicalType::Variant]);
    let mis_refs = [
        PackedRowRef::pack(0, 0),
        PackedRowRef::UNMATCHED,
        PackedRowRef::pack(1, 1),
    ];
    let gathered_mis =
        gather_packed_column(&mis_cache, 0, &LogicalType::Variant, &mis_refs, None).unwrap();
    assert_eq!(
        gathered_mis.slice_row_typed_scalar(0),
        ScalarValue::Int64(11)
    );
    assert_eq!(gathered_mis.slice_row_typed_scalar(1), ScalarValue::Null);
    assert_eq!(
        gathered_mis.slice_row_typed_scalar(2),
        ScalarValue::Timestamp64 {
            ticks: 44_000_000,
            unit: TimeUnit::Microsecond,
            tz_id: 0,
        }
    );

    // 2b. `FlatI64` with `has_absent()` falls back to General and preserves Absent vs Null.
    let mut abs_val = ValidityBitmap::all_valid(2);
    abs_val.set_null(1);
    let mut abs_bm = ValidityBitmap::all_null(2);
    abs_bm.set_valid(1);
    let a0 = batch_of(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![5, 6]),
        )],
        2,
    );
    let a1 = batch_of(
        vec![ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![7, 0]),
            Some(abs_val),
            Some(Box::new(abs_bm)),
        )],
        2,
    );
    let abs_batches = vec![a0, a1];
    let abs_arena = PinnedBatchArena::from_batches(&abs_batches).unwrap();
    let abs_cache = ArenaGatherCache::new(&abs_arena, &[LogicalType::Int64]);
    let gathered_abs = gather_packed_column(
        &abs_cache,
        0,
        &LogicalType::Int64,
        &[
            PackedRowRef::pack(0, 1),
            PackedRowRef::pack(1, 1),
            PackedRowRef::UNMATCHED,
        ],
        None,
    )
    .unwrap();
    assert_eq!(
        gathered_abs.slice_row_typed_scalar(0),
        ScalarValue::Int64(6)
    );
    assert_eq!(gathered_abs.slice_row_typed_scalar(1), ScalarValue::Absent);
    assert_eq!(gathered_abs.slice_row_typed_scalar(2), ScalarValue::Null);

    // 3. Homogeneous FlatI64 & FlatF64 with `validities: Some(...)` and interleaved
    //    UNMATCHED, valid, and null rows across batches (None + Some validity bitmaps).
    let mut bm_i = ValidityBitmap::all_valid(4);
    bm_i.set_null(1);
    bm_i.set_null(3);
    let mut bm_f = ValidityBitmap::all_valid(4);
    bm_f.set_null(0);
    bm_f.set_null(2);
    let vb0 = batch_of(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![100, 200, 300])),
            ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![1.5, 2.5, 3.5]),
            ),
        ],
        3,
    );
    let vb1 = batch_of(
        vec![
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![400, -1, 600, -2]),
                Some(bm_i),
            ),
            ColumnVector::with_validity(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![-9.0, 5.5, -8.0, 7.5]),
                Some(bm_f),
            ),
        ],
        4,
    );
    let val_batches = vec![vb0, vb1];
    let val_arena = PinnedBatchArena::from_batches(&val_batches).unwrap();
    let val_schema = [LogicalType::Int64, LogicalType::Float64];
    let val_cache = ArenaGatherCache::new(&val_arena, &val_schema);
    let refs = [
        PackedRowRef::UNMATCHED,
        PackedRowRef::pack(0, 0),
        PackedRowRef::pack(1, 1), // i64 null, f64 valid (5.5)
        PackedRowRef::pack(1, 0), // i64 valid (400), f64 null
        PackedRowRef::UNMATCHED,
        PackedRowRef::pack(1, 2), // i64 valid (600), f64 null
        PackedRowRef::pack(1, 3), // i64 null, f64 valid (7.5)
        PackedRowRef::pack(0, 2), // i64 valid (300), f64 valid (3.5)
    ];
    let gi = gather_packed_column(&val_cache, 0, &LogicalType::Int64, &refs, None).unwrap();
    let gf = gather_packed_column(&val_cache, 1, &LogicalType::Float64, &refs, None).unwrap();
    let got_i: Vec<ScalarValue> = (0..refs.len())
        .map(|i| gi.slice_row_typed_scalar(i))
        .collect();
    let got_f: Vec<ScalarValue> = (0..refs.len())
        .map(|i| gf.slice_row_typed_scalar(i))
        .collect();
    assert_eq!(
        got_i,
        vec![
            ScalarValue::Null,
            ScalarValue::Int64(100),
            ScalarValue::Null,
            ScalarValue::Int64(400),
            ScalarValue::Null,
            ScalarValue::Int64(600),
            ScalarValue::Null,
            ScalarValue::Int64(300),
        ]
    );
    assert_eq!(
        got_f,
        vec![
            ScalarValue::Null,
            ScalarValue::Float64(1.5),
            ScalarValue::Float64(5.5),
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Float64(7.5),
            ScalarValue::Float64(3.5),
        ]
    );
}

#[cfg(feature = "std")]
#[test]
fn parallel_range_merge_join_outer_semi_anti_hits_merge() {
    let exec = crate::host::ThreadPoolExecutor::new(4);
    let budget = BudgetPool::new(usize::MAX, None);
    // `n = 5_000` with equality keys triggers multi-way partitioning (`num_parts >= 16`)
    // and exercises parallel workers merging `OuterBitmap`s via `hits_lock`.
    let n = 5_000usize;
    let l_keys: Vec<i64> = (0..n as i64).map(|i| i % 80).collect();
    let l_ord: Vec<i64> = (0..n as i64).map(|i| i * 2).collect();
    let r_keys: Vec<i64> = (0..n as i64)
        .map(|i| if i % 5 == 0 { 80 + (i % 16) } else { i % 60 })
        .collect();
    let r_lo: Vec<i64> = (0..n as i64).map(|i| i * 2 - 2).collect();
    let r_hi: Vec<i64> = (0..n as i64).map(|i| i * 2 + 2).collect();

    let lb = vec![batch_of(vec![col_i64(l_keys), col_i64(l_ord)], n)];
    let rb = vec![batch_of(
        vec![col_i64(r_keys), col_i64(r_lo), col_i64(r_hi)],
        n,
    )];
    let ls = [LogicalType::Int64, LogicalType::Int64];
    let rs = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];

    let collect_rows = |batches: Vec<OwnedBatch>| -> Vec<Vec<Option<i64>>> {
        let mut rows = Vec::new();
        for b in batches {
            for r in 0..b.len() {
                rows.push(
                    (0..b.columns.len())
                        .map(|c| match b.columns[c].slice_row_typed_scalar(r) {
                            ScalarValue::Int64(v) => Some(v),
                            ScalarValue::Null => None,
                            other => panic!("unexpected {other:?}"),
                        })
                        .collect(),
                );
            }
        }
        rows.sort();
        rows
    };

    let between = between_spec(1, 1, 2);
    let ineq = ineq_spec(1, 1, AsofCmp::Ge);
    for kind in [
        JoinKind::Left,
        JoinKind::Right,
        JoinKind::Full,
        JoinKind::Semi,
        JoinKind::Anti,
    ] {
        let spec = JoinSpec::new(kind, vec![0], vec![0]);
        let seq_rows = collect_rows(
            run_range_collect(&lb, &ls, &rb, &rs, &spec, between, &budget, 42).unwrap(),
        );
        let par_rows = collect_rows(
            run_range_with(
                &lb,
                &ls,
                &rb,
                &rs,
                &spec,
                between,
                &budget,
                42,
                &exec,
                &NeverCancel,
            )
            .unwrap(),
        );
        assert_eq!(par_rows, seq_rows, "parallel mismatch on Between {kind:?}");
        assert!(!par_rows.is_empty());
    }

    // Also verify parallel Inequality on Full and Anti to exercise both sides of hits_lock.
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
        let seq_rows = collect_rows(
            run_range_collect(&lb, &ls, &r_small, &rs, &spec, ineq, &budget, 19).unwrap(),
        );
        let par_rows = collect_rows(
            run_range_with(
                &lb,
                &ls,
                &r_small,
                &rs,
                &spec,
                ineq,
                &budget,
                19,
                &exec,
                &NeverCancel,
            )
            .unwrap(),
        );
        assert_eq!(
            par_rows, seq_rows,
            "parallel mismatch on Inequality {kind:?}"
        );
    }
}

#[test]
fn asof_per_chunk_and_ingest_cancellation_and_empty_right() {
    let budget = BudgetPool::new(usize::MAX, None);

    // 1. Per-chunk cancellation inside `MatchChunkEmitter::flush` across `> BATCH_SIZE` pairs.
    let n_big = 2 * BATCH_SIZE + 123;
    let lb_big = vec![batch_of(vec![col_i64((0..n_big as i64).collect())], n_big)];
    let rb_big = vec![batch_of(vec![col_i64((0..n_big as i64).collect())], n_big)];
    let spec_big = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let flag = Arc::new(AtomicBool::new(false));
    let cancel_tok = FlagCancel(Arc::clone(&flag));
    let mut chunk_sink = CancelAfterSink::counting(1, flag);
    let err = super::super::asof_merge_join_batches_into_sink(
        &lb_big,
        &[LogicalType::Int64],
        &rb_big,
        &[LogicalType::Int64],
        &spec_big,
        &budget,
        7,
        &InlineExecutor,
        &cancel_tok,
        &mut chunk_sink,
    );
    assert!(matches!(err, Err(EngineError::Cancelled)));
    assert_eq!(chunk_sink.chunks, 1);

    // 2. Per-batch `cancel.is_cancelled()` inside `ingest_side` across Tier 16, Tier 24, Tier 32.
    let spec16 = asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None);
    let mk_batches_i32 = || -> Vec<OwnedBatch> {
        (0..6)
            .map(|b| {
                batch_of(
                    vec![
                        col_i32(vec![b, b + 1]),
                        col_i64(vec![i64::from(b * 10), i64::from(b * 10 + 5)]),
                    ],
                    2,
                )
            })
            .collect()
    };
    let s16 = [LogicalType::Int32, LogicalType::Int64];
    assert!(matches!(
        run_asof_with(
            &mk_batches_i32(),
            &s16,
            &mk_batches_i32(),
            &s16,
            &spec16,
            &budget,
            1,
            &InlineExecutor,
            &CancelAfterN::new(3)
        ),
        Err(EngineError::Cancelled)
    ));

    let mk_batches_i64 = || -> Vec<OwnedBatch> {
        (0..6)
            .map(|b| {
                batch_of(
                    vec![col_i64(vec![b, b + 1]), col_i64(vec![b * 10, b * 10 + 5])],
                    2,
                )
            })
            .collect()
    };
    let s24 = [LogicalType::Int64, LogicalType::Int64];
    assert!(matches!(
        run_asof_with(
            &mk_batches_i64(),
            &s24,
            &mk_batches_i64(),
            &s24,
            &spec16,
            &budget,
            1,
            &InlineExecutor,
            &CancelAfterN::new(3)
        ),
        Err(EngineError::Cancelled)
    ));

    let dec38_ty = LogicalType::Decimal {
        precision: 38,
        scale: 4,
    };
    let mk_batches_dec = || -> Vec<OwnedBatch> {
        (0..6i128)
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
            .collect()
    };
    let s32 = [LogicalType::Int64, dec38_ty.clone()];
    assert!(matches!(
        run_asof_with(
            &mk_batches_dec(),
            &s32,
            &mk_batches_dec(),
            &s32,
            &spec16,
            &budget,
            1,
            &InlineExecutor,
            &CancelAfterN::new(3)
        ),
        Err(EngineError::Cancelled)
    ));

    // 3. Per-batch cancel inside `execute_range_bnl_zoned_u64` during right zone-map scan.
    let lb_bnl = vec![batch_of(vec![col_i64(vec![10, 20])], 2)];
    let rb_bnl: Vec<OwnedBatch> = (0..8i64)
        .map(|b| batch_of(vec![col_i64(vec![b * 5]), col_i64(vec![b * 5 + 10])], 1))
        .collect();
    let tight_bnl = BudgetPool::new(arena_pair_bytes(&lb_bnl, &rb_bnl) + 1, None);
    assert!(matches!(
        run_range_with(
            &lb_bnl,
            &[LogicalType::Int64],
            &rb_bnl,
            &[LogicalType::Int64, LogicalType::Int64],
            &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
            between_spec(0, 0, 1),
            &tight_bnl,
            1,
            &InlineExecutor,
            &CancelAfterN::new(3),
        ),
        Err(EngineError::Cancelled)
    ));

    // 4. Empty-right early exit for `AsofInner` while still surfacing `spec.residual` errors.
    let empty_r: Vec<OwnedBatch> = Vec::new();
    let tiny_budget = BudgetPool::new(1, None);
    let (out_empty, spilled) = run_asof_collect(
        &lb_big,
        &[LogicalType::Int64],
        &empty_r,
        &[LogicalType::Int64],
        &spec_big,
        &tiny_budget,
        7,
    )
    .unwrap();
    assert_eq!(spilled, 0);
    assert!(out_empty.is_empty());

    let mut bad_ra = crate::ir::ExprArena::new();
    let bad_rid = bad_ra.col(crate::ir::ColId(99));
    let mut spec_bad_res =
        JoinSpec::new(JoinKind::AsofInner, vec![], vec![]).with_residual_arena(bad_ra, bad_rid);
    spec_bad_res.asof = spec_big.asof;
    assert!(
        run_asof_collect(
            &lb_big,
            &[LogicalType::Int64],
            &empty_r,
            &[LogicalType::Int64],
            &spec_bad_res,
            &tiny_budget,
            7,
        )
        .is_err()
    );
}

#[cfg(feature = "std")]
#[test]
fn parallel_asof_drain_pairs_per_chunk_cancellation() {
    // `n = 5_000 > BATCH_SIZE` with 4 threads & `num_parts >= 16` takes
    // `run_parallel_asof_partitions` -> `drain_pairs_to_sink`.
    let exec = crate::host::ThreadPoolExecutor::new(4);
    let budget = BudgetPool::new(usize::MAX, None);
    let n = 5_000usize;
    let keys: Vec<i64> = (0..n as i64).map(|i| i % 64).collect();
    let ord: Vec<i64> = (0..n as i64).collect();
    let lb = vec![batch_of(
        vec![col_i64(keys.clone()), col_i64(ord.clone())],
        n,
    )];
    let rb = vec![batch_of(vec![col_i64(keys), col_i64(ord)], n)];
    let spec = asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None);
    let flag = Arc::new(AtomicBool::new(false));
    let cancel_tok = FlagCancel(Arc::clone(&flag));
    let mut sink = CancelAfterSink::counting(1, flag);
    let err = super::super::asof_merge_join_batches_into_sink(
        &lb,
        &[LogicalType::Int64, LogicalType::Int64],
        &rb,
        &[LogicalType::Int64, LogicalType::Int64],
        &spec,
        &budget,
        11,
        &exec,
        &cancel_tok,
        &mut sink,
    );
    assert!(matches!(err, Err(EngineError::Cancelled)));
    assert_eq!(sink.chunks, 1);
}

#[test]
fn within_scalar_tolerance_decimal_f64_overflow_and_zero_float() {
    let p38 = 10i128.pow(38);
    let half38 = 5 * 10i128.pow(37);
    let lo_half = dec38(half38, 38);
    let lo_almost_one = dec38(p38 - 1, 38);
    let hi_over_one = dec38(p38 + 1, 38);
    let two127 = f64::from_bits(0x47E0_0000_0000_0000);
    let two128 = f64::from_bits(0x47F0_0000_0000_0000);
    let neg_2m60 = -libm::ldexp(1.0, -60);
    let neg_2m150 = -libm::ldexp(1.0, -150);
    let q_under = -(1i128 << 76) - 1;
    let neg_mag_f = -(((1u128 << 127) + (1u128 << 76)) as f64);

    let cases = [
        // 1. Float64 - Decimal128 <= Int when max_diff * 10^s overflows i128.
        (
            ScalarValue::Float64(10.5),
            lo_half.clone(),
            AsofTolerance::Int(10),
            true,
        ),
        (
            ScalarValue::Float64(10.5 + f64::EPSILON * 16.0),
            lo_half.clone(),
            AsofTolerance::Int(10),
            false,
        ),
        (
            ScalarValue::Float64(10.0),
            lo_half.clone(),
            AsofTolerance::Int(10),
            true,
        ),
        (
            ScalarValue::Float64(11.0),
            lo_half,
            AsofTolerance::Int(10),
            false,
        ),
        (
            ScalarValue::Float64(3.0),
            lo_almost_one.clone(),
            AsofTolerance::Int(2),
            false,
        ),
        (
            ScalarValue::Float64(3.0 - f64::EPSILON * 2.0),
            lo_almost_one,
            AsofTolerance::Int(2),
            true,
        ),
        (
            ScalarValue::Float64(two127),
            dec38(p38 + 5, 38),
            AsofTolerance::Int(i128::MAX),
            true,
        ),
        (
            ScalarValue::Float64(two128),
            dec38(p38 + 5, 38),
            AsofTolerance::Int(i128::MAX),
            false,
        ),
        // 2. Decimal128 - Float64 <= Int when max_diff * 10^s overflows i128.
        (
            hi_over_one.clone(),
            ScalarValue::Float64(-1.0),
            AsofTolerance::Int(2),
            false,
        ),
        (
            hi_over_one,
            ScalarValue::Float64(-1.0 + f64::EPSILON),
            AsofTolerance::Int(2),
            true,
        ),
        (
            dec38(p38 - 1, 38),
            ScalarValue::Float64(-1.0),
            AsofTolerance::Int(2),
            true,
        ),
        (
            dec38(p38 - 1, 38),
            ScalarValue::Float64(-1.0 - f64::EPSILON),
            AsofTolerance::Int(2),
            false,
        ),
        (
            dec38(i128::MAX, 38),
            ScalarValue::Float64(-0.25),
            AsofTolerance::Int(2),
            true,
        ),
        (
            dec38(i128::MAX, 38),
            ScalarValue::Float64(-0.30),
            AsofTolerance::Int(2),
            false,
        ),
        (
            dec38(p38 + half38, 38),
            ScalarValue::Float64(-0.5),
            AsofTolerance::Int(2),
            true,
        ),
        (
            dec38(p38 + half38, 38),
            ScalarValue::Float64(-0.5 - f64::EPSILON),
            AsofTolerance::Int(2),
            false,
        ),
        (
            ScalarValue::Float64(1.0 - f64::EPSILON),
            dec38(-1, 39),
            AsofTolerance::Int(1),
            true,
        ),
        (
            ScalarValue::Float64(1.0),
            dec38(-1, 39),
            AsofTolerance::Int(1),
            false,
        ),
        (
            dec38(1, 39),
            ScalarValue::Float64(-1.0 + f64::EPSILON),
            AsofTolerance::Int(1),
            true,
        ),
        (
            dec38(1, 39),
            ScalarValue::Float64(-1.0),
            AsofTolerance::Int(1),
            false,
        ),
        (
            dec38(-1, 39),
            ScalarValue::Float64(-1.0),
            AsofTolerance::Int(1),
            true,
        ),
        (
            dec38(-1, 39),
            ScalarValue::Float64(-1.0 - f64::EPSILON),
            AsofTolerance::Int(1),
            false,
        ),
        (
            ScalarValue::Float64(neg_2m60),
            dec38(-1, 38),
            AsofTolerance::Int(0),
            true,
        ),
        (
            ScalarValue::Float64(neg_2m150),
            dec38(-1, 38),
            AsofTolerance::Int(0),
            false,
        ),
        (
            dec38(q_under * 10, 1),
            ScalarValue::Float64(neg_mag_f),
            AsofTolerance::Int(i128::MAX),
            true,
        ),
        (
            dec38(q_under * 10 + 1, 1),
            ScalarValue::Float64(neg_mag_f),
            AsofTolerance::Int(i128::MAX),
            false,
        ),
        // 3. AsofTolerance::Float(0.0) exact comparison.
        (
            ScalarValue::Float64(1.0),
            dec38(p38 - 1, 38),
            AsofTolerance::Float(0.0),
            false,
        ),
        (
            dec38(p38 - 1, 38),
            ScalarValue::Float64(1.0),
            AsofTolerance::Float(0.0),
            true,
        ),
        (
            dec38(p38 + 1, 38),
            ScalarValue::Float64(1.0),
            AsofTolerance::Float(0.0),
            false,
        ),
        (
            ScalarValue::Float64(1.0),
            dec38(p38, 38),
            AsofTolerance::Float(0.0),
            true,
        ),
        (
            ScalarValue::Float64(f64::NAN),
            dec38(0, 0),
            AsofTolerance::Float(0.0),
            false,
        ),
        // 4. Decimal128 scale-up overflow under AsofTolerance::Float (exact integer & fractional).
        (
            dec38(1, 38),
            dec38(-1, -1),
            AsofTolerance::Float(10.0),
            false,
        ),
        (
            dec38(0, 38),
            dec38(-1, -1),
            AsofTolerance::Float(10.0),
            true,
        ),
        (
            dec38(1, 38),
            dec38(-1, -1),
            AsofTolerance::Float(10.0 + f64::EPSILON * 16.0),
            true,
        ),
        (
            dec38(half38, 38),
            dec38(-1, -1),
            AsofTolerance::Float(10.5),
            true,
        ),
        (
            dec38(half38 + 1, 38),
            dec38(-1, -1),
            AsofTolerance::Float(10.5),
            false,
        ),
        (
            dec38(1, -1),
            dec38(-1, 38),
            AsofTolerance::Float(10.0),
            false,
        ),
        (dec38(1, -1), dec38(1, 38), AsofTolerance::Float(10.0), true),
        (dec38(1, -1), dec38(1, 38), AsofTolerance::Float(9.5), false),
    ];
    for (a, b, tol, exp) in cases {
        assert_eq!(within_scalar_tolerance(&a, &b, tol, false), exp);
    }
}

fn variant_col_from_scalars(vals: &[ScalarValue]) -> ColumnVector<'static> {
    let mut vc = VariantColumn::with_capacity(vals.len());
    let mut raw = Vec::new();
    let mut arena = Vec::new();
    for sv in vals {
        raw.clear();
        crate::model::columnar::variant_enc::encode_scalar(&mut raw, sv);
        if let Some(inline) = StringView::try_new_inline(&raw) {
            vc.values.push(inline);
        } else {
            let off = arena.len() as u32;
            arena.extend_from_slice(&raw);
            vc.values.push(StringView::new_outline(&raw, 0, off));
        }
    }
    if !arena.is_empty() {
        let _ = vc.buffers.push(BufferBacking::from_vec(arena));
    }
    ColumnVector::new(LogicalType::Variant, ColumnData::Variant(Box::new(vc)))
}

fn utf8_col_from_strings(vals: &[alloc::string::String]) -> ColumnVector<'static> {
    make_outline_utf8_col(vals.iter().map(alloc::string::String::as_str))
}

#[test]
fn within_scalar_tolerance_exact_decimal_f64_and_twodiff_boundaries() {
    let two54_i: i128 = 1i128 << 54;
    let two54_f: f64 = two54_i as f64;
    let two127_f: f64 = f64::from_bits(0x47E0_0000_0000_0000);
    let two128_f: f64 = f64::from_bits(0x47F0_0000_0000_0000);
    let hi_neg1 = ((1u128 << 127) as f64) * 10.0;
    let p38 = 10i128.pow(38);
    let p36 = 10i128.pow(36);
    let min_sub = f64::from_bits(1);

    for (a, b, tol, exp) in [
        // 1. Float64(2^54) vs Decimal128(2^54 +/- 1, 0).
        (
            ScalarValue::Float64(two54_f),
            dec38(two54_i - 1, 0),
            AsofTolerance::Float(0.5),
            false,
        ),
        (
            ScalarValue::Float64(two54_f),
            dec38(two54_i - 1, 0),
            AsofTolerance::Float(1.0),
            true,
        ),
        (
            dec38(two54_i + 1, 0),
            ScalarValue::Float64(two54_f),
            AsofTolerance::Float(0.5),
            false,
        ),
        (
            dec38(two54_i + 1, 0),
            ScalarValue::Float64(two54_f),
            AsofTolerance::Float(1.0),
            true,
        ),
        // 2-3. Float64(2^128) & negative scale overflow.
        (
            ScalarValue::Float64(two128_f),
            dec38(i128::MAX, 0),
            AsofTolerance::Float(two127_f),
            false,
        ),
        (
            ScalarValue::Float64(hi_neg1),
            dec38(i128::MAX, -1),
            AsofTolerance::Int(5),
            false,
        ),
        (
            ScalarValue::Float64(hi_neg1),
            dec38(i128::MAX, -1),
            AsofTolerance::Int(9),
            false,
        ),
        (
            ScalarValue::Float64(hi_neg1),
            dec38(i128::MAX, -1),
            AsofTolerance::Int(10),
            true,
        ),
        // 4-6. Decimal128 overflow & scale >= 39.
        (
            dec38(p38, -1),
            ScalarValue::Float64((p38 as f64) * 10.0),
            AsofTolerance::Int(1),
            false,
        ),
        (
            dec38(i128::MAX, 0),
            dec38(-11, 1),
            AsofTolerance::Float(two127_f),
            false,
        ),
        (
            dec38(125 * p36 + 1, 39),
            dec38(-p38, 38),
            AsofTolerance::Float(1.125),
            false,
        ),
        (
            dec38(125 * p36 - 1, 39),
            dec38(-p38, 38),
            AsofTolerance::Float(1.125),
            true,
        ),
        // 7. diff_u128_le_f64 with diff > i128::MAX && scale != 0.
        (
            dec38(i128::MAX, 1),
            dec38(-(1i128 << 74), 1),
            AsofTolerance::Float(((1u128 << 127) as f64) / 10.0),
            false,
        ),
        (
            dec38(i128::MAX, -1),
            dec38(-(1i128 << 74), -1),
            AsofTolerance::Float(((1u128 << 127) as f64) * 10.0),
            false,
        ),
        // Extreme exponent spans (f64::MAX, min_sub, scale = -128 / 127).
        (
            ScalarValue::Float64(f64::MAX),
            dec38(1, 127),
            AsofTolerance::Float(min_sub),
            false,
        ),
        (
            ScalarValue::Float64(f64::MAX),
            dec38(1, 127),
            AsofTolerance::Float(f64::MAX),
            true,
        ),
        (
            ScalarValue::Float64(f64::MAX),
            dec38(-1, 127),
            AsofTolerance::Float(f64::MAX),
            false,
        ),
        (
            dec38(i128::MAX, -128),
            dec38(i128::MIN, 127),
            AsofTolerance::Float(min_sub),
            false,
        ),
        (
            dec38(i128::MAX, -128),
            dec38(i128::MIN, 127),
            AsofTolerance::Float(f64::MAX),
            true,
        ),
        (
            ScalarValue::Float64(min_sub),
            dec38(-1, 127),
            AsofTolerance::Float(min_sub),
            false,
        ),
        (
            ScalarValue::Float64(min_sub),
            dec38(1, 127),
            AsofTolerance::Float(min_sub),
            true,
        ),
    ] {
        assert_eq!(within_scalar_tolerance(&a, &b, tol, false), exp);
    }

    // 8. Float64 TwoDiff boundaries in both `within_scalar_tolerance` and `within_tol_u64`.
    let two53_f = (1i64 << 53) as f64;
    for (h, l, tol, expected) in [
        (two53_f + 2.0, 1.0, two53_f, false),
        (two53_f + 2.0, 2.0, two53_f, true),
        (1.0 + f64::EPSILON, f64::EPSILON / 2.0, 1.0, false),
        (1.0 + f64::EPSILON, f64::EPSILON, 1.0, true),
        (f64::MAX, -min_sub, f64::MAX, false),
        (f64::MAX, min_sub, f64::MAX, true),
        (f64::MAX, -f64::MAX, f64::MAX, false),
    ] {
        assert_eq!(
            within_scalar_tolerance(
                &ScalarValue::Float64(h),
                &ScalarValue::Float64(l),
                AsofTolerance::Float(tol),
                false
            ),
            expected
        );
        let h_enc = encode_f64_non_nan(h).unwrap();
        let l_enc = encode_f64_non_nan(l).unwrap();
        assert_eq!(
            within_tol_u64::<false>(
                h_enc,
                l_enc,
                ScaledTolerance::Float(tol),
                PhysicalKeyDomain::Float64
            ),
            expected
        );
        assert_eq!(
            within_tol_u64::<true>(
                !l_enc,
                !h_enc,
                ScaledTolerance::Float(tol),
                PhysicalKeyDomain::Float64
            ),
            expected
        );
    }
}

#[test]
fn asof_generic_variant_date32_tolerance_uses_days_not_nanos() {
    let budget = BudgetPool::new(usize::MAX, None);
    let lb = vec![batch_of(
        vec![variant_col_from_scalars(&[ScalarValue::Date32(12)])],
        1,
    )];
    let rb = vec![batch_of(
        vec![variant_col_from_scalars(&[ScalarValue::Date32(10)])],
        1,
    )];
    let schema = [LogicalType::Variant];

    // Pure Variant(Date32): Int(2) matches in days (12 - 10 == 2 <= 2); Int(1) misses.
    let spec_match = asof_spec(
        JoinKind::AsofInner,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Int(2)),
    );
    let (out_match, _) =
        run_asof_collect(&lb, &schema, &rb, &schema, &spec_match, &budget, 1).unwrap();
    assert_eq!(total_rows(&out_match), 1);

    let spec_miss = asof_spec(
        JoinKind::AsofInner,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Int(1)),
    );
    let (out_miss, _) =
        run_asof_collect(&lb, &schema, &rb, &schema, &spec_miss, &budget, 1).unwrap();
    assert_eq!(total_rows(&out_miss), 0);

    // Mixed Variant(Date32) + Variant(Timestamp64) promotes dates to nanoseconds.
    let lb_mix = vec![batch_of(
        vec![variant_col_from_scalars(&[ScalarValue::Timestamp64 {
            ticks: 10 * (NANOS_PER_DAY as i64) + 500,
            tz_id: 0,
            unit: TimeUnit::Nanosecond,
        }])],
        1,
    )];
    let spec_ns_ok = asof_spec(
        JoinKind::AsofInner,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Int(1000)),
    );
    let (out_ns_ok, _) =
        run_asof_collect(&lb_mix, &schema, &rb, &schema, &spec_ns_ok, &budget, 1).unwrap();
    assert_eq!(total_rows(&out_ns_ok), 1);

    let spec_ns_miss = asof_spec(
        JoinKind::AsofInner,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Int(100)),
    );
    let (out_ns_miss, _) =
        run_asof_collect(&lb_mix, &schema, &rb, &schema, &spec_ns_miss, &budget, 1).unwrap();
    assert_eq!(total_rows(&out_ns_miss), 0);
}

#[test]
fn zero_match_inner_sweep_cancellation() {
    let budget = BudgetPool::new(usize::MAX, None);
    let n = 3_000usize;
    let inner = JoinSpec::new(JoinKind::Inner, vec![], vec![]);
    let ineq = ineq_spec(0, 0, AsofCmp::Ge);

    // 1. `sweep_range_u64_group`: 3,000 left rows < all right intervals -> 0 matches.
    let lb_u64 = vec![batch_of(vec![col_i64((0..n as i64).collect())], n)];
    let rb_u64 = vec![batch_of(
        vec![
            col_i64((10_000..10_000 + n as i64).collect()),
            col_i64((10_001..10_001 + n as i64).collect()),
        ],
        n,
    )];
    let i1 = [LogicalType::Int64];
    let i2 = [LogicalType::Int64, LogicalType::Int64];
    let probe_u64 = CancelAfterN::new(usize::MAX);
    assert!(
        run_range_with(
            &lb_u64,
            &i1,
            &rb_u64,
            &i2,
            &inner,
            ineq,
            &budget,
            1,
            &InlineExecutor,
            &probe_u64
        )
        .unwrap()
        .is_empty()
    );
    let total_u64_polls = probe_u64.calls.load(AtomicOrdering::Relaxed);
    assert!(total_u64_polls >= 6);
    assert!(matches!(
        run_range_with(
            &lb_u64,
            &i1,
            &rb_u64,
            &i2,
            &inner,
            ineq,
            &budget,
            1,
            &InlineExecutor,
            &CancelAfterN::new(total_u64_polls - 2)
        ),
        Err(EngineError::Cancelled)
    ));

    // 2. `execute_range_generic`: 3,000 Utf8 rows with zero matches.
    let l_strs: Vec<alloc::string::String> = (0..n).map(|i| alloc::format!("a_{i:05}")).collect();
    let r_strs: Vec<alloc::string::String> = (0..n).map(|i| alloc::format!("z_{i:05}")).collect();
    let lb_utf8 = vec![batch_of(vec![utf8_col_from_strings(&l_strs)], n)];
    let rb_utf8 = vec![batch_of(vec![utf8_col_from_strings(&r_strs)], n)];
    let u1 = [LogicalType::Utf8];
    let probe_gen = CancelAfterN::new(usize::MAX);
    assert!(
        run_range_with(
            &lb_utf8,
            &u1,
            &rb_utf8,
            &u1,
            &inner,
            ineq,
            &budget,
            1,
            &InlineExecutor,
            &probe_gen
        )
        .unwrap()
        .is_empty()
    );
    let total_gen_polls = probe_gen.calls.load(AtomicOrdering::Relaxed);
    assert!(total_gen_polls >= 6);
    assert!(matches!(
        run_range_with(
            &lb_utf8,
            &u1,
            &rb_utf8,
            &u1,
            &inner,
            ineq,
            &budget,
            1,
            &InlineExecutor,
            &CancelAfterN::new(total_gen_polls - 2)
        ),
        Err(EngineError::Cancelled)
    ));

    // 3. `execute_asof_generic`: 3,000 Utf8 rows with zero matches (`AsofInner`).
    let asof_sp = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let probe_asof = CancelAfterN::new(usize::MAX);
    let (out_a, _) = run_asof_with(
        &lb_utf8,
        &u1,
        &rb_utf8,
        &u1,
        &asof_sp,
        &budget,
        1,
        &InlineExecutor,
        &probe_asof,
    )
    .unwrap();
    assert!(out_a.is_empty());
    let total_asof_polls = probe_asof.calls.load(AtomicOrdering::Relaxed);
    assert!(total_asof_polls >= 6);
    assert!(matches!(
        run_asof_with(
            &lb_utf8,
            &u1,
            &rb_utf8,
            &u1,
            &asof_sp,
            &budget,
            1,
            &InlineExecutor,
            &CancelAfterN::new(total_asof_polls - 2)
        ),
        Err(EngineError::Cancelled)
    ));
}

#[test]
fn spilled_asof_inner_right_heap_advance_cancellation() {
    // 1 left row at high `(eq_key, order_key)` and 4,096 spilled right rows (2 batches of 2,048)
    // so the inner `r_heap` advance loop runs 4,096 steps (>= 4 periodic cancel polls) for 1 pop.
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
    let schema = [LogicalType::Int64, LogicalType::Int64];
    let spec = asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None);

    let tight = BudgetPool::new(512, Some(Arc::new(MemSpillIo::new(4 << 20))));
    let probe = CancelAfterN::new(usize::MAX);
    let (out, spilled) = run_asof_with(
        &lb,
        &schema,
        &rb,
        &schema,
        &spec,
        &tight,
        1,
        &InlineExecutor,
        &probe,
    )
    .unwrap();
    assert!(spilled > 0);
    assert_eq!(total_rows(&out), 1);
    assert_eq!(
        out[0].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Int64((BATCH_SIZE - 1) as i64)
    );
    let total_polls = probe.calls.load(AtomicOrdering::Relaxed);
    assert!(total_polls >= 12, "expected >= 12 polls, got {total_polls}");

    // Cancel strictly inside the inner `r_heap` advance loop (2 polls before completion).
    let tight_cancel = BudgetPool::new(512, Some(Arc::new(MemSpillIo::new(4 << 20))));
    let cancel_mid = CancelAfterN::new(total_polls - 2);
    let mut cancel_sink = CollectBatchSink::new();
    let res = super::super::asof_merge_join_batches_into_sink(
        &lb,
        &schema,
        &rb,
        &schema,
        &spec,
        &tight_cancel,
        1,
        &InlineExecutor,
        &cancel_mid,
        &mut cancel_sink,
    );
    assert!(matches!(res, Err(EngineError::Cancelled)));
    assert!(cancel_sink.into_batches().is_empty());
    assert_eq!(
        cancel_mid.calls.load(AtomicOrdering::Relaxed),
        total_polls - 1
    );
}

#[test]
fn range_merge_join_empty_side_validates_generic_variant_types() {
    let budget = BudgetPool::new(usize::MAX, None);
    let bad_var = vec![batch_of(
        vec![variant_col_from_scalars(&[ScalarValue::Bool(true)])],
        1,
    )];
    let good_var = vec![batch_of(
        vec![variant_col_from_scalars(&[ScalarValue::Int64(5)])],
        1,
    )];
    let empty: Vec<OwnedBatch> = Vec::new();
    let schema = [LogicalType::Variant];
    let range = ineq_spec(0, 0, AsofCmp::Ge);

    assert!(matches!(
        run_range_collect(
            &bad_var,
            &schema,
            &empty,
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
            &empty,
            &schema,
            &bad_var,
            &schema,
            &JoinSpec::new(JoinKind::Right, vec![], vec![]),
            range,
            &budget,
            1
        ),
        Err(EngineError::InvalidPlan(_))
    ));
    let batches = run_range_collect(
        &empty,
        &schema,
        &good_var,
        &schema,
        &JoinSpec::new(JoinKind::Right, vec![], vec![]),
        range,
        &budget,
        1,
    )
    .unwrap();
    assert_eq!(total_rows(&batches), 1);
}

#[test]
fn range_join_generic_utf8_sweep_tracks_heap_and_falls_back_to_bnl() {
    let n = 48usize;
    let pad = "x".repeat(4096);
    let l_strs: Vec<alloc::string::String> =
        (0..n).map(|i| alloc::format!("{pad}_{i:04}")).collect();
    let r_lo_strs: Vec<alloc::string::String> = (0..n)
        .map(|i| {
            if i < 2 {
                alloc::format!("{pad}_{i:04}")
            } else {
                alloc::format!("z{pad}_{i:04}")
            }
        })
        .collect();
    let r_hi_strs: Vec<alloc::string::String> = (0..n)
        .map(|i| {
            if i < 2 {
                alloc::format!("{pad}_{i:04}")
            } else {
                alloc::format!("z{pad}_{:04}", i + 1)
            }
        })
        .collect();
    let lb = vec![batch_of(vec![utf8_col_from_strings(&l_strs)], n)];
    let rb = vec![batch_of(
        vec![
            utf8_col_from_strings(&r_lo_strs),
            utf8_col_from_strings(&r_hi_strs),
        ],
        n,
    )];
    let l_schema = [LogicalType::Utf8];
    let r_schema = [LogicalType::Utf8, LogicalType::Utf8];
    let spec = JoinSpec::new(JoinKind::Inner, vec![], vec![]);
    let range = between_spec(0, 0, 1);

    let unlim = BudgetPool::new(usize::MAX, None);
    let expected_rows = total_rows(
        &run_range_collect(&lb, &l_schema, &rb, &r_schema, &spec, range, &unlim, 3).unwrap(),
    );
    assert_eq!(expected_rows, 2);

    let base_bytes = arena_pair_bytes(&lb, &rb);
    let spine_est = n * core::mem::size_of::<(PackedRowRef, ScalarValue)>()
        + n * core::mem::size_of::<(PackedRowRef, ScalarValue, Option<ScalarValue>)>();
    let mid_budget = BudgetPool::new(base_bytes + spine_est + 65_536, None);
    let fallback_rows = total_rows(
        &run_range_collect(&lb, &l_schema, &rb, &r_schema, &spec, range, &mid_budget, 3).unwrap(),
    );
    assert_eq!(fallback_rows, expected_rows);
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
    let col_i64_dec = ColumnVector::new(dec_ty, ColumnData::FlatI64(vec![-125, 0, 4200]));
    for row in 0..3 {
        assert_eq!(encode_eq64(&col, row), encode_eq64(&col_i64_dec, row));
    }
    assert_eq!(
        encode_order_key_u64(&col, 2, PhysicalKeyDomain::Decimal64 { scale: 4 }),
        Some(encode_i64(420_000))
    );

    // `execute_range_bnl_zoned_u64` skips inverted (`lo > hi`) and empty (`lo == hi` exclusive) intervals.
    let lb = vec![batch_of(vec![col_i64(vec![5, 10, 15])], 3)];
    let rb = vec![batch_of(
        vec![col_i64(vec![20, 10]), col_i64(vec![1, 10])],
        2,
    )];
    let tight = BudgetPool::new(arena_pair_bytes(&lb, &rb) + 1, None);
    let out = run_range_collect(
        &lb,
        &[LogicalType::Int64],
        &rb,
        &[LogicalType::Int64, LogicalType::Int64],
        &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
        RangeJoinSpec::Between {
            left_col: 0,
            right_lo: 0,
            right_hi: 1,
            lo_inclusive: true,
            hi_inclusive: false,
        },
        &tight,
        1,
    )
    .unwrap();
    assert!(out.is_empty());
}

#[test]
fn asof_tiny_probe_succeeds_in_memory_under_tight_budget() {
    let l_rows = 16usize;
    let r_batches_n = 4usize;
    let r_rows = r_batches_n * BATCH_SIZE;

    let lb = vec![batch_of(
        vec![
            col_i64((0..l_rows as i64).map(|i| i % 4).collect()),
            col_i64((0..l_rows as i64).map(|i| 500 + i * 250).collect()),
        ],
        l_rows,
    )];
    let rb: Vec<OwnedBatch> = (0..r_batches_n)
        .map(|bi| {
            let base = (bi * BATCH_SIZE) as i64;
            batch_of(
                vec![
                    col_i64((0..BATCH_SIZE as i64).map(|i| (base + i) % 4).collect()),
                    col_i64((0..BATCH_SIZE as i64).map(|i| base + i).collect()),
                ],
                BATCH_SIZE,
            )
        })
        .collect();
    let schema = [LogicalType::Int64, LogicalType::Int64];
    let spec = asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None);

    let unlim = BudgetPool::new(usize::MAX, None);
    let (expected, expected_spilled) =
        run_asof_collect(&lb, &schema, &rb, &schema, &spec, &unlim, 7).unwrap();
    assert_eq!(expected_spilled, 0);
    let expected_rows = total_rows(&expected);
    assert_eq!(expected_rows, l_rows);

    let base_bytes = arena_pair_bytes(&lb, &rb);
    let tight_limit = base_bytes + 8_192;
    assert!(tight_limit < base_bytes + r_rows * 24);

    // Must succeed without OOM when no SpillIo is attached.
    let (out_no_spill, spilled_none) = run_asof_collect(
        &lb,
        &schema,
        &rb,
        &schema,
        &spec,
        &BudgetPool::new(tight_limit, None),
        7,
    )
    .unwrap();
    assert_eq!(spilled_none, 0);
    assert_eq!(total_rows(&out_no_spill), expected_rows);
    for row in 0..l_rows {
        for col in 0..4 {
            assert_eq!(
                out_no_spill[0].columns[col].slice_row_typed_scalar(row),
                expected[0].columns[col].slice_row_typed_scalar(row)
            );
        }
    }

    // Must also stay fully in-memory (0 spilled bytes) even when SpillIo is available.
    let tight_with_spill = BudgetPool::new(tight_limit, Some(Arc::new(MemSpillIo::new(8 << 20))));
    let (out_with_spill, spilled_bytes) =
        run_asof_collect(&lb, &schema, &rb, &schema, &spec, &tight_with_spill, 7).unwrap();
    assert_eq!(spilled_bytes, 0);
    assert_eq!(total_rows(&out_with_spill), expected_rows);

    // When `limit < base_bytes`, even Tier 0 cannot fit in memory: OOM without SpillIo,
    // exact spilled fallback (`spilled > 0`) with SpillIo.
    let under_base_limit = base_bytes / 2;
    assert!(under_base_limit < base_bytes);
    assert!(matches!(
        run_asof_collect(
            &lb,
            &schema,
            &rb,
            &schema,
            &spec,
            &BudgetPool::new(under_base_limit, None),
            7
        ),
        Err(EngineError::OutOfMemory)
    ));

    let under_with_spill =
        BudgetPool::new(under_base_limit, Some(Arc::new(MemSpillIo::new(8 << 20))));
    let (out_spilled, spilled_fallback) =
        run_asof_collect(&lb, &schema, &rb, &schema, &spec, &under_with_spill, 7).unwrap();
    assert!(spilled_fallback > 0);
    let collect_i64_quads = |batches: &[OwnedBatch]| -> Vec<[i64; 4]> {
        let mut rows: Vec<[i64; 4]> = batches
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    core::array::from_fn(|c| match b.columns[c].slice_row_typed_scalar(r) {
                        ScalarValue::Int64(v) => v,
                        other => panic!("unexpected col {c}: {other:?}"),
                    })
                })
            })
            .collect();
        rows.sort_unstable();
        rows
    };
    assert_eq!(
        collect_i64_quads(&out_spilled),
        collect_i64_quads(&expected)
    );
}

#[test]
fn asof_empty_left_validates_non_empty_right_variant_keys() {
    let budget = BudgetPool::new(usize::MAX, None);
    let empty: Vec<OwnedBatch> = Vec::new();
    let var_schema = [LogicalType::Variant];
    let plain_spec = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let tol_spec = asof_spec(
        JoinKind::AsofInner,
        false,
        0,
        0,
        AsofCmp::Ge,
        Some(AsofTolerance::Int(5)),
    );

    // 1. Unorderable Bool on non-empty right with empty left (both Inner and Left).
    let bad_bool = vec![batch_of(
        vec![variant_col_from_scalars(&[ScalarValue::Bool(true)])],
        1,
    )];
    for kind in [JoinKind::AsofInner, JoinKind::AsofLeft] {
        let spec = asof_spec(kind, false, 0, 0, AsofCmp::Ge, None);
        assert!(matches!(
            run_asof_collect(
                &empty,
                &var_schema,
                &bad_bool,
                &var_schema,
                &spec,
                &budget,
                1
            ),
            Err(EngineError::InvalidPlan(_))
        ));
    }

    // 2. Tolerance-incompatible Utf8 + AsofTolerance::Int(5) on right with empty left.
    let utf8_right = vec![batch_of(
        vec![variant_col_from_scalars(&[ScalarValue::Utf8(
            alloc::string::String::from("alpha"),
        )])],
        1,
    )];
    assert!(matches!(
        run_asof_collect(
            &empty,
            &var_schema,
            &utf8_right,
            &var_schema,
            &tol_spec,
            &budget,
            1
        ),
        Err(EngineError::InvalidPlan(_))
    ));

    // 3. Incompatible runtime categories within right Variant column (Int64 + Utf8).
    let mixed_cat = vec![batch_of(
        vec![variant_col_from_scalars(&[
            ScalarValue::Int64(1),
            ScalarValue::Utf8(alloc::string::String::from("a")),
        ])],
        2,
    )];
    assert!(matches!(
        run_asof_collect(
            &empty,
            &var_schema,
            &mixed_cat,
            &var_schema,
            &plain_spec,
            &budget,
            1
        ),
        Err(EngineError::InvalidPlan(_))
    ));

    // 4. Timestamp timezone mismatch within right Variant column (NTZ vs UTC).
    let mixed_tz = vec![batch_of(
        vec![variant_col_from_scalars(&[
            ScalarValue::Timestamp64 {
                ticks: 10,
                tz_id: 0,
                unit: TimeUnit::Nanosecond,
            },
            ScalarValue::Timestamp64 {
                ticks: 20,
                tz_id: 1,
                unit: TimeUnit::Nanosecond,
            },
        ])],
        2,
    )];
    assert!(matches!(
        run_asof_collect(
            &empty,
            &var_schema,
            &mixed_tz,
            &var_schema,
            &plain_spec,
            &budget,
            1
        ),
        Err(EngineError::InvalidPlan(_))
    ));

    // 5. Typed empty Int64 left vs Variant(Utf8) right -> category mismatch.
    assert!(matches!(
        run_asof_collect(
            &empty,
            &[LogicalType::Int64],
            &utf8_right,
            &var_schema,
            &plain_spec,
            &budget,
            1
        ),
        Err(EngineError::InvalidPlan(_))
    ));

    // 6. Valid numeric Variant on right with Int tolerance succeeds cleanly with 0 rows.
    let good_num = vec![batch_of(
        vec![variant_col_from_scalars(&[
            ScalarValue::Int64(10),
            ScalarValue::Int64(20),
        ])],
        2,
    )];
    let (out_ok, spilled_ok) = run_asof_collect(
        &empty,
        &var_schema,
        &good_num,
        &var_schema,
        &tol_spec,
        &budget,
        1,
    )
    .unwrap();
    assert_eq!(spilled_ok, 0);
    assert!(out_ok.is_empty());
}

#[test]
fn asof_spilled_enforces_budget_on_right_strings_and_left_nested_columns() {
    let n = 200usize;
    let keys: Vec<i64> = (0..n as i64).collect();
    let big_strs: Vec<alloc::string::String> = (0..n)
        .map(|i| alloc::format!("{}_{i:04}", "p".repeat(512)))
        .collect();
    let small_strs: Vec<alloc::string::String> =
        (0..n).map(|i| alloc::format!("tiny_val_{i:04}")).collect();
    let spec = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let spill_pool = || BudgetPool::new(8_192, Some(Arc::new(MemSpillIo::new(8 << 20))));
    let i1 = [LogicalType::Int64];

    // 1. Right-side large Utf8 strings exceed `BudgetPool` -> Err(OutOfMemory).
    let lb_plain = vec![batch_of(vec![col_i64(keys.clone())], n)];
    let rb_str = vec![batch_of(
        vec![col_i64(keys.clone()), utf8_col_from_strings(&big_strs)],
        n,
    )];
    assert!(matches!(
        run_asof_collect(
            &lb_plain,
            &i1,
            &rb_str,
            &[LogicalType::Int64, LogicalType::Utf8],
            &spec,
            &spill_pool(),
            1
        ),
        Err(EngineError::OutOfMemory)
    ));

    // 2. Left-side `List(Utf8)` exceeding `BudgetPool` -> Err(OutOfMemory).
    let list_ty = LogicalType::List(Box::new(LogicalType::Utf8));
    let mk_list_lb = |strs: &[alloc::string::String]| {
        vec![batch_of(
            vec![
                col_i64(keys.clone()),
                ColumnVector::new(
                    list_ty.clone(),
                    ColumnData::List {
                        offsets: (0..=n as u32).collect(),
                        values: Box::new(utf8_col_from_strings(strs)),
                    },
                ),
            ],
            n,
        )]
    };
    let rb_plain = vec![batch_of(vec![col_i64(keys.clone())], n)];
    assert!(matches!(
        run_asof_collect(
            &mk_list_lb(&big_strs),
            &[LogicalType::Int64, list_ty.clone()],
            &rb_plain,
            &i1,
            &spec,
            &spill_pool(),
            1
        ),
        Err(EngineError::OutOfMemory)
    ));

    // 3. Left-side `Struct([("s", Utf8)])` exceeding `BudgetPool` -> Err(OutOfMemory).
    let struct_ty = LogicalType::Struct(Arc::from([(
        alloc::boxed::Box::from("s"),
        LogicalType::Utf8,
    )]));
    let lb_struct_big = vec![batch_of(
        vec![
            col_i64(keys.clone()),
            ColumnVector::new(
                struct_ty.clone(),
                ColumnData::Struct {
                    fields: vec![(
                        alloc::boxed::Box::from("s"),
                        utf8_col_from_strings(&big_strs),
                    )],
                    len: n,
                },
            ),
        ],
        n,
    )];
    assert!(matches!(
        run_asof_collect(
            &lb_struct_big,
            &[LogicalType::Int64, struct_ty],
            &rb_plain,
            &i1,
            &spec,
            &spill_pool(),
            1
        ),
        Err(EngineError::OutOfMemory)
    ));

    // 4. Control: left-side `List(Utf8)` fitting inside budget still spills and succeeds cleanly.
    let (out_ok, spilled_ok) = run_asof_collect(
        &mk_list_lb(&small_strs),
        &[LogicalType::Int64, list_ty],
        &rb_plain,
        &i1,
        &spec,
        &spill_pool(),
        1,
    )
    .unwrap();
    assert!(spilled_ok > 0);
    assert_eq!(total_rows(&out_ok), n);
}

#[test]
fn spilled_asof_left_unmatched_multi_chunk_drain_and_cancellation() {
    let extra = 502usize;
    let total_left = BATCH_SIZE + extra;

    let mut b0_ord = vec![0i64; BATCH_SIZE];
    b0_ord[0] = 10;
    b0_ord[1] = 20;
    let mut b0_val = ValidityBitmap::all_null(BATCH_SIZE);
    b0_val.set_valid(0);
    b0_val.set_valid(1);
    let b0 = batch_of(
        vec![
            col_i64_val(b0_ord, b0_val),
            col_i64((0..BATCH_SIZE as i64).collect()),
        ],
        BATCH_SIZE,
    );
    let b1 = batch_of(
        vec![
            col_i64_val(vec![0i64; extra], ValidityBitmap::all_null(extra)),
            col_i64((BATCH_SIZE as i64..total_left as i64).collect()),
        ],
        extra,
    );
    let lb = vec![b0, b1];
    let rb = vec![batch_of(
        vec![col_i64(vec![10, 20]), col_i64(vec![100, 200])],
        2,
    )];
    let schema = [LogicalType::Int64, LogicalType::Int64];
    let spec = asof_spec(JoinKind::AsofLeft, false, 0, 0, AsofCmp::Ge, None);
    let spill_512 = || BudgetPool::new(512, Some(Arc::new(MemSpillIo::new(8 << 20))));

    let (out, spilled) =
        run_asof_collect(&lb, &schema, &rb, &schema, &spec, &spill_512(), 1).unwrap();
    assert!(spilled > 0);
    assert_eq!(out.len(), 3);
    assert_eq!(out[0].len(), BATCH_SIZE);
    assert_eq!(out[1].len(), extra - 2);
    assert_eq!(out[2].len(), 2);
    for (i, b) in out.iter().enumerate() {
        assert_eq!(b.seq().0, i as u64);
    }

    let mut expected_id = 2i64;
    for b in &out[..2] {
        for r in 0..b.len() {
            assert_eq!(
                b.columns[1].slice_row_typed_scalar(r),
                ScalarValue::Int64(expected_id)
            );
            assert_eq!(b.columns[2].slice_row_typed_scalar(r), ScalarValue::Null);
            assert_eq!(b.columns[3].slice_row_typed_scalar(r), ScalarValue::Null);
            expected_id += 1;
        }
    }
    assert_eq!(expected_id, total_left as i64);
    assert_eq!(
        out[2].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Int64(100)
    );
    assert_eq!(
        out[2].columns[3].slice_row_typed_scalar(1),
        ScalarValue::Int64(200)
    );

    // Cancel immediately after first streamed disqualified chunk.
    let flag = Arc::new(AtomicBool::new(false));
    let cancel_tok = FlagCancel(Arc::clone(&flag));
    let mut partial_sink = CancelAfterSink::collecting(1, flag);
    let res = super::super::asof_merge_join_batches_into_sink(
        &lb,
        &schema,
        &rb,
        &schema,
        &spec,
        &spill_512(),
        1,
        &InlineExecutor,
        &cancel_tok,
        &mut partial_sink,
    );
    assert!(matches!(res, Err(EngineError::Cancelled)));
    assert_eq!(partial_sink.batches.len(), 1);
    assert_eq!(partial_sink.batches[0].len(), BATCH_SIZE);
    assert_eq!(partial_sink.batches[0].seq().0, 0);

    // All-disqualified left side on spilled `AsofLeft`: avoids spilling right side.
    let all_null_b0 = batch_of(
        vec![
            col_i64_val(vec![0i64; BATCH_SIZE], ValidityBitmap::all_null(BATCH_SIZE)),
            col_i64((0..BATCH_SIZE as i64).collect()),
        ],
        BATCH_SIZE,
    );
    let all_null_lb = vec![all_null_b0, lb[1].clone()];
    let (all_disq_out, all_disq_spilled) =
        run_asof_collect(&all_null_lb, &schema, &rb, &schema, &spec, &spill_512(), 1).unwrap();
    assert_eq!(all_disq_spilled, 0);
    assert_eq!(all_disq_out.len(), 2);
    assert_eq!(all_disq_out[0].len(), BATCH_SIZE);
    assert_eq!(all_disq_out[1].len(), extra);
    assert_eq!(all_disq_out[0].seq().0, 0);
    assert_eq!(all_disq_out[1].seq().0, 1);

    // Mixed disqualified + qualified left rows against an all-disqualified right side.
    let all_null_rb = vec![batch_of(
        vec![
            col_i64_val(vec![0, 0], ValidityBitmap::all_null(2)),
            col_i64(vec![100, 200]),
        ],
        2,
    )];
    let (mixed_rnull_out, mixed_rnull_spilled) =
        run_asof_collect(&lb, &schema, &all_null_rb, &schema, &spec, &spill_512(), 1).unwrap();
    assert!(mixed_rnull_spilled > 0);
    assert_eq!(mixed_rnull_out.len(), 3);
    assert_eq!(mixed_rnull_out[0].len(), BATCH_SIZE);
    assert_eq!(mixed_rnull_out[1].len(), extra - 2);
    assert_eq!(mixed_rnull_out[2].len(), 2);
    for (i, b) in mixed_rnull_out.iter().enumerate() {
        assert_eq!(b.seq().0, i as u64);
        for r in 0..b.len() {
            assert_eq!(b.columns[2].slice_row_typed_scalar(r), ScalarValue::Null);
            assert_eq!(b.columns[3].slice_row_typed_scalar(r), ScalarValue::Null);
        }
    }

    // Spilled `AsofInner` against an all-disqualified right side short-circuits immediately.
    let inner_spec = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let inner_pool = spill_512();
    let (inner_rnull_out, inner_rnull_spilled) = run_asof_collect(
        &lb,
        &schema,
        &all_null_rb,
        &schema,
        &inner_spec,
        &inner_pool,
        1,
    )
    .unwrap();
    assert!(inner_rnull_out.is_empty());
    assert!(inner_rnull_spilled > 0);
    assert_eq!(inner_pool.used(), 0);

    // Budget accounting (`acct`) enforced on streamed disqualified `Utf8` rows.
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
    let big_payloads: Vec<alloc::string::String> = (0..BATCH_SIZE)
        .map(|i| alloc::format!("disq_stream_payload_{i:06}_{}", "x".repeat(20)))
        .collect();
    let row_bytes = big_payloads[0].len();
    let lb_str: Vec<OwnedBatch> = (0..3usize)
        .map(|chunk_idx| {
            let mut val = ValidityBitmap::all_null(BATCH_SIZE);
            let mut ord = vec![0i64; BATCH_SIZE];
            if chunk_idx == 2 {
                val.set_valid(0);
                ord[0] = 10;
            }
            batch_of(
                vec![col_i64_val(ord, val), utf8_col_from_strings(&big_payloads)],
                BATCH_SIZE,
            )
        })
        .collect();
    let str_l_schema = [LogicalType::Int64, LogicalType::Utf8];
    let stream_limit = BATCH_SIZE * row_bytes + 32_768;
    let collect_pool = BudgetPool::new(stream_limit, Some(Arc::new(MemSpillIo::new(16 << 20))));
    assert!(matches!(
        run_asof_collect(
            &lb_str,
            &str_l_schema,
            &rb,
            &schema,
            &spec,
            &collect_pool,
            1
        ),
        Err(EngineError::OutOfMemory)
    ));
    assert_eq!(collect_pool.used(), 0);

    let stream_pool = BudgetPool::new(stream_limit, Some(Arc::new(MemSpillIo::new(16 << 20))));
    let mut drop_sink = DroppingCountSink {
        rows: 0,
        next_seq: 0,
    };
    let spilled_stream = super::super::asof_merge_join_batches_into_sink(
        &lb_str,
        &str_l_schema,
        &rb,
        &schema,
        &spec,
        &stream_pool,
        1,
        &InlineExecutor,
        &NeverCancel,
        &mut drop_sink,
    )
    .unwrap();
    assert!(spilled_stream > 0);
    assert_eq!(drop_sink.rows, 3 * BATCH_SIZE);
    assert_eq!(drop_sink.next_seq, 4);
    assert_eq!(stream_pool.used(), 0);
}

#[test]
fn asof_empty_right_inner_validates_variant_in_o1_memory_and_respects_gate() {
    let empty_r: Vec<OwnedBatch> = Vec::new();
    let make_inner_spec = |left_col: usize, tol: Option<AsofTolerance>| {
        asof_spec(JoinKind::AsofInner, false, left_col, 0, AsofCmp::Ge, tol)
    };

    // 1. Large Utf8 left (4,096 rows), empty right -> O(1) early exit without OOM.
    let lb_utf8: Vec<OwnedBatch> = (0..2)
        .map(|bi| {
            let vals: Vec<alloc::string::String> = (0..BATCH_SIZE)
                .map(|i| alloc::format!("k_{bi}_{i:04}"))
                .collect();
            batch_of(vec![utf8_col_from_strings(&vals)], BATCH_SIZE)
        })
        .collect();
    let (out_utf8, spilled_utf8) = run_asof_collect(
        &lb_utf8,
        &[LogicalType::Utf8],
        &empty_r,
        &[LogicalType::Utf8],
        &make_inner_spec(0, None),
        &BudgetPool::new(arena_bytes(&lb_utf8) + 4_096, None),
        1,
    )
    .unwrap();
    assert_eq!(spilled_utf8, 0);
    assert!(out_utf8.is_empty());

    // 2. Large valid Variant left (4,096 Int64 rows), empty right -> O(1) validate & Ok(0).
    let lb_var_ok: Vec<OwnedBatch> = (0..2)
        .map(|bi| {
            let vals: Vec<ScalarValue> = (0..BATCH_SIZE)
                .map(|i| ScalarValue::Int64((bi * BATCH_SIZE + i) as i64))
                .collect();
            batch_of(vec![variant_col_from_scalars(&vals)], BATCH_SIZE)
        })
        .collect();
    let (out_var, spilled_var) = run_asof_collect(
        &lb_var_ok,
        &[LogicalType::Variant],
        &empty_r,
        &[LogicalType::Variant],
        &make_inner_spec(0, Some(AsofTolerance::Int(5))),
        &BudgetPool::new(arena_bytes(&lb_var_ok) + 4_096, None),
        1,
    )
    .unwrap();
    assert_eq!(spilled_var, 0);
    assert!(out_var.is_empty());

    // 3. Unorderable Variant (`Bool`) on left with empty right -> Err(InvalidPlan) in O(1).
    let lb_var_bad: Vec<OwnedBatch> = (0..2)
        .map(|bi| {
            let vals: Vec<ScalarValue> = (0..BATCH_SIZE)
                .map(|i| {
                    if bi == 1 && i == BATCH_SIZE - 1 {
                        ScalarValue::Bool(true)
                    } else {
                        ScalarValue::Int64((bi * BATCH_SIZE + i) as i64)
                    }
                })
                .collect();
            batch_of(vec![variant_col_from_scalars(&vals)], BATCH_SIZE)
        })
        .collect();
    assert!(matches!(
        run_asof_collect(
            &lb_var_bad,
            &[LogicalType::Variant],
            &empty_r,
            &[LogicalType::Variant],
            &make_inner_spec(0, None),
            &BudgetPool::new(arena_bytes(&lb_var_bad) + 4_096, None),
            1,
        ),
        Err(EngineError::InvalidPlan(_))
    ));

    // 4. Tolerance-incompatible Variant (`Utf8` with `AsofTolerance::Int`) on left, empty right.
    let lb_var_str = vec![batch_of(
        vec![variant_col_from_scalars(&[ScalarValue::Utf8(
            alloc::string::String::from("alpha"),
        )])],
        1,
    )];
    assert!(matches!(
        run_asof_collect(
            &lb_var_str,
            &[LogicalType::Variant],
            &empty_r,
            &[LogicalType::Variant],
            &make_inner_spec(0, Some(AsofTolerance::Int(5))),
            &BudgetPool::new(arena_bytes(&lb_var_str) + 4_096, None),
            1,
        ),
        Err(EngineError::InvalidPlan(_))
    ));

    // 5. `l_gate` filtering out unorderable Variant rows allows validation to succeed.
    let build_gated_batches = |invalid_kept: bool| -> Vec<OwnedBatch> {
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
                    vec![
                        ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(flags)),
                        variant_col_from_scalars(&vals),
                    ],
                    BATCH_SIZE,
                )
            })
            .collect()
    };
    let l_gated_schema = [LogicalType::Bool, LogicalType::Variant];
    let r_var_schema = [LogicalType::Variant];

    let lb_filtered_out = build_gated_batches(false);
    let gated_bytes = arena_bytes(&lb_filtered_out);
    assert!(matches!(
        run_asof_collect(
            &lb_filtered_out,
            &l_gated_schema,
            &empty_r,
            &r_var_schema,
            &make_inner_spec(1, None),
            &BudgetPool::new(gated_bytes + 4_096, None),
            1,
        ),
        Err(EngineError::InvalidPlan(_))
    ));
    let mut ra_keep = crate::ir::ExprArena::new();
    let rid_keep = ra_keep.col(crate::ir::ColId(0));
    let mut gated_spec =
        JoinSpec::new(JoinKind::AsofInner, vec![], vec![]).with_residual_arena(ra_keep, rid_keep);
    gated_spec.asof = Some(AsofSpec {
        left_col: 1,
        right_col: 0,
        cmp: AsofCmp::Ge,
        tolerance: None,
    });
    let (out_gated, spilled_gated) = run_asof_collect(
        &lb_filtered_out,
        &l_gated_schema,
        &empty_r,
        &r_var_schema,
        &gated_spec,
        &BudgetPool::new(gated_bytes + 4_096, None),
        1,
    )
    .unwrap();
    assert_eq!(spilled_gated, 0);
    assert!(out_gated.is_empty());

    let lb_kept_bad = build_gated_batches(true);
    assert!(matches!(
        run_asof_collect(
            &lb_kept_bad,
            &l_gated_schema,
            &empty_r,
            &r_var_schema,
            &gated_spec,
            &BudgetPool::new(arena_bytes(&lb_kept_bad) + 4_096, None),
            1,
        ),
        Err(EngineError::InvalidPlan(_))
    ));
}

#[test]
fn asof_single_threaded_tiers_release_entries_before_string_emission() {
    let n = BATCH_SIZE;
    let payloads: Vec<alloc::string::String> = (0..n)
        .map(|i| alloc::format!("payload_string_row_idx_{i:09}"))
        .collect();
    let expected_str_bytes: usize = payloads.iter().map(alloc::string::String::len).sum();
    assert_eq!(expected_str_bytes, n * 32);
    let rev_ord: Vec<i64> = (0..n as i64).rev().collect();
    let spec_no_eq = asof_spec(JoinKind::AsofInner, false, 0, 0, AsofCmp::Ge, None);
    let spec_eq = asof_spec(JoinKind::AsofInner, true, 1, 1, AsofCmp::Ge, None);

    // Tier 1 (`AsOfEntry16`, `num_parts == 1`, no eq key).
    let lb1 = vec![batch_of(
        vec![col_i64(rev_ord.clone()), utf8_col_from_strings(&payloads)],
        n,
    )];
    let rb1 = vec![batch_of(vec![col_i64(rev_ord.clone())], n)];
    assert_tight_asof_tier(
        &lb1,
        &[LogicalType::Int64, LogicalType::Utf8],
        &rb1,
        &[LogicalType::Int64],
        &spec_no_eq,
        16,
        3 * n,
        expected_str_bytes,
        n,
    );

    // Tier 2 (`AsOfEntry24`, `Exact64` eq key, `num_parts == 1`).
    let eq64: Vec<i64> = (0..n as i64).map(|i| i % 8).collect();
    let lb2 = vec![batch_of(
        vec![
            col_i64(eq64.clone()),
            col_i64(rev_ord.clone()),
            utf8_col_from_strings(&payloads),
        ],
        n,
    )];
    let rb2 = vec![batch_of(vec![col_i64(eq64), col_i64(rev_ord.clone())], n)];
    assert_tight_asof_tier(
        &lb2,
        &[LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8],
        &rb2,
        &[LogicalType::Int64, LogicalType::Int64],
        &spec_eq,
        24,
        3 * n,
        expected_str_bytes,
        n,
    );

    // Tier 2 (`AsOfEntry24`, `Hashed` Utf8 eq key, `num_parts == 1`).
    let eq_strs: Vec<alloc::string::String> =
        (0..n).map(|i| alloc::format!("g{}", i % 8)).collect();
    let lb2h = vec![batch_of(
        vec![
            utf8_col_from_strings(&eq_strs),
            col_i64(rev_ord.clone()),
            utf8_col_from_strings(&payloads),
        ],
        n,
    )];
    let rb2h = vec![batch_of(
        vec![utf8_col_from_strings(&eq_strs), col_i64(rev_ord)],
        n,
    )];
    assert_tight_asof_tier(
        &lb2h,
        &[LogicalType::Utf8, LogicalType::Int64, LogicalType::Utf8],
        &rb2h,
        &[LogicalType::Utf8, LogicalType::Int64],
        &spec_eq,
        24,
        3 * n,
        expected_str_bytes,
        n,
    );

    // Tier 3 (`AsOfEntry32`, `WideI128` via Date32 vs Timestamp64, `num_parts == 1`).
    let l_days: Vec<i32> = (0..n as i32).rev().collect();
    let r_ts: Vec<i64> = (0..n as i64)
        .rev()
        .map(|d| d * 86_400_000_000_000)
        .collect();
    let ts_ty = LogicalType::Timestamp64 {
        tz_id: 0,
        unit: TimeUnit::Nanosecond,
    };
    let lb3 = vec![batch_of(
        vec![
            ColumnVector::new(LogicalType::Date32, ColumnData::FlatI32(l_days)),
            utf8_col_from_strings(&payloads),
        ],
        n,
    )];
    let rb3 = vec![batch_of(
        vec![ColumnVector::new(ts_ty.clone(), ColumnData::FlatI64(r_ts))],
        n,
    )];
    assert_tight_asof_tier(
        &lb3,
        &[LogicalType::Date32, LogicalType::Utf8],
        &rb3,
        &[ts_ty],
        &spec_no_eq,
        32,
        3 * n,
        expected_str_bytes,
        n,
    );

    // Multi-partition single-threaded Tier 1 (`m = 4,200`, `num_parts = 16`, `InlineExecutor`).
    let m = 4_200usize;
    let m_entries = m + m + m.div_ceil(16);
    {
        let eq_i32: Vec<i32> = (0..m as i32).map(|i| i % 64).collect();
        let ord: Vec<i64> = (0..m as i64).rev().collect();
        let small_payloads: Vec<alloc::string::String> = (0..m)
            .map(|i| alloc::format!("part_payload_row_{i:07}"))
            .collect();
        let total_str_bytes: usize = small_payloads.iter().map(alloc::string::String::len).sum();
        assert_eq!(total_str_bytes, m * 24);
        let (mut lb, mut rb) = (Vec::new(), Vec::new());
        for start in (0..m).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(m);
            let len = end - start;
            lb.push(batch_of(
                vec![
                    col_i32(eq_i32[start..end].to_vec()),
                    col_i64(ord[start..end].to_vec()),
                    utf8_col_from_strings(&small_payloads[start..end]),
                ],
                len,
            ));
            rb.push(batch_of(
                vec![
                    col_i32(eq_i32[start..end].to_vec()),
                    col_i64(ord[start..end].to_vec()),
                ],
                len,
            ));
        }
        assert_tight_asof_tier(
            &lb,
            &[LogicalType::Int32, LogicalType::Int64, LogicalType::Utf8],
            &rb,
            &[LogicalType::Int32, LogicalType::Int64],
            &spec_eq,
            16,
            m_entries,
            total_str_bytes,
            m,
        );
    }

    // Multi-partition single-threaded `AsofLeft` Tier 1 with `rp.is_empty()` and disqualified rows.
    {
        let l_eq: Vec<i32> = (0..m as i32).map(|i| i % 64).collect();
        let r_eq: Vec<i32> = (0..m as i32).map(|i| i % 8).collect();
        let ord: Vec<i64> = (0..m as i64).collect();
        let left_payloads: Vec<alloc::string::String> = (0..m)
            .map(|i| alloc::format!("asof_left_row_id_{i:07}"))
            .collect();
        let total_str_bytes: usize = left_payloads.iter().map(alloc::string::String::len).sum();
        assert_eq!(total_str_bytes, m * 24);
        let (mut lb, mut rb, mut expected_matched) = (Vec::new(), Vec::new(), 0usize);
        for start in (0..m).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(m);
            let len = end - start;
            let (mut l_val, mut r_val) = (
                ValidityBitmap::all_valid(len),
                ValidityBitmap::all_valid(len),
            );
            for local in 0..len {
                let g = start + local;
                if g % 10 == 9 {
                    l_val.set_null(local);
                    r_val.set_null(local);
                } else if (g % 64) < 8 {
                    expected_matched += 1;
                }
            }
            lb.push(batch_of(
                vec![
                    col_i32(l_eq[start..end].to_vec()),
                    col_i64_val(ord[start..end].to_vec(), l_val),
                    utf8_col_from_strings(&left_payloads[start..end]),
                ],
                len,
            ));
            rb.push(batch_of(
                vec![
                    col_i32(r_eq[start..end].to_vec()),
                    col_i64_val(ord[start..end].to_vec(), r_val),
                ],
                len,
            ));
        }
        let spec_left = asof_spec(JoinKind::AsofLeft, true, 1, 1, AsofCmp::Ge, None);
        let (out, pool) = assert_tight_asof_tier(
            &lb,
            &[LogicalType::Int32, LogicalType::Int64, LogicalType::Utf8],
            &rb,
            &[LogicalType::Int32, LogicalType::Int64],
            &spec_left,
            16,
            m_entries,
            total_str_bytes,
            m,
        );
        let (mut actual_matched, mut actual_unmatched) = (0usize, 0usize);
        for b in &out {
            for r in 0..b.len() {
                let l_eq_v = b.columns[0].slice_row_typed_scalar(r);
                let l_ord_v = b.columns[1].slice_row_typed_scalar(r);
                let r_eq_v = b.columns[3].slice_row_typed_scalar(r);
                let r_ord_v = b.columns[4].slice_row_typed_scalar(r);
                if matches!(l_eq_v, ScalarValue::Int32(k) if k < 8) && l_ord_v != ScalarValue::Null
                {
                    assert_eq!(r_eq_v, l_eq_v);
                    assert!(
                        matches!((l_ord_v, r_ord_v), (ScalarValue::Int64(l), ScalarValue::Int64(rv)) if rv <= l)
                    );
                    actual_matched += 1;
                } else {
                    assert_eq!(r_eq_v, ScalarValue::Null);
                    assert_eq!(r_ord_v, ScalarValue::Null);
                    actual_unmatched += 1;
                }
            }
        }
        assert_eq!(actual_matched, expected_matched);
        assert_eq!(actual_unmatched, m - expected_matched);
        drop(out);
        assert_eq!(pool.used(), 0);
    }
}

#[test]
fn asof_empty_right_left_streams_o1_memory_with_null_padding() {
    let empty_r: Vec<OwnedBatch> = Vec::new();
    let make_left_spec =
        |left_col: usize| asof_spec(JoinKind::AsofLeft, false, left_col, 0, AsofCmp::Ge, None);

    // 1. 4,096 Utf8 rows under `l_arena + 4_096` streams in O(BATCH_SIZE) with NULL right columns.
    let lb_utf8: Vec<OwnedBatch> = (0..2)
        .map(|bi| {
            let vals: Vec<alloc::string::String> = (0..BATCH_SIZE)
                .map(|i| alloc::format!("left_utf8_key_{bi}_{i:08}"))
                .collect();
            let ids: Vec<i64> = (0..BATCH_SIZE)
                .map(|i| (bi * BATCH_SIZE + i) as i64)
                .collect();
            batch_of(vec![utf8_col_from_strings(&vals), col_i64(ids)], BATCH_SIZE)
        })
        .collect();
    let l_schema = [LogicalType::Utf8, LogicalType::Int64];
    let r_schema = [LogicalType::Utf8, LogicalType::Int64];
    let l_bytes = arena_bytes(&lb_utf8);
    let tight = BudgetPool::new(l_bytes + 4_096, None);
    let (out, spilled) = run_asof_collect(
        &lb_utf8,
        &l_schema,
        &empty_r,
        &r_schema,
        &make_left_spec(0),
        &tight,
        1,
    )
    .unwrap();
    assert_eq!(spilled, 0);
    assert_eq!(out.len(), 2);
    let mut expected_row = 0usize;
    for (bi, b) in out.iter().enumerate() {
        assert_eq!(b.seq().0, bi as u64);
        assert_eq!(b.len(), BATCH_SIZE);
        for r in 0..b.len() {
            assert_eq!(
                b.columns[0].slice_row_typed_scalar(r),
                ScalarValue::Utf8(alloc::format!("left_utf8_key_{bi}_{r:08}"))
            );
            assert_eq!(
                b.columns[1].slice_row_typed_scalar(r),
                ScalarValue::Int64(expected_row as i64)
            );
            assert_eq!(b.columns[2].slice_row_typed_scalar(r), ScalarValue::Null);
            assert_eq!(b.columns[3].slice_row_typed_scalar(r), ScalarValue::Null);
            expected_row += 1;
        }
    }
    assert_eq!(expected_row, 2 * BATCH_SIZE);
    drop(out);
    assert_eq!(tight.used(), 0);

    // 2. Unorderable Variant rejects, while gating it out via `l_gate` streams all rows NULL-padded.
    let lb_gated: Vec<OwnedBatch> = (0..2)
        .map(|bi| {
            let mut flags = vec![1u8; BATCH_SIZE];
            let mut vals: Vec<ScalarValue> = (0..BATCH_SIZE)
                .map(|i| ScalarValue::Int64((bi * BATCH_SIZE + i) as i64))
                .collect();
            if bi == 1 {
                flags[BATCH_SIZE - 1] = 0;
                vals[BATCH_SIZE - 1] = ScalarValue::Bool(true);
            }
            batch_of(
                vec![
                    ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(flags)),
                    variant_col_from_scalars(&vals),
                ],
                BATCH_SIZE,
            )
        })
        .collect();
    let l_gated_schema = [LogicalType::Bool, LogicalType::Variant];
    let r_var_schema = [LogicalType::Variant];
    let gated_bytes = arena_bytes(&lb_gated);
    assert!(matches!(
        run_asof_collect(
            &lb_gated,
            &l_gated_schema,
            &empty_r,
            &r_var_schema,
            &make_left_spec(1),
            &BudgetPool::new(gated_bytes + 4_096, None),
            1
        ),
        Err(EngineError::InvalidPlan(_))
    ));
    let mut ra = crate::ir::ExprArena::new();
    let rid = ra.col(crate::ir::ColId(0));
    let mut gated_spec =
        JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]).with_residual_arena(ra, rid);
    gated_spec.asof = Some(AsofSpec {
        left_col: 1,
        right_col: 0,
        cmp: AsofCmp::Ge,
        tolerance: None,
    });
    let (out_gated, spilled_gated) = run_asof_collect(
        &lb_gated,
        &l_gated_schema,
        &empty_r,
        &r_var_schema,
        &gated_spec,
        &BudgetPool::new(gated_bytes + 4_096, None),
        1,
    )
    .unwrap();
    assert_eq!(spilled_gated, 0);
    assert_eq!(total_rows(&out_gated), 2 * BATCH_SIZE);
    assert_eq!(
        out_gated[1].columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
        ScalarValue::Bool(true)
    );
    assert_eq!(
        out_gated[1].columns[2].slice_row_typed_scalar(BATCH_SIZE - 1),
        ScalarValue::Null
    );

    // 3. Cancellation mid-stream returns `Err(EngineError::Cancelled)`.
    assert!(matches!(
        run_asof_with(
            &lb_utf8,
            &l_schema,
            &empty_r,
            &r_schema,
            &make_left_spec(0),
            &BudgetPool::new(l_bytes + 4_096, None),
            1,
            &InlineExecutor,
            &CancelAfterN::new(3),
        ),
        Err(EngineError::Cancelled)
    ));
}

#[cfg(feature = "std")]
#[test]
fn asof_parallel_partitions_release_budget_and_worker_pairs_before_string_emission() {
    let m = 4_800usize;
    let workers = 4usize;
    let num_parts = 16usize;
    let exec = crate::host::ThreadPoolExecutor::new(workers);
    let payloads: Vec<alloc::string::String> = (0..m)
        .map(|i| alloc::format!("parallel_asof_utf8_payload_row_sequence_index_{i:06}"))
        .collect();
    let total_str_bytes: usize = payloads.iter().map(alloc::string::String::len).sum();
    assert_eq!(total_str_bytes, m * 52);

    let (mut lb, mut rb, mut expected_matched) = (Vec::new(), Vec::new(), 0usize);
    for start in (0..m).step_by(BATCH_SIZE) {
        let end = (start + BATCH_SIZE).min(m);
        let len = end - start;
        let (mut l_eq, mut l_ord, mut l_val) = (
            Vec::with_capacity(len),
            Vec::with_capacity(len),
            ValidityBitmap::all_valid(len),
        );
        let (mut r_eq, mut r_ord, mut r_val) = (
            Vec::with_capacity(len),
            Vec::with_capacity(len),
            ValidityBitmap::all_valid(len),
        );
        for local in 0..len {
            let g = start + local;
            let leq = (g % 64) as i64;
            l_eq.push(leq);
            l_ord.push(g as i64);
            if g % 8 == 7 {
                l_val.set_null(local);
            } else if leq != 0 {
                expected_matched += 1;
            }
            r_eq.push(((g % 63) + 1) as i64);
            r_ord.push(if g < 63 { 0 } else { g as i64 });
            if g >= 63 && g % 12 == 11 {
                r_val.set_null(local);
            }
        }
        lb.push(batch_of(
            vec![
                col_i64(l_eq),
                col_i64_val(l_ord, l_val),
                utf8_col_from_strings(&payloads[start..end]),
            ],
            len,
        ));
        rb.push(batch_of(
            vec![col_i64(r_eq), col_i64_val(r_ord, r_val)],
            len,
        ));
    }

    let l_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
    let r_schema = [LogicalType::Int64, LogicalType::Int64];
    let spec = asof_spec(JoinKind::AsofLeft, true, 1, 1, AsofCmp::Ge, None);

    let entry_sz = core::mem::size_of::<AsOfEntry24>();
    let est = arena_pair_bytes(&lb, &rb) + (m + m + workers * m.div_ceil(num_parts)) * entry_sz;
    let limit = est + 4_096;
    assert!(est + total_str_bytes > limit);
    let pool = BudgetPool::new(limit, None);

    let (out, spilled) = run_asof_with(
        &lb,
        &l_schema,
        &rb,
        &r_schema,
        &spec,
        &pool,
        7,
        &exec,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(spilled, 0);
    let mut actual_matched = 0usize;
    for b in &out {
        for r in 0..b.len() {
            let l_eq_v = b.columns[0].slice_row_typed_scalar(r);
            let l_ord_v = b.columns[1].slice_row_typed_scalar(r);
            let r_eq_v = b.columns[3].slice_row_typed_scalar(r);
            let r_ord_v = b.columns[4].slice_row_typed_scalar(r);
            if l_eq_v != ScalarValue::Int64(0) && l_ord_v != ScalarValue::Null {
                assert_eq!(r_eq_v, l_eq_v);
                assert!(
                    matches!((l_ord_v, r_ord_v), (ScalarValue::Int64(l), ScalarValue::Int64(rv)) if rv <= l)
                );
                actual_matched += 1;
            } else {
                assert_eq!(r_eq_v, ScalarValue::Null);
                assert_eq!(r_ord_v, ScalarValue::Null);
            }
        }
    }
    assert_eq!(total_rows(&out), m);
    assert_eq!(actual_matched, expected_matched);
    drop(out);
    assert_eq!(pool.used(), 0);
}

#[test]
fn range_single_threaded_primitive_u64_releases_partitions_before_string_emission() {
    let m = 4_200usize;
    let num_parts = 16usize;
    let payloads: Vec<alloc::string::String> = (0..m)
        .map(|i| alloc::format!("range_join_utf8_payload_row_id_{i:05}"))
        .collect();
    let total_str_bytes: usize = payloads.iter().map(alloc::string::String::len).sum();
    assert_eq!(total_str_bytes, m * 36);

    let (mut lb, mut rb) = (Vec::new(), Vec::new());
    for start in (0..m).step_by(BATCH_SIZE) {
        let end = (start + BATCH_SIZE).min(m);
        let len = end - start;
        let eq: Vec<i64> = (start..end).map(|i| (i % 64) as i64).collect();
        let ord: Vec<i64> = (start..end).map(|i| i as i64).collect();
        lb.push(batch_of(
            vec![
                col_i64(eq.clone()),
                col_i64(ord.clone()),
                utf8_col_from_strings(&payloads[start..end]),
            ],
            len,
        ));
        rb.push(batch_of(
            vec![col_i64(eq), col_i64(ord.clone()), col_i64(ord)],
            len,
        ));
    }

    let l_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
    let r_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];
    let spec = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
    let range = between_spec(1, 1, 2);

    let base = arena_pair_bytes(&lb, &rb);
    let mut part_counts = [0usize; 16];
    for i in 0..m {
        let h = part_hash_u64(encode_i64((i % 64) as i64), 1);
        part_counts[(h >> 60) as usize] += 1;
    }
    let max_part = part_counts.into_iter().max().unwrap();
    let actual_l_scratch =
        max_part.max(m.div_ceil(num_parts)) * core::mem::size_of::<AsOfEntry24>();
    let sweep_est = m * core::mem::size_of::<AsOfEntry24>()
        + m * core::mem::size_of::<RightInterval32>()
        + actual_l_scratch;
    let limit = base + sweep_est + 4_096;
    assert!(base + sweep_est + total_str_bytes > limit);
    let pool = BudgetPool::new(limit, None);

    let out = run_range_collect(&lb, &l_schema, &rb, &r_schema, &spec, range, &pool, 1).unwrap();
    assert!(pool.peak() >= base + sweep_est);
    assert_eq!(total_rows(&out), m);
    for (idx, b) in out.iter().enumerate() {
        assert_eq!(b.seq().0, idx as u64);
        for r in 0..b.len() {
            assert_eq!(
                b.columns[1].slice_row_typed_scalar(r),
                b.columns[4].slice_row_typed_scalar(r)
            );
        }
    }
    drop(out);
    assert_eq!(pool.used(), 0);
}

#[test]
fn range_output_emitter_flush_keeps_batch_seq_contiguous_with_residual_and_semi() {
    let total = BATCH_SIZE + 952;
    let (mut lb, mut rb) = (Vec::new(), Vec::new());
    for start in (0..total).step_by(BATCH_SIZE) {
        let end = (start + BATCH_SIZE).min(total);
        let len = end - start;
        let ord: Vec<i64> = (start..end).map(|i| i as i64).collect();
        let flags: Vec<u8> = (start..end).map(|i| u8::from(i >= BATCH_SIZE)).collect();
        lb.push(batch_of(
            vec![
                col_i64(ord.clone()),
                ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(flags)),
            ],
            len,
        ));
        rb.push(batch_of(vec![col_i64(ord.clone()), col_i64(ord)], len));
    }

    let l_schema = [LogicalType::Int64, LogicalType::Bool];
    let r_schema = [LogicalType::Int64, LogicalType::Int64];
    let range = between_spec(0, 0, 1);
    let pool = BudgetPool::new(usize::MAX, None);

    for kind in [JoinKind::Inner, JoinKind::Semi] {
        let mut ra = crate::ir::ExprArena::new();
        let rid = ra.col(crate::ir::ColId(1));
        let spec = JoinSpec::new(kind, vec![], vec![]).with_residual_arena(ra, rid);
        let out =
            run_range_collect(&lb, &l_schema, &rb, &r_schema, &spec, range, &pool, 1).unwrap();
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].len(), 952);
        assert_eq!(out[0].seq().0, 0);
    }
}

#[test]
fn range_keyless_single_threaded_releases_l_scratch_before_string_emission() {
    let n = 3_000usize;
    let payloads: Vec<alloc::string::String> = (0..n)
        .map(|i| alloc::format!("keyless_range_{i:06}"))
        .collect();
    let total_str_bytes: usize = payloads.iter().map(alloc::string::String::len).sum();
    assert_eq!(total_str_bytes, n * 20);
    let first_chunk_str_bytes = BATCH_SIZE * 20;

    let (mut lb, mut rb) = (Vec::new(), Vec::new());
    for start in (0..n).step_by(BATCH_SIZE) {
        let end = (start + BATCH_SIZE).min(n);
        let len = end - start;
        let ord: Vec<i64> = (start..end).map(|i| (n - 1 - i) as i64).collect();
        lb.push(batch_of(
            vec![
                col_i64(ord.clone()),
                utf8_col_from_strings(&payloads[start..end]),
            ],
            len,
        ));
        rb.push(batch_of(vec![col_i64(ord.clone()), col_i64(ord)], len));
    }

    let l_schema = [LogicalType::Int64, LogicalType::Utf8];
    let r_schema = [LogicalType::Int64, LogicalType::Int64];
    let spec = JoinSpec::new(JoinKind::Inner, vec![], vec![]);
    let range = between_spec(0, 0, 1);

    let base = arena_pair_bytes(&lb, &rb);
    let l_scratch_bytes = n * core::mem::size_of::<AsOfEntry24>();
    let sweep_est = n * core::mem::size_of::<AsOfEntry24>()
        + n * core::mem::size_of::<RightInterval32>()
        + l_scratch_bytes;
    let limit = base + sweep_est + 4_096;
    assert!(base + sweep_est + first_chunk_str_bytes > limit);
    assert!(first_chunk_str_bytes < l_scratch_bytes);
    let pool = BudgetPool::new(limit, None);

    let out = run_range_collect(&lb, &l_schema, &rb, &r_schema, &spec, range, &pool, 1).unwrap();
    assert_eq!(total_rows(&out), n);
    for (idx, b) in out.iter().enumerate() {
        assert_eq!(b.seq().0, idx as u64);
        for r in 0..b.len() {
            let ord_v = b.columns[0].slice_row_typed_scalar(r);
            assert_eq!(ord_v, b.columns[2].slice_row_typed_scalar(r));
            assert_eq!(ord_v, b.columns[3].slice_row_typed_scalar(r));
            if let ScalarValue::Int64(k) = ord_v {
                assert_eq!(
                    b.columns[1].slice_row_typed_scalar(r),
                    ScalarValue::Utf8(payloads[n - 1 - k as usize].clone())
                );
            } else {
                panic!("expected Int64 order key");
            }
        }
    }
    drop(out);
    assert_eq!(pool.used(), 0);
}

#[cfg(all(feature = "std", not(target_family = "wasm")))]
#[test]
fn range_parallel_outer_and_semi_release_budgets_before_finish_outer() {
    let m = 4_800usize;
    let workers = 4usize;
    let num_parts = 16usize;
    let num_batches = m.div_ceil(BATCH_SIZE);
    let exec = crate::host::ThreadPoolExecutor::new(workers);
    let range = between_spec(1, 1, 2);

    let mut l_counts = [0usize; 16];
    for i in 0..m {
        let h = part_hash_u64(encode_i64((i % 256) as i64), 7);
        l_counts[(h >> 60) as usize] += 1;
    }
    l_counts.sort_unstable();
    let top4_scratch: usize =
        l_counts[12..].iter().sum::<usize>() * core::mem::size_of::<AsOfEntry24>();
    let l_scratch_bytes =
        top4_scratch.max(workers * m.div_ceil(num_parts) * core::mem::size_of::<AsOfEntry24>());
    let base_sweep_est = m * core::mem::size_of::<AsOfEntry24>()
        + m * core::mem::size_of::<RightInterval32>()
        + l_scratch_bytes;

    // 1. `JoinKind::Full`: exercises both `l_hit` and `r_hit` per-worker bitmaps.
    {
        let worker_bitmap_bytes =
            workers * (num_batches + num_batches) * (32 * core::mem::size_of::<u64>());
        let sweep_est = base_sweep_est + worker_bitmap_bytes;
        let target_per_row = sweep_est.saturating_sub(1_500) / m;
        let l_len = target_per_row / 2;
        let r_len = target_per_row - l_len;
        let l_pad = "a".repeat(l_len - 16);
        let r_pad = "b".repeat(r_len - 16);
        let l_payloads: Vec<alloc::string::String> = (0..m)
            .map(|i| alloc::format!("par_fl_{l_pad}_{i:08}"))
            .collect();
        let r_payloads: Vec<alloc::string::String> = (0..m)
            .map(|i| alloc::format!("par_fr_{r_pad}_{i:08}"))
            .collect();
        assert_eq!(l_payloads[0].len(), l_len);
        assert_eq!(r_payloads[0].len(), r_len);
        let total_str_bytes = m * (l_len + r_len);

        let (mut lb, mut rb, mut expected_matched) = (Vec::new(), Vec::new(), 0usize);
        for start in (0..m).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(m);
            let len = end - start;
            let (mut l_eq, mut r_eq) = (Vec::with_capacity(len), Vec::with_capacity(len));
            let ord: Vec<i64> = (start..end).map(|i| i as i64).collect();
            for i in start..end {
                let k = (i % 256) as i64;
                l_eq.push(k);
                if k < 64 {
                    r_eq.push(k);
                    expected_matched += 1;
                } else {
                    r_eq.push(256 + k);
                }
            }
            lb.push(batch_of(
                vec![
                    col_i64(l_eq),
                    col_i64(ord.clone()),
                    utf8_col_from_strings(&l_payloads[start..end]),
                ],
                len,
            ));
            rb.push(batch_of(
                vec![
                    col_i64(r_eq),
                    col_i64(ord.clone()),
                    col_i64(ord),
                    utf8_col_from_strings(&r_payloads[start..end]),
                ],
                len,
            ));
        }
        assert_eq!(lb.len(), num_batches);
        assert_eq!(rb.len(), num_batches);

        let l_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
        let r_schema = [
            LogicalType::Int64,
            LogicalType::Int64,
            LogicalType::Int64,
            LogicalType::Utf8,
        ];
        let base = arena_pair_bytes(&lb, &rb);
        let limit = base + sweep_est + 1_024;
        assert!(base + total_str_bytes <= limit);
        assert!(base + total_str_bytes + worker_bitmap_bytes > limit);
        let pool = BudgetPool::new(limit, None);

        let out = run_range_with(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &JoinSpec::new(JoinKind::Full, vec![0], vec![0]),
            range,
            &pool,
            7,
            &exec,
            &NeverCancel,
        )
        .unwrap();
        assert!(pool.peak() >= base + sweep_est);
        let (mut matched, mut left_only, mut right_only) = (0usize, 0usize, 0usize);
        for b in &out {
            for r in 0..b.len() {
                match (
                    b.columns[1].slice_row_typed_scalar(r),
                    b.columns[4].slice_row_typed_scalar(r),
                ) {
                    (ScalarValue::Int64(l), ScalarValue::Int64(rv)) => {
                        assert_eq!(l, rv);
                        assert_eq!(
                            b.columns[0].slice_row_typed_scalar(r),
                            b.columns[3].slice_row_typed_scalar(r)
                        );
                        matched += 1;
                    }
                    (ScalarValue::Int64(l), ScalarValue::Null) => {
                        assert!(l % 256 >= 64);
                        assert_eq!(b.columns[6].slice_row_typed_scalar(r), ScalarValue::Null);
                        left_only += 1;
                    }
                    (ScalarValue::Null, ScalarValue::Int64(rv)) => {
                        assert!(rv % 256 >= 64);
                        assert_eq!(b.columns[2].slice_row_typed_scalar(r), ScalarValue::Null);
                        right_only += 1;
                    }
                    other => panic!("unexpected full-outer row: {other:?}"),
                }
            }
        }
        assert_eq!(matched, expected_matched);
        assert_eq!(left_only, m - expected_matched);
        assert_eq!(right_only, m - expected_matched);
        drop(out);
        assert_eq!(pool.used(), 0);
    }

    // 2. `JoinKind::Semi`: marks hits into per-worker `l_hit` bitmaps and emits in `finish_outer`.
    {
        let worker_bitmap_bytes = workers * num_batches * (32 * core::mem::size_of::<u64>());
        let sweep_est = base_sweep_est + worker_bitmap_bytes;
        let semi_len = (sweep_est / m).max(24) + 2;
        let matched_count = (sweep_est.saturating_sub(512) / semi_len).min(m);
        let semi_pad = "s".repeat(semi_len - 18);
        let l_payloads: Vec<alloc::string::String> = (0..m)
            .map(|i| alloc::format!("par_sm_{semi_pad}_{i:010}"))
            .collect();
        assert_eq!(l_payloads[0].len(), semi_len);
        let semi_str_bytes = matched_count * semi_len;

        let (mut lb, mut rb) = (Vec::new(), Vec::new());
        for start in (0..m).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(m);
            let len = end - start;
            let eq: Vec<i64> = (start..end).map(|i| (i % 256) as i64).collect();
            let l_ord: Vec<i64> = (start..end).map(|i| i as i64).collect();
            let r_ord: Vec<i64> = (start..end)
                .map(|i| {
                    if i < matched_count {
                        i as i64
                    } else {
                        (i + 10_000) as i64
                    }
                })
                .collect();
            lb.push(batch_of(
                vec![
                    col_i64(eq.clone()),
                    col_i64(l_ord),
                    utf8_col_from_strings(&l_payloads[start..end]),
                ],
                len,
            ));
            rb.push(batch_of(
                vec![col_i64(eq), col_i64(r_ord.clone()), col_i64(r_ord)],
                len,
            ));
        }
        assert_eq!(lb.len(), num_batches);

        let l_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
        let r_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];
        let base = arena_pair_bytes(&lb, &rb);
        let limit = base + sweep_est + 512;
        assert!(base + semi_str_bytes <= limit);
        assert!(base + semi_str_bytes + worker_bitmap_bytes > limit);
        let pool = BudgetPool::new(limit, None);

        let out = run_range_with(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &JoinSpec::new(JoinKind::Semi, vec![0], vec![0]),
            range,
            &pool,
            7,
            &exec,
            &NeverCancel,
        )
        .unwrap();
        assert!(pool.peak() >= base + sweep_est);
        for b in &out {
            for r in 0..b.len() {
                if let ScalarValue::Int64(v) = b.columns[1].slice_row_typed_scalar(r) {
                    assert!((v as usize) < matched_count);
                    assert_eq!(
                        b.columns[2].slice_row_typed_scalar(r),
                        ScalarValue::Utf8(l_payloads[v as usize].clone())
                    );
                } else {
                    panic!("expected Int64 semi output order key");
                }
            }
        }
        assert_eq!(total_rows(&out), matched_count);
        drop(out);
        assert_eq!(pool.used(), 0);
    }
}

#[test]
fn range_generic_disqualified_and_inverted_between_releases_budget_before_utf8_emission() {
    let n = 3_000usize;
    let valid_l = 240usize;
    let valid_r = 10usize;
    let l_keys: Vec<alloc::string::String> = (0..n)
        .map(|i| alloc::format!("generic_order_k_{i:04}"))
        .collect();
    let l_payloads: Vec<alloc::string::String> = (0..n)
        .map(|i| alloc::format!("generic_range_utf8_payload_row_{i:06}_{}", "p".repeat(42)))
        .collect();
    assert_eq!(l_payloads[0].len(), 80);

    let r_lo: Vec<alloc::string::String> = (0..n)
        .map(|i| {
            alloc::string::String::from(if i < valid_r {
                "generic_order_k_0000"
            } else {
                "zzzzzzzzzzzzzzzzzzzz"
            })
        })
        .collect();
    let r_hi: Vec<alloc::string::String> = (0..n)
        .map(|i| {
            alloc::string::String::from(if i < valid_r {
                "generic_order_k_9999"
            } else {
                "aaaaaaaaaaaaaaaaaaaa"
            })
        })
        .collect();

    let (mut lb, mut rb) = (Vec::new(), Vec::new());
    for start in (0..n).step_by(BATCH_SIZE) {
        let end = (start + BATCH_SIZE).min(n);
        let len = end - start;
        let mut l_val = ValidityBitmap::all_null(len);
        for local in 0..len {
            if start + local < valid_l {
                l_val.set_valid(local);
            }
        }
        let l_key_col = ColumnVector::with_validity(
            LogicalType::Utf8,
            utf8_col_from_strings(&l_keys[start..end]).data,
            Some(l_val),
        );
        lb.push(batch_of(
            vec![l_key_col, utf8_col_from_strings(&l_payloads[start..end])],
            len,
        ));
        rb.push(batch_of(
            vec![
                utf8_col_from_strings(&r_lo[start..end]),
                utf8_col_from_strings(&r_hi[start..end]),
            ],
            len,
        ));
    }

    let l_schema = [LogicalType::Utf8, LogicalType::Utf8];
    let r_schema = [LogicalType::Utf8, LogicalType::Utf8];
    let spec = JoinSpec::new(JoinKind::Inner, vec![], vec![]);
    let range = between_spec(0, 0, 1);

    let base = arena_pair_bytes(&lb, &rb);
    let (l_item_bytes, r_item_bytes) =
        generic_range_item_bytes(&l_schema, &r_schema, 0, 0, Some(1));
    let sweep_est = n * l_item_bytes + n * r_item_bytes;
    let limit = base + sweep_est + 16_384;
    assert!(base + sweep_est + BATCH_SIZE * 80 > limit);
    let pool = BudgetPool::new(limit, None);

    let out = run_range_collect(&lb, &l_schema, &rb, &r_schema, &spec, range, &pool, 1).unwrap();
    assert!(pool.peak() >= base + sweep_est);
    assert_eq!(total_rows(&out), valid_l * valid_r);
    for (idx, b) in out.iter().enumerate() {
        assert_eq!(b.seq().0, idx as u64);
    }
    drop(out);
    assert_eq!(pool.used(), 0);

    // Multi-group generic range join exercising `l_refs_buf`/`r_refs_buf` reuse across groups.
    let big_grp = BATCH_SIZE + 64;
    let total_mg = big_grp + 12;
    let (mut mg_lb, mut mg_rb) = (Vec::new(), Vec::new());
    for start in (0..total_mg).step_by(BATCH_SIZE) {
        let end = (start + BATCH_SIZE).min(total_mg);
        let len = end - start;
        let eq: Vec<i64> = (start..end)
            .map(|i| if i < big_grp { 0 } else { 1 })
            .collect();
        let ord: Vec<alloc::string::String> =
            (start..end).map(|i| alloc::format!("k{i:06}")).collect();
        mg_lb.push(batch_of(
            vec![col_i64(eq.clone()), utf8_col_from_strings(&ord)],
            len,
        ));
        mg_rb.push(batch_of(
            vec![
                col_i64(eq),
                utf8_col_from_strings(&ord),
                utf8_col_from_strings(&ord),
            ],
            len,
        ));
    }
    let mg_l_schema = [LogicalType::Int64, LogicalType::Utf8];
    let mg_r_schema = [LogicalType::Int64, LogicalType::Utf8, LogicalType::Utf8];
    let mg_spec = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
    let mg_pool = BudgetPool::new(64 << 20, None);

    let out_bt = run_range_collect(
        &mg_lb,
        &mg_l_schema,
        &mg_rb,
        &mg_r_schema,
        &mg_spec,
        between_spec(1, 1, 2),
        &mg_pool,
        1,
    )
    .unwrap();
    assert_eq!(total_rows(&out_bt), total_mg);
    drop(out_bt);

    let mg_lb_small = vec![batch_of(
        vec![
            col_i64(vec![0, 1]),
            make_outline_utf8_col(["k999999", "k999999"]),
        ],
        2,
    )];
    let out_in = run_range_collect(
        &mg_lb_small,
        &mg_l_schema,
        &mg_rb,
        &mg_r_schema,
        &mg_spec,
        ineq_spec(1, 1, AsofCmp::Ge),
        &mg_pool,
        1,
    )
    .unwrap();
    assert_eq!(total_rows(&out_in), total_mg);
    drop(out_in);
    assert_eq!(mg_pool.used(), 0);
}

#[test]
fn range_finish_outer_streams_chunks_and_checks_cancellation() {
    let n = BATCH_SIZE + 128;
    let lb: Vec<OwnedBatch> = (0..n)
        .step_by(BATCH_SIZE)
        .map(|start| {
            let end = (start + BATCH_SIZE).min(n);
            batch_of(
                vec![col_i64((start as i64..end as i64).collect())],
                end - start,
            )
        })
        .collect();
    let empty_rb: Vec<OwnedBatch> = Vec::new();
    let schema = [LogicalType::Int64];
    let range = ineq_spec(0, 0, AsofCmp::Ge);
    let pool = BudgetPool::new(64 << 20, None);

    let check_cancel = |l: &[OwnedBatch], r: &[OwnedBatch], kind: JoinKind| {
        let flag = Arc::new(AtomicBool::new(false));
        let cancel = FlagCancel(Arc::clone(&flag));
        let mut sink = CancelAfterSink::collecting(1, flag);
        let spec = JoinSpec::new(kind, vec![], vec![]);
        let res = execute_range_merge_join(
            l,
            &schema,
            r,
            &schema,
            &spec,
            range,
            &pool,
            1,
            &InlineExecutor,
            &cancel,
            &mut sink,
        );
        assert!(matches!(res, Err(EngineError::Cancelled)));
        assert_eq!(sink.batches.len(), 1);
        assert_eq!(sink.batches[0].len(), BATCH_SIZE);
        assert_eq!(sink.batches[0].seq().0, 0);
    };

    for kind in [JoinKind::Left, JoinKind::Anti, JoinKind::Full] {
        check_cancel(&lb, &empty_rb, kind);
    }
    for kind in [JoinKind::Right, JoinKind::Full] {
        check_cancel(&empty_rb, &lb, kind);
    }
    let rb_one = vec![batch_of(vec![col_i64(vec![0])], 1)];
    check_cancel(&lb, &rb_one, JoinKind::Semi);
    assert_eq!(pool.used(), 0);
}

#[test]
fn bounded_domains_huge_int_tolerance_stay_fast_and_mixed_int_uint_stays_exact() {
    let huge = i128::from(u64::MAX) + 1;
    let ts_ns = LogicalType::Timestamp64 {
        unit: TimeUnit::Nanosecond,
        tz_id: 0,
    };

    // 1. Same-domain types keep fast u64 domain with `ScaledTolerance::None`.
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
            resolve_asof_key_domain(&lt, &rt, Some(AsofTolerance::Int(huge))),
            (dom, ScaledTolerance::None)
        );
    }

    let make_spec = |cmp: AsofCmp, tol: i128| {
        asof_spec(
            JoinKind::AsofInner,
            false,
            0,
            0,
            cmp,
            Some(AsofTolerance::Int(tol)),
        )
    };
    let spill_pool = || BudgetPool::new(16, Some(Arc::new(MemSpillIo::new(4 << 20))));

    // End-to-end extreme-bound matching + spill eligibility for Int64, UInt64, Date32, Timestamp64.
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
        let lb = vec![batch_of(vec![l_col], 1)];
        let rb = vec![batch_of(vec![r_col], 1)];
        let (out, spilled) = run_asof_collect(
            &lb,
            core::slice::from_ref(&ty),
            &rb,
            core::slice::from_ref(&ty),
            &make_spec(AsofCmp::Ge, huge),
            &spill_pool(),
            1,
        )
        .unwrap();
        assert!(spilled > 0);
        assert_eq!(total_rows(&out), 1);
    }

    // 2. Mixed `Int64`/`UInt64` stays on `WideI128` and enforces `AsofTolerance::Int(huge)`.
    let (mdom, mtol) = resolve_asof_key_domain(
        &LogicalType::UInt64,
        &LogicalType::Int64,
        Some(AsofTolerance::Int(huge)),
    );
    assert!(matches!(mdom, PhysicalKeyDomain::WideI128 { .. }));
    assert_eq!(mtol, ScaledTolerance::U128(huge as u128));

    let exact_diff = i128::from(u64::MAX) - i128::from(i64::MIN);
    assert!(exact_diff > huge);
    let pool = BudgetPool::new(16 << 20, None);
    let lb_u64 = vec![batch_of(vec![col_u64(vec![u64::MAX])], 1)];
    let rb_i64 = vec![batch_of(vec![col_i64(vec![i64::MIN])], 1)];
    let u1 = [LogicalType::UInt64];
    let i1 = [LogicalType::Int64];
    for (tol, exp) in [(huge, 0), (exact_diff - 1, 0), (exact_diff, 1)] {
        let (out, _) = run_asof_collect(
            &lb_u64,
            &u1,
            &rb_i64,
            &i1,
            &make_spec(AsofCmp::Ge, tol),
            &pool,
            1,
        )
        .unwrap();
        assert_eq!(total_rows(&out), exp);
    }
    for (tol, exp) in [(huge, 0), (exact_diff, 1)] {
        let (out, _) = run_asof_collect(
            &rb_i64,
            &i1,
            &lb_u64,
            &u1,
            &make_spec(AsofCmp::Le, tol),
            &pool,
            1,
        )
        .unwrap();
        assert_eq!(total_rows(&out), exp);
    }
}

#[test]
fn range_skewed_equality_key_reserves_scratch_conserves_budget_and_falls_back_to_bnl() {
    let m = 4_800usize;
    let num_parts = 16usize;
    let (mut lb, mut rb) = (Vec::new(), Vec::new());
    for start in (0..m).step_by(BATCH_SIZE) {
        let end = (start + BATCH_SIZE).min(m);
        let len = end - start;
        let eq = vec![0i64; len];
        let ord: Vec<i64> = (start..end).map(|i| (m - 1 - i) as i64).collect();
        lb.push(batch_of(
            vec![col_i64(eq.clone()), col_i64(ord.clone())],
            len,
        ));
        rb.push(batch_of(
            vec![col_i64(eq), col_i64(ord.clone()), col_i64(ord)],
            len,
        ));
    }

    let l_schema = [LogicalType::Int64, LogicalType::Int64];
    let r_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];
    let spec = JoinSpec::new(JoinKind::Full, vec![0], vec![0]);
    let range = between_spec(1, 1, 2);
    let base = arena_pair_bytes(&lb, &rb);
    let entries_bytes =
        m * core::mem::size_of::<AsOfEntry24>() + m * core::mem::size_of::<RightInterval32>();
    let full_skew_scratch = m * core::mem::size_of::<AsOfEntry24>();

    let check_run = |limit: usize, min_peak: Option<usize>, exec: &dyn Executor| {
        let pool = BudgetPool::new(limit, None);
        let out = run_range_with(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &spec,
            range,
            &pool,
            5,
            exec,
            &NeverCancel,
        )
        .unwrap();
        if let Some(p) = min_peak {
            assert!(pool.peak() >= p);
        }
        assert_eq!(total_rows(&out), m);
        drop(out);
        assert_eq!(pool.used(), 0);
    };

    // 1. Single-threaded sweep + BNL fallback.
    check_run(
        base + entries_bytes + full_skew_scratch + 1_024,
        Some(base + entries_bytes + full_skew_scratch),
        &InlineExecutor,
    );
    let init_scratch = m.div_ceil(num_parts) * core::mem::size_of::<AsOfEntry24>();
    assert!(init_scratch + 1_024 < full_skew_scratch);
    check_run(
        base + entries_bytes + init_scratch + 1_024,
        None,
        &InlineExecutor,
    );

    // 2. Parallel (4 workers): skewed delta reservation + worker bitmap zero-balance + BNL fallback.
    #[cfg(all(feature = "std", not(target_family = "wasm")))]
    {
        let workers = 4usize;
        let exec = crate::host::ThreadPoolExecutor::new(workers);
        let worker_bm = workers * (lb.len() + rb.len()) * (32 * core::mem::size_of::<u64>());
        check_run(
            base + entries_bytes + full_skew_scratch + worker_bm + 1_024,
            Some(base + entries_bytes + full_skew_scratch + worker_bm),
            &exec,
        );
        let init_par_scratch =
            workers * m.div_ceil(num_parts) * core::mem::size_of::<AsOfEntry24>();
        assert!(init_par_scratch + 1_024 < full_skew_scratch);
        check_run(
            base + entries_bytes + init_par_scratch + worker_bm + 1_024,
            None,
            &exec,
        );
    }
}

#[test]
fn asof_skewed_equality_key_reserves_scratch_falls_back_to_spill_and_conserves_budget() {
    let m = 4_800usize;
    let num_parts = 16usize;

    let build_batches = |eq_kind: u8| -> (Vec<OwnedBatch>, Vec<LogicalType>, usize) {
        let mut batches = Vec::new();
        for start in (0..m).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(m);
            let len = end - start;
            let ord_i64: Vec<i64> = (start..end).map(|i| (m - 1 - i) as i64).collect();
            let (eq_col, ord_col) = match eq_kind {
                0 => (col_i32(vec![0i32; len]), col_i64(ord_i64)),
                1 => (col_i64(vec![0i64; len]), col_i64(ord_i64)),
                2 => (
                    make_outline_utf8_col(core::iter::repeat_n("skew_key", len)),
                    col_i64(ord_i64),
                ),
                _ => {
                    let dec_ty = LogicalType::Decimal {
                        precision: 24,
                        scale: 2,
                    };
                    let dec_vals: Vec<i128> =
                        ord_i64.into_iter().map(|v| i128::from(v) * 100).collect();
                    (
                        col_i64(vec![0i64; len]),
                        ColumnVector::new(dec_ty, ColumnData::FlatI128(dec_vals)),
                    )
                }
            };
            batches.push(batch_of(vec![eq_col, ord_col], len));
        }
        let (schema, entry_sz) = match eq_kind {
            0 => (vec![LogicalType::Int32, LogicalType::Int64], 16usize),
            1 => (vec![LogicalType::Int64, LogicalType::Int64], 24usize),
            2 => (vec![LogicalType::Utf8, LogicalType::Int64], 24usize),
            _ => (
                vec![
                    LogicalType::Int64,
                    LogicalType::Decimal {
                        precision: 24,
                        scale: 2,
                    },
                ],
                32usize,
            ),
        };
        (batches, schema, entry_sz)
    };

    let spec = asof_spec(JoinKind::AsofLeft, true, 1, 1, AsofCmp::Ge, None);

    for eq_kind in 0..4u8 {
        let can_spill_tier = eq_kind <= 1;
        let (lb, schema, entry_sz) = build_batches(eq_kind);
        let rb = lb.clone();
        let base = arena_pair_bytes(&lb, &rb);
        let entries_bytes = (m + m) * entry_sz;
        let full_skew_scratch = m * entry_sz;
        let init_st_scratch = m.div_ceil(num_parts) * entry_sz;
        assert!(init_st_scratch + 1_024 < full_skew_scratch);

        // Single-threaded: fits skewed scratch delta -> stays in-memory with exact balance.
        let pool = BudgetPool::new(base + entries_bytes + full_skew_scratch + 1_024, None);
        let (out, spilled) = run_asof_collect(&lb, &schema, &rb, &schema, &spec, &pool, 9).unwrap();
        assert_eq!(spilled, 0);
        assert!(pool.peak() >= base + entries_bytes + full_skew_scratch);
        assert_eq!(total_rows(&out), m);
        drop(out);
        assert_eq!(pool.used(), 0);

        // Single-threaded: fits initial estimate only -> OOM without SpillIo, spills with SpillIo.
        let tight_no_spill = BudgetPool::new(base + entries_bytes + init_st_scratch + 1_024, None);
        assert!(matches!(
            run_asof_collect(&lb, &schema, &rb, &schema, &spec, &tight_no_spill, 9),
            Err(EngineError::OutOfMemory)
        ));
        assert_eq!(tight_no_spill.used(), 0);

        let tight_with_spill = BudgetPool::new(
            base + entries_bytes + init_st_scratch + 1_024,
            Some(Arc::new(MemSpillIo::new(16 << 20))),
        );
        let res = run_asof_collect(&lb, &schema, &rb, &schema, &spec, &tight_with_spill, 9);
        if can_spill_tier {
            let (out, spilled) = res.unwrap();
            assert!(spilled > 0);
            assert_eq!(total_rows(&out), m);
            drop(out);
        } else {
            assert!(matches!(res, Err(EngineError::OutOfMemory)));
        }
        assert_eq!(tight_with_spill.used(), 0);

        // Parallel (4 workers): skewed delta reservation + spill fallback + exact conservation.
        #[cfg(all(feature = "std", not(target_family = "wasm")))]
        {
            let workers = 4usize;
            let exec = crate::host::ThreadPoolExecutor::new(workers);
            let init_par_scratch = workers * m.div_ceil(num_parts) * entry_sz;
            assert!(init_par_scratch + 1_024 < full_skew_scratch);

            let pool_ok = BudgetPool::new(base + entries_bytes + full_skew_scratch + 1_024, None);
            let (out_ok, spilled_ok) = run_asof_with(
                &lb,
                &schema,
                &rb,
                &schema,
                &spec,
                &pool_ok,
                9,
                &exec,
                &NeverCancel,
            )
            .unwrap();
            assert_eq!(spilled_ok, 0);
            assert!(pool_ok.peak() >= base + entries_bytes + full_skew_scratch);
            assert_eq!(total_rows(&out_ok), m);
            drop(out_ok);
            assert_eq!(pool_ok.used(), 0);

            let tight_par_spill = BudgetPool::new(
                base + entries_bytes + init_par_scratch + 1_024,
                Some(Arc::new(MemSpillIo::new(16 << 20))),
            );
            let res_sp = run_asof_with(
                &lb,
                &schema,
                &rb,
                &schema,
                &spec,
                &tight_par_spill,
                9,
                &exec,
                &NeverCancel,
            );
            if can_spill_tier {
                let (out_sp, spilled) = res_sp.unwrap();
                assert!(spilled > 0);
                assert_eq!(total_rows(&out_sp), m);
                drop(out_sp);
            } else {
                assert!(matches!(res_sp, Err(EngineError::OutOfMemory)));
            }
            assert_eq!(tight_par_spill.used(), 0);
        }
    }
}
