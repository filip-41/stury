use super::*;
use crate::engine::test_util::{
    CountingSpillIo, batch_of, col_f64, col_i64, col_u64, make_outline_utf8_col, total_rows,
    variant_col_from_scalars,
};
use crate::host::{InlineExecutor, MemSpillIo, NeverCancel, SpillIo};
use crate::model::columnar::{
    BufferBacking, BufferBackingList, ColumnVector, DictKeys, ScalarValue, StringView,
    ValidityBitmap, VariantColumn, VariantMetadataBuilder, VariantRef, decode_variant_framed,
    variant_enc,
};
use alloc::boxed::Box;
use alloc::string::String;
use alloc::sync::Arc;
use core::cmp::Ordering;
use core::sync::atomic::Ordering as AtomicOrdering;

fn agg_inline(
    batches: &[OwnedBatch],
    schema: &[LogicalType],
    spec: &AggregateSpec,
    budget: &BudgetPool,
    seed: u64,
) -> Result<(Vec<OwnedBatch>, u64), EngineError> {
    aggregate_batches(
        batches,
        schema,
        spec,
        budget,
        seed,
        &InlineExecutor,
        &NeverCancel,
    )
}

fn assert_spill_parity(
    batches: &[OwnedBatch],
    schema: &[LogicalType],
    spec: &AggregateSpec,
    tight_limit: usize,
    seed: u64,
) -> (Vec<OwnedBatch>, Vec<OwnedBatch>) {
    let (ref_out, ref_spilled) = agg_inline(
        batches,
        schema,
        spec,
        &BudgetPool::new(64 << 20, None),
        seed,
    )
    .unwrap();
    assert_eq!(ref_spilled, 0);
    let spill = Arc::new(MemSpillIo::new(32 << 20));
    let tight = BudgetPool::new(tight_limit, Some(Arc::clone(&spill) as _));
    let (spill_out, spilled) = agg_inline(batches, schema, spec, &tight, seed).unwrap();
    assert!(spilled > 0);
    assert_eq!((spill.spill_bytes(), tight.used()), (0, 0));
    (ref_out, spill_out)
}

fn collect_str_count_sum(out: &[OwnedBatch]) -> Vec<(String, i64, i128)> {
    let mut rows: Vec<_> = out
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(move |r| {
                match (
                    b.columns[0].slice_row_scalar(r),
                    b.columns[1].slice_row_scalar(r),
                    b.columns[2].slice_row_scalar(r),
                ) {
                    (ScalarValue::Utf8(k), ScalarValue::Int64(c), ScalarValue::Int128(s)) => {
                        (k, c, s)
                    }
                    other => panic!("unexpected {other:?}"),
                }
            })
        })
        .collect();
    rows.sort_by(|a, b| a.0.cmp(&b.0));
    rows
}

fn make_i64_f64_batch(keys: &[Option<i64>], vals: &[Option<f64>]) -> OwnedBatch {
    let n = keys.len();
    let (mut kbm, mut vbm) = (ValidityBitmap::all_valid(n), ValidityBitmap::all_valid(n));
    let (mut kn, mut vn) = (false, false);
    let kv: Vec<i64> = keys
        .iter()
        .enumerate()
        .map(|(i, k)| match k {
            Some(x) => *x,
            None => {
                kbm.set_null(i);
                kn = true;
                0
            }
        })
        .collect();
    let vv: Vec<f64> = vals
        .iter()
        .enumerate()
        .map(|(i, v)| match v {
            Some(x) => *x,
            None => {
                vbm.set_null(i);
                vn = true;
                0.0
            }
        })
        .collect();
    batch_of(
        vec![
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(kv),
                kn.then_some(kbm),
            ),
            ColumnVector::with_validity(
                LogicalType::Float64,
                ColumnData::FlatF64(vv),
                vn.then_some(vbm),
            ),
        ],
        n,
    )
}

#[test]
fn ungrouped_empty_and_4way_non_null() {
    let schema = [LogicalType::Int64, LogicalType::Float64];
    let spec = AggregateSpec::new(
        Vec::new(),
        vec![
            AggOp::CountStar,
            AggOp::Count(0),
            AggOp::Sum(0),
            AggOp::Avg(1),
            AggOp::Min(0),
            AggOp::Max(1),
        ],
    );
    let budget = BudgetPool::new(1 << 20, None);

    let (empty_out, _) = agg_inline(&[], &schema, &spec, &budget, 42).unwrap();
    assert_eq!((empty_out.len(), empty_out[0].len()), (1, 1));
    assert_eq!(
        (
            empty_out[0].columns[0].slice_row_scalar(0),
            empty_out[0].columns[2].slice_row_scalar(0)
        ),
        (ScalarValue::Int64(0), ScalarValue::Null)
    );

    let keys: Vec<Option<i64>> = (1..=100).map(Some).collect();
    let vals: Vec<Option<f64>> = (1..=100).map(|x| Some(x as f64 * 0.5)).collect();
    let (out, _) = agg_inline(
        &[make_i64_f64_batch(&keys, &vals)],
        &schema,
        &spec,
        &budget,
        42,
    )
    .unwrap();
    let row = |c: usize| out[0].columns[c].slice_row_scalar(0);
    assert_eq!(
        (row(0), row(2), row(3), row(4), row(5)),
        (
            ScalarValue::Int64(100),
            ScalarValue::Int128(5050),
            ScalarValue::Float64(25.25),
            ScalarValue::Int64(1),
            ScalarValue::Float64(50.0)
        )
    );
}

#[test]
fn grouped_null_nan_neg_zero_and_oom_without_spill() {
    let schema = [LogicalType::Float64, LogicalType::Int64];
    let mut bm = ValidityBitmap::all_valid(6);
    bm.set_null(4);
    bm.set_null(5);
    let b = batch_of(
        vec![
            ColumnVector::with_validity(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![
                    -0.0,
                    0.0,
                    f64::NAN,
                    f64::from_bits(0xffff_ffff_ffff_ffff),
                    0.0,
                    0.0,
                ]),
                Some(bm),
            ),
            col_i64(vec![1, 2, 10, 20, 100, 200]),
        ],
        6,
    );
    let spec = AggregateSpec::new(vec![0], vec![AggOp::CountStar, AggOp::Sum(1)]);
    let (out, _) = agg_inline(
        core::slice::from_ref(&b),
        &schema,
        &spec,
        &BudgetPool::new(1 << 20, None),
        7,
    )
    .unwrap();
    assert_eq!(total_rows(&out), 3);
    assert_eq!(
        agg_inline(&[b], &schema, &spec, &BudgetPool::new(128, None), 7).unwrap_err(),
        EngineError::OutOfMemory
    );
}

#[test]
fn grouped_spill_and_identical_key_skew_fallback_parity() {
    let (num_chunks, per_chunk, tight_limit) = if cfg!(miri) {
        (4usize, 100usize, 4 * 1024)
    } else {
        (8usize, 500usize, 24 * 1024)
    };
    let expected_groups = 1 + (num_chunks * per_chunk) / 2;
    let schema = [LogicalType::Int64, LogicalType::Float64];
    let batches: Vec<_> = (0..num_chunks)
        .map(|chunk| {
            let ks: Vec<_> = (0..per_chunk)
                .map(|i| {
                    let idx = chunk * per_chunk + i;
                    Some(if idx % 2 == 0 {
                        42
                    } else {
                        1000 + (idx as i64 / 2)
                    })
                })
                .collect();
            let vs: Vec<_> = (0..per_chunk)
                .map(|i| Some(((chunk * per_chunk + i) % 100) as f64))
                .collect();
            make_i64_f64_batch(&ks, &vs)
        })
        .collect();
    let spec = AggregateSpec::new(
        vec![0],
        vec![
            AggOp::CountStar,
            AggOp::Sum(1),
            AggOp::Min(1),
            AggOp::Max(1),
        ],
    );
    let (ref_batches, spill_batches) =
        assert_spill_parity(&batches, &schema, &spec, tight_limit, 99);

    let collect = |bs: &[OwnedBatch]| -> Vec<(i64, i64, f64, f64, f64)> {
        let mut rows: Vec<_> = bs
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    match (
                        b.columns[0].slice_row_scalar(r),
                        b.columns[1].slice_row_scalar(r),
                        b.columns[2].slice_row_scalar(r),
                        b.columns[3].slice_row_scalar(r),
                        b.columns[4].slice_row_scalar(r),
                    ) {
                        (
                            ScalarValue::Int64(k),
                            ScalarValue::Int64(c),
                            ScalarValue::Float64(s),
                            ScalarValue::Float64(mn),
                            ScalarValue::Float64(mx),
                        ) => (k, c, s, mn, mx),
                        other => panic!("unexpected {other:?}"),
                    }
                })
            })
            .collect();
        rows.sort_by_key(|r| r.0);
        rows
    };
    let (ref_rows, spill_rows) = (collect(&ref_batches), collect(&spill_batches));
    assert_eq!((ref_rows.len(), &ref_rows), (expected_groups, &spill_rows));
}

#[test]
fn grouped_string_view_multi_key_and_dictionary_fast_path() {
    let dict_ty = LogicalType::Dict {
        key_bits: 32,
        value_type: Box::new(LogicalType::Utf8),
    };
    let schema = [dict_ty.clone(), LogicalType::Int64];
    let dict_vals = make_outline_utf8_col([
        "short",
        "long_dictionary_category_alpha_01",
        "long_dictionary_category_beta__02",
    ]);
    let batch = batch_of(
        vec![
            ColumnVector::new(
                dict_ty,
                ColumnData::Dictionary {
                    keys: DictKeys::U32(vec![0, 1, 2, 0, 1, 2, 1]),
                    values: Arc::new(dict_vals),
                },
            ),
            col_i64(vec![10, 20, 30, 40, 50, 60, 70]),
        ],
        7,
    );
    let spec = AggregateSpec::new(vec![0], vec![AggOp::CountStar, AggOp::Sum(1)]);
    let (out, _) = agg_inline(
        &[batch],
        &schema,
        &spec,
        &BudgetPool::new(1 << 20, None),
        13,
    )
    .unwrap();
    assert_eq!(
        collect_str_count_sum(&out),
        vec![
            ("long_dictionary_category_alpha_01".into(), 3, 140),
            ("long_dictionary_category_beta__02".into(), 2, 90),
            ("short".into(), 2, 50),
        ]
    );
}

#[test]
fn dictionary_fast_path_skips_unreferenced_entries_no_phantom_groups() {
    let dict_ty = LogicalType::Dict {
        key_bits: 32,
        value_type: Box::new(LogicalType::Utf8),
    };
    let schema = [dict_ty.clone(), LogicalType::Int64];
    let dict_vals = make_outline_utf8_col(["unused_0", "used_1", "unused_2", "used_3"]);
    let batch = batch_of(
        vec![
            ColumnVector::new(
                dict_ty,
                ColumnData::Dictionary {
                    keys: DictKeys::U32(vec![1, 3, 1]),
                    values: Arc::new(dict_vals),
                },
            ),
            col_i64(vec![10, 20, 30]),
        ],
        3,
    );
    let spec = AggregateSpec::new(vec![0], vec![AggOp::CountStar, AggOp::Sum(1)]);
    let (out, _) =
        agg_inline(&[batch], &schema, &spec, &BudgetPool::new(1 << 20, None), 7).unwrap();
    assert_eq!(
        collect_str_count_sum(&out),
        vec![("used_1".into(), 2, 40), ("used_3".into(), 1, 20)]
    );
}

#[test]
fn sum_date32_rejected_by_schema_validation() {
    assert!(matches!(
        aggregate_output_schema(
            &[LogicalType::Date32],
            &AggregateSpec::new(Vec::new(), vec![AggOp::Sum(0)])
        ),
        Err(EngineError::TypeMismatch(_))
    ));
}

#[test]
fn grouped_variant_keys_and_variant_aggregates_with_spill_parity() {
    let mut mb1 = VariantMetadataBuilder::with_seed(1);
    let k1 = mb1.intern(b"k");
    let (meta1, rm1) = mb1.finish();

    let mut mb2 = VariantMetadataBuilder::with_seed(2);
    let _a2 = mb2.intern(b"a");
    let k2 = mb2.intern(b"k");
    let (meta2, rm2) = mb2.finish();

    let make_batch = |meta: Vec<u8>, k_id: u32, use_float_one: bool| -> OwnedBatch {
        let mut arena = Vec::new();
        let mut push_v = |raw: &[u8]| {
            StringView::try_new_inline(raw).unwrap_or_else(|| {
                let off = arena.len() as u32;
                arena.extend_from_slice(raw);
                StringView::new_outline(raw, 0, off)
            })
        };
        let (mut v_one, mut v_two, mut v_str, mut v_obj, mut v_ten, mut v_twenty) = (
            Vec::new(),
            Vec::new(),
            Vec::new(),
            Vec::new(),
            Vec::new(),
            Vec::new(),
        );
        if use_float_one {
            variant_enc::encode_f64(&mut v_one, 1.0);
        } else {
            variant_enc::encode_i64(&mut v_one, 1);
        }
        variant_enc::encode_i64(&mut v_two, 2);
        variant_enc::encode_str(&mut v_str, b"long_variant_string_group_key_value");
        variant_enc::encode_object(&mut v_obj, &[(k_id, &v_two)]);
        variant_enc::encode_i64(&mut v_ten, 10);
        variant_enc::encode_f64(&mut v_twenty, 20.5);

        let key_views = vec![
            push_v(&v_one),
            push_v(&v_str),
            push_v(&v_obj),
            VariantColumn::null_view(),
        ];
        let val_views = vec![
            push_v(&v_ten),
            push_v(&v_twenty),
            push_v(&v_one),
            VariantColumn::null_view(),
        ];
        let bufs = if arena.is_empty() {
            BufferBackingList::Empty
        } else {
            BufferBackingList::One(BufferBacking::from_vec(arena, None).unwrap())
        };
        batch_of(
            vec![
                ColumnVector::new(
                    LogicalType::Variant,
                    ColumnData::Variant(Box::new(VariantColumn::from_parts(
                        meta.clone(),
                        key_views,
                        bufs.clone(),
                    ))),
                ),
                ColumnVector::new(
                    LogicalType::Variant,
                    ColumnData::Variant(Box::new(VariantColumn::from_parts(meta, val_views, bufs))),
                ),
            ],
            4,
        )
    };

    let batches = [
        make_batch(meta1, rm1[k1 as usize], false),
        make_batch(meta2, rm2[k2 as usize], true),
    ];
    let schema = [LogicalType::Variant, LogicalType::Variant];
    let spec = AggregateSpec::new(
        vec![0],
        vec![
            AggOp::CountStar,
            AggOp::Count(1),
            AggOp::Sum(1),
            AggOp::Avg(1),
            AggOp::Min(1),
            AggOp::Max(1),
        ],
    );
    let (ref_out, spill_out) = assert_spill_parity(&batches, &schema, &spec, 512, 77);

    let extract_groups = |bs: &[OwnedBatch]| -> Vec<(i64, i64, Option<f64>, Option<f64>)> {
        let mut rows = Vec::new();
        for b in bs {
            for r in 0..b.len() {
                let ScalarValue::Int64(cs) = b.columns[1].slice_row_scalar(r) else {
                    panic!("count*")
                };
                let ScalarValue::Int64(cn) = b.columns[2].slice_row_scalar(r) else {
                    panic!("count(col)")
                };
                let opt_f = |c: usize| match b.columns[c].slice_row_scalar(r) {
                    ScalarValue::Float64(v) => Some(v),
                    ScalarValue::Null => None,
                    other => panic!("unexpected {other:?}"),
                };
                if let ScalarValue::Variant(ref f) = b.columns[0].slice_row_typed_scalar(r) {
                    let (m, v) = decode_variant_framed(f).expect("valid framed variant");
                    assert!(VariantRef::decode(m, v).is_some());
                }
                rows.push((cs, cn, opt_f(3), opt_f(4)));
            }
        }
        rows.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then(a.1.cmp(&b.1))
                .then_with(|| match (a.2, b.2) {
                    (None, None) => Ordering::Equal,
                    (None, Some(_)) => Ordering::Less,
                    (Some(_), None) => Ordering::Greater,
                    (Some(x), Some(y)) => x.total_cmp(&y),
                })
        });
        rows
    };

    let (ref_rows, spill_rows) = (extract_groups(&ref_out), extract_groups(&spill_out));
    assert_eq!(
        ref_rows,
        vec![
            (2, 0, None, None),
            (2, 2, Some(2.0), Some(1.0)),
            (2, 2, Some(20.0), Some(10.0)),
            (2, 2, Some(41.0), Some(20.5)),
        ]
    );
    assert_eq!(ref_rows, spill_rows);
}

#[test]
fn variant_sum_avg_preserves_i64_precision_minmax_nan_aligns_and_spill_uses_1fd_per_flush() {
    let big = 1i64 << 55;
    let batch = batch_of(
        vec![
            col_i64(vec![1, 1, 2, 2]),
            variant_col_from_scalars(&[
                ScalarValue::Int64(big + 1),
                ScalarValue::Int64(-big),
                ScalarValue::Int64(10),
                ScalarValue::Float64(f64::NAN),
            ]),
        ],
        4,
    );
    let schema = [LogicalType::Int64, LogicalType::Variant];
    let spec = AggregateSpec::new(
        vec![0],
        vec![AggOp::Sum(1), AggOp::Avg(1), AggOp::Min(1), AggOp::Max(1)],
    );
    let (out, _) = agg_inline(
        &[batch],
        &schema,
        &spec,
        &BudgetPool::new(usize::MAX, None),
        19,
    )
    .unwrap();
    let ob = &out[0];
    for r in 0..ob.len() {
        let ScalarValue::Int64(k) = ob.columns[0].slice_row_scalar(r) else {
            panic!("expected i64 key")
        };
        if k == 1 {
            assert_eq!(
                (
                    ob.columns[1].slice_row_scalar(r),
                    ob.columns[2].slice_row_scalar(r)
                ),
                (ScalarValue::Float64(1.0), ScalarValue::Float64(0.5))
            );
        } else if k == 2 {
            let ColumnData::Variant(min_vc) = &ob.columns[3].data else {
                panic!("variant min")
            };
            assert!(matches!(min_vc.value_ref(r), Some(VariantRef::Int64(10))));
            let ColumnData::Variant(max_vc) = &ob.columns[4].data else {
                panic!("variant max")
            };
            assert!(matches!(max_vc.value_ref(r), Some(VariantRef::Float64(v)) if v.is_nan()));
        }
    }

    assert_eq!(
        (
            state::decimal_to_f64_wide(0, 400),
            state::decimal_to_f64_wide(0, -400)
        ),
        (0.0, 0.0)
    );
    let tiny = state::decimal_to_f64_wide(1_000_000_000_000_000_000_000_000_000_000i128, 320);
    assert!(tiny > 0.0 && tiny.is_finite());

    let c_spill = CountingSpillIo::new(32 << 20);
    let tight = BudgetPool::new(
        if cfg!(miri) { 2 * 1024 } else { 8 * 1024 },
        Some(Arc::clone(&c_spill) as _),
    );
    let p_schema = [LogicalType::Int64, LogicalType::Int64];
    let p_spec = AggregateSpec::new(vec![0], vec![AggOp::Sum(1)]);
    let n_rows = if cfg!(miri) { 128i64 } else { 512i64 };
    let big_batch = batch_of(
        vec![
            col_i64((0..n_rows).collect()),
            col_i64(vec![1; n_rows as usize]),
        ],
        n_rows as usize,
    );
    let mut w = WorkerGroupedState::new(
        &p_spec,
        &p_schema,
        55,
        16,
        tight.register_default_reservation(),
    )
    .unwrap();
    let spilled_bytes = AtomicU64::new(0);
    w.consume_batch(&big_batch, &p_spec, 55, &spilled_bytes)
        .unwrap();
    assert_eq!(c_spill.created.load(AtomicOrdering::Relaxed), 1);
    let out_schema = aggregate_output_schema(&p_schema, &p_spec).unwrap();
    let mut sink = CollectBatchSink::new();
    merge_grouped_workers_into_sink(
        vec![w],
        &p_spec,
        &p_schema,
        &out_schema,
        55,
        &tight,
        &spilled_bytes,
        &InlineExecutor,
        &NeverCancel,
        &mut sink,
    )
    .unwrap();
    assert_eq!(
        (sink.rows() as i64, c_spill.spill_bytes(), tight.used()),
        (n_rows, 0, 0)
    );
}

#[test]
fn hash_agg_multipass_bounded_merge_fanin_parity() {
    use crate::model::columnar::hash::hash_i64;

    let spill = Arc::new(MemSpillIo::new(32 << 20));
    let budget = BudgetPool::new(4 * 1024 * 1024, Some(Arc::clone(&spill) as _));
    let spilled = AtomicU64::new(0);
    let n_runs = if cfg!(miri) { 34usize } else { 40usize };
    let mut runs = Vec::with_capacity(n_runs);
    let spill_io: Arc<dyn SpillIo> = Arc::clone(&spill) as _;
    let mut appender = MultiplexedSpillAppender::new();
    let dec38 = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    for r in 0..n_runs {
        let pb = batch_of(
            vec![
                col_u64(vec![hash_i64(1, 7), hash_i64(2, 7)]),
                col_i64(vec![1, 2]),
                ColumnVector::new(
                    dec38.clone(),
                    ColumnData::FlatI128(vec![(r as i128) + 1, 10]),
                ),
                col_u64(vec![1, 1]),
            ],
            2,
        );
        if let Some(seg) =
            write_sorted_partial_run(pb, 1, BATCH_SIZE, &mut appender, &spill_io, &spilled).unwrap()
        {
            runs.push(seg);
        }
    }
    drop(appender);
    let out_schema = [LogicalType::Int64, dec38];
    let mut sink = CollectBatchSink::new();
    let mut seq = 0u64;
    external_sort_merge_runs_into_sink(
        runs,
        &[LogicalType::Int64],
        &[AggOp::Sum(1)],
        &[AggStateKind::SumAvgI128(false, 0)],
        &out_schema,
        &budget,
        &spilled,
        &NeverCancel,
        &mut seq,
        &mut sink,
    )
    .unwrap();
    let mut got: Vec<_> = sink
        .batches()
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(move |i| {
                (
                    b.columns[0].slice_row_scalar(i),
                    b.columns[1].slice_row_scalar(i),
                )
            })
        })
        .collect();
    got.sort_by_key(|(k, _)| match k {
        ScalarValue::Int64(x) => *x,
        _ => 0,
    });
    assert_eq!(
        got,
        vec![
            (
                ScalarValue::Int64(1),
                ScalarValue::Int128(((n_runs * (n_runs + 1)) / 2) as i128)
            ),
            (
                ScalarValue::Int64(2),
                ScalarValue::Int128(10 * n_runs as i128)
            ),
        ]
    );
    assert_eq!((budget.used(), spill.spill_bytes()), (0, 0));
}

#[test]
fn scaled_decimal_avg_timestamp64_parallel_hash_and_nested_group_keys() {
    let d18 = LogicalType::Decimal {
        precision: 18,
        scale: 2,
    };
    let d38 = LogicalType::Decimal {
        precision: 38,
        scale: 2,
    };
    let b_dec = batch_of(
        vec![
            col_i64(vec![1, 1, 2, 2]),
            ColumnVector::new(d18.clone(), ColumnData::FlatI128(vec![150, 250, 300, 500])),
            ColumnVector::new(d38.clone(), ColumnData::FlatI128(vec![150, 250, 300, 500])),
        ],
        4,
    );
    let dec_schema = [LogicalType::Int64, d18, d38];
    let pool = BudgetPool::new(1 << 20, None);
    let mut ug = UngroupedState::new(
        &[AggOp::Avg(1), AggOp::Avg(2)],
        &dec_schema,
        pool.register_reservation(0),
    )
    .unwrap();
    ug.consume_batch(&b_dec).unwrap();
    let ug_out = ug
        .finish(&[LogicalType::Float64, LogicalType::Float64])
        .unwrap();
    assert_eq!(
        (
            ug_out.columns[0].slice_row_scalar(0),
            ug_out.columns[1].slice_row_scalar(0)
        ),
        (ScalarValue::Float64(3.0), ScalarValue::Float64(3.0))
    );

    let g_spec = AggregateSpec::new(
        vec![0],
        vec![AggOp::Avg(1), AggOp::Avg(2), AggOp::Min(1), AggOp::Max(1)],
    );
    let (g_out, _) = agg_inline(&[b_dec], &dec_schema, &g_spec, &pool, 0).unwrap();
    let mut rows: Vec<_> = g_out
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(|r| {
                (0..5)
                    .map(|c| b.columns[c].slice_row_scalar(r))
                    .collect::<Vec<_>>()
            })
        })
        .collect();
    rows.sort_by_key(|r| match r[0] {
        ScalarValue::Int64(x) => x,
        _ => 0,
    });
    assert_eq!(
        rows,
        vec![
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Float64(2.0),
                ScalarValue::Float64(2.0),
                ScalarValue::Int64(150),
                ScalarValue::Int64(250)
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Float64(4.0),
                ScalarValue::Float64(4.0),
                ScalarValue::Int64(300),
                ScalarValue::Int64(500)
            ],
        ]
    );

    #[cfg(feature = "std")]
    {
        use crate::model::columnar::TimeUnit;
        let ts_ty = LogicalType::Timestamp64 {
            unit: TimeUnit::Millisecond,
            tz_id: 0,
        };
        let ts_batches: Vec<_> = (0..4)
            .map(|_| {
                batch_of(
                    vec![
                        ColumnVector::new(
                            ts_ty.clone(),
                            ColumnData::FlatI64(vec![1000, 2000, 1000]),
                        ),
                        col_i64(vec![1, 1, 1]),
                    ],
                    3,
                )
            })
            .collect();
        let exec = crate::host::ThreadPoolExecutor::new(4);
        let ts_src = crate::engine::BatchSliceSource::new(&ts_batches, None);
        let (ts_out, _) = crate::engine::PipelineGraph::new()
            .with_sink(crate::engine::Sink::HashAggregate(AggregateSpec::new(
                vec![0],
                vec![AggOp::Sum(1)],
            )))
            .execute(&ts_src, &exec, &NeverCancel, &crate::host::NoopClock)
            .unwrap();
        assert_eq!(total_rows(&ts_out), 2);
    }

    let st_ty = LogicalType::Struct(Arc::from(
        vec![(Box::from("k"), LogicalType::Int64)].into_boxed_slice(),
    ));
    let ls_ty = LogicalType::List(Box::new(LogicalType::Int64));
    let nested_schema = [st_ty.clone(), ls_ty.clone(), LogicalType::Int64];
    let b_nested = batch_of(
        vec![
            ColumnVector::new(
                st_ty,
                ColumnData::Struct {
                    fields: vec![(Box::from("k"), col_i64(vec![1, 2, 1]))],
                    len: 3,
                },
            ),
            ColumnVector::new(
                ls_ty,
                ColumnData::List {
                    offsets: vec![0, 1, 2, 3],
                    values: Box::new(col_i64(vec![10, 20, 10])),
                },
            ),
            col_i64(vec![5, 7, 3]),
        ],
        3,
    );
    let (n_out, _) = agg_inline(
        &[b_nested],
        &nested_schema,
        &AggregateSpec::new(vec![0, 1], vec![AggOp::Sum(2)]),
        &pool,
        0,
    )
    .unwrap();
    assert_eq!(total_rows(&n_out), 2);
    let sums: Vec<i128> = n_out
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(|r| match b.columns[2].slice_row_scalar(r) {
                ScalarValue::Int128(v) => v,
                _ => panic!("i128"),
            })
        })
        .collect();
    assert!(sums.contains(&8) && sums.contains(&7));
}

#[test]
fn order_sensitive_aggs_disable_raw_partitions_and_preserve_sub_seq_ties() {
    let schema = [LogicalType::Int64, LogicalType::Utf8, LogicalType::Utf8];
    let spec = AggregateSpec::new(
        vec![0],
        vec![
            AggOp::StringAgg { col: 1, sep: 2 },
            AggOp::ArrayAgg {
                col: 1,
                filter_col: None,
            },
            AggOp::ArgMin {
                val: 1,
                ord: 0,
                filter_col: None,
            },
            AggOp::ArgMax {
                val: 1,
                ord: 0,
                filter_col: None,
            },
        ],
    );
    let _out_schema = aggregate_output_schema(&schema, &spec).unwrap();
    let n = 128usize;
    let batch = batch_of(
        vec![
            col_i64((0..n as i64).collect()),
            make_outline_utf8_col(core::iter::repeat_n("v", n)),
            make_outline_utf8_col(core::iter::repeat_n(",", n)),
        ],
        n,
    );
    let budget = BudgetPool::new(64 << 20, None);
    let spilled = AtomicU64::new(0);
    let mut w =
        WorkerGroupedState::new(&spec, &schema, 7, 32, budget.register_default_reservation())
            .unwrap();
    w.consume_batch(&batch, &spec, 7, &spilled).unwrap();
    assert!(w.partitioned && w.raw_partitions.is_none() && w.local.is_some());
    drop(w);

    let make_tie = |sub: u32, label: &str| {
        let mut b = batch_of(
            vec![
                col_i64(vec![1]),
                make_outline_utf8_col([label]),
                make_outline_utf8_col([","]),
            ],
            1,
        );
        b.batch_sub_seq = sub;
        b
    };
    let (res, _) = agg_inline(
        &[make_tie(1, "second"), make_tie(0, "first")],
        &schema,
        &spec,
        &budget,
        7,
    )
    .unwrap();
    assert_eq!(
        res[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Utf8("first,second".into())
    );
    assert_eq!(
        res[0].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Utf8("first".into())
    );
    assert_eq!(
        res[0].columns[4].slice_row_typed_scalar(0),
        ScalarValue::Utf8("first".into())
    );
    assert_eq!(budget.used(), 0);
}

#[test]
fn nan_ordering_quantiles_and_invalid_q_rejected() {
    let schema = [LogicalType::Float64];
    let nan_batch = batch_of(
        vec![col_f64(vec![10.0, f64::NEG_INFINITY, f64::NAN, 20.0])],
        4,
    );
    let spec_q0 = AggregateSpec::new(
        Vec::new(),
        vec![
            AggOp::QuantileDisc { col: 0, q: 0.0 },
            AggOp::QuantileCont { col: 0, q: 0.0 },
            AggOp::QuantileDisc { col: 0, q: 1.0 },
            AggOp::QuantileCont { col: 0, q: 1.0 },
        ],
    );
    let (out, _) = agg_inline(
        &[nan_batch],
        &schema,
        &spec_q0,
        &BudgetPool::new(8 << 20, None),
        0,
    )
    .unwrap();
    assert!(
        matches!(out[0].columns[0].slice_row_typed_scalar(0), ScalarValue::Float64(v) if v.is_nan())
    );
    assert!(
        matches!(out[0].columns[1].slice_row_typed_scalar(0), ScalarValue::Float64(v) if v.is_nan())
    );
    assert_eq!(
        out[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Float64(20.0)
    );
    assert_eq!(
        out[0].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Float64(20.0)
    );

    for bad_q in [-0.01, 1.01, f64::NAN, f64::INFINITY] {
        assert!(
            aggregate_output_schema(
                &schema,
                &AggregateSpec::new(Vec::new(), vec![AggOp::QuantileCont { col: 0, q: bad_q }])
            )
            .is_err()
        );
        assert!(
            aggregate_output_schema(
                &schema,
                &AggregateSpec::new(Vec::new(), vec![AggOp::QuantileDisc { col: 0, q: bad_q }])
            )
            .is_err()
        );
    }
}

#[cfg(feature = "std")]
#[test]
fn extended_aggs_spill_under_tight_budget_and_parallel_parity() {
    use crate::host::ThreadPoolExecutor;

    let schema = [LogicalType::Int64, LogicalType::Float64, LogicalType::Utf8];
    let spec = AggregateSpec::new(
        vec![0],
        vec![
            AggOp::StddevSamp(1),
            AggOp::StddevPop(1),
            AggOp::VarSamp(1),
            AggOp::VarPop(1),
            AggOp::QuantileCont { col: 1, q: 0.5 },
            AggOp::QuantileCont { col: 1, q: 0.75 },
            AggOp::QuantileDisc { col: 2, q: 0.5 },
            AggOp::AnyValue(2),
        ],
    );
    let out_schema = aggregate_output_schema(&schema, &spec).unwrap();
    let n = 600usize;
    let batch = batch_of(
        vec![
            col_i64((0..n as i64).map(|i| i % 30).collect()),
            col_f64((0..n).map(|i| (i * 7 % 97) as f64 + 0.5).collect()),
            make_outline_utf8_col(
                (0..n).map(|i| alloc::format!("long_value_payload_{:03}", i % 19)),
            ),
        ],
        n,
    );
    let (ref_out, _) = agg_inline(
        core::slice::from_ref(&batch),
        &schema,
        &spec,
        &BudgetPool::new(64 << 20, None),
        9,
    )
    .unwrap();

    let spill = Arc::new(MemSpillIo::new(32 << 20));
    let tight = BudgetPool::new(256 * 1024, Some(Arc::clone(&spill) as _));
    let spilled = AtomicU64::new(0);
    let mut w =
        WorkerGroupedState::new(&spec, &schema, 9, 16, tight.register_default_reservation())
            .unwrap();
    w.consume_batch(&batch, &spec, 9, &spilled).unwrap();
    let mut sink = CollectBatchSink::new();
    merge_grouped_workers_into_sink(
        vec![w],
        &spec,
        &schema,
        &out_schema,
        9,
        &tight,
        &spilled,
        &ThreadPoolExecutor::new(4),
        &NeverCancel,
        &mut sink,
    )
    .unwrap();

    let collect = |bs: &[OwnedBatch]| -> Vec<(i64, Vec<String>)> {
        let mut r: Vec<_> = bs
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(move |i| {
                    let ScalarValue::Int64(k) = b.columns[0].slice_row_typed_scalar(i) else {
                        panic!()
                    };
                    let rest = (1..b.columns.len())
                        .map(|c| match b.columns[c].slice_row_typed_scalar(i) {
                            ScalarValue::Float64(f) => alloc::format!("{f:.9}"),
                            other => alloc::format!("{other:?}"),
                        })
                        .collect();
                    (k, rest)
                })
            })
            .collect();
        r.sort_by_key(|x| x.0);
        r
    };
    assert_eq!(collect(sink.batches()), collect(&ref_out));
    assert_eq!((spill.spill_bytes(), tight.used()), (0, 0));
}

#[test]
fn bit_aggs_uint64_bit63_and_string_agg_binary() {
    let hi = 1u64 << 63;
    let schema = [LogicalType::Int64, LogicalType::UInt64];
    let batch = batch_of(vec![col_i64(vec![1, 1]), col_u64(vec![u64::MAX, hi])], 2);
    let budget = BudgetPool::new(4 << 20, None);
    for gb in [Vec::new(), vec![0]] {
        let spec = AggregateSpec::new(
            gb.clone(),
            vec![AggOp::BitAnd(1), AggOp::BitOr(1), AggOp::BitXor(1)],
        );
        let (out, _) =
            agg_inline(core::slice::from_ref(&batch), &schema, &spec, &budget, 0).unwrap();
        let off = gb.len();
        assert_eq!(
            out[0].columns[off].slice_row_typed_scalar(0),
            ScalarValue::UInt64(hi)
        );
        assert_eq!(
            out[0].columns[off + 1].slice_row_typed_scalar(0),
            ScalarValue::UInt64(u64::MAX)
        );
        assert_eq!(
            out[0].columns[off + 2].slice_row_typed_scalar(0),
            ScalarValue::UInt64(u64::MAX ^ hi)
        );
    }

    let bin_col = ColumnVector::try_from_scalars(
        LogicalType::Binary,
        &[
            ScalarValue::Binary(vec![0xFF, 0xFE]),
            ScalarValue::Binary(vec![0x00, 0xAB]),
        ],
    )
    .unwrap();
    let sep_col = ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::Constant {
            value: ScalarValue::Utf8(",".into()),
            len: 2,
        },
    );
    let (bout, _) = agg_inline(
        &[batch_of(vec![bin_col, sep_col], 2)],
        &[LogicalType::Binary, LogicalType::Utf8],
        &AggregateSpec::new(Vec::new(), vec![AggOp::StringAgg { col: 0, sep: 1 }]),
        &budget,
        0,
    )
    .unwrap();
    assert_eq!(
        bout[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Utf8("fffe,00ab".into())
    );
}

#[test]
fn exact_quantile_cont_infinities_overflow_and_welford_clamp() {
    assert_eq!(
        state::exact_quantile_cont(&mut [f64::INFINITY, f64::INFINITY], 0.5),
        Some(f64::INFINITY)
    );
    assert_eq!(
        state::exact_quantile_cont(&mut [f64::NEG_INFINITY, f64::NEG_INFINITY], 0.5),
        Some(f64::NEG_INFINITY)
    );
    assert_eq!(
        state::exact_quantile_cont(&mut [-1e308, 1e308], 0.5),
        Some(0.0)
    );
    assert!(
        state::exact_quantile_cont(&mut [f64::NEG_INFINITY, f64::INFINITY], 0.5)
            .is_some_and(f64::is_nan)
    );
    for kind in [
        state::WelfordKind::VarPop,
        state::WelfordKind::VarSamp,
        state::WelfordKind::StddevPop,
    ] {
        assert_eq!(state::finalize_welford(2, -1e-18, kind), Some(0.0));
    }
    assert!(
        state::finalize_welford(2, f64::NAN, state::WelfordKind::VarPop).is_some_and(f64::is_nan)
    );
}

#[test]
fn ungrouped_budget_enforced_for_array_agg_and_median() {
    let batch = batch_of(vec![col_f64((0..2048).map(|i| i as f64).collect())], 2048);
    for op in [
        AggOp::ArrayAgg {
            col: 0,
            filter_col: None,
        },
        AggOp::QuantileCont { col: 0, q: 0.5 },
    ] {
        let tight = BudgetPool::new(4096, None);
        assert!(matches!(
            agg_inline(
                core::slice::from_ref(&batch),
                &[LogicalType::Float64],
                &AggregateSpec::new(Vec::new(), vec![op]),
                &tight,
                0
            ),
            Err(EngineError::OutOfMemory)
        ));
        assert_eq!(tight.used(), 0);
    }
}
