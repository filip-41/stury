use super::super::budget::BudgetPool;
use super::super::pipeline::CollectBatchSink;
use super::merge::{kway_merge_spill_runs_into_sink, spill_batches_multiplexed};
use super::*;
use crate::engine::test_util::{CountingSpillIo, col_i64, i64_batch_seq};
use crate::engine::{BatchSliceSource, EngineConfig, PipelineGraph, Sink};
use crate::host::{InlineExecutor, MemSpillIo, NeverCancel, NoopClock, SpillIo};
use crate::model::columnar::{
    BufferBacking, BufferBackingList, OwnedBatch, StringView, TimeUnit, ValidityBitmap,
    VariantColumn, VariantMetadataBuilder, variant_enc,
};
use alloc::boxed::Box;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::Ordering as AtomicOrdering;

#[test]
fn bit_skipping_radix_sort_and_topk_nulls_and_ties() {
    let mut bm = ValidityBitmap::all_valid(200);
    let ks: Vec<i64> = (0..200i64)
        .map(|i| {
            if i % 25 == 0 {
                bm.set_null(i as usize);
                0
            } else {
                ((i * 37) % 19) - 9
            }
        })
        .collect();
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::with_validity(LogicalType::Int64, ColumnData::FlatI64(ks), Some(bm)),
            col_i64((0..200i64).collect()),
        ],
        200,
        0,
    );
    let keys = [
        SortKey {
            col: 0,
            descending: true,
            nulls_first: false,
        },
        SortKey::asc(1),
    ];
    let sorted = sort_batches(
        core::slice::from_ref(&batch),
        &keys,
        CmpMode::Sql3vl,
        None,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let top15 = topk_batches(&[batch], &keys, 15, CmpMode::Sql3vl).unwrap();
    let collect = |bs: &[OwnedBatch]| -> Vec<_> {
        bs.iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    (
                        b.columns[0].slice_row_scalar(r),
                        b.columns[1].slice_row_scalar(r),
                    )
                })
            })
            .collect()
    };
    let all_rows = collect(&sorted);
    assert_eq!(all_rows.len(), 200);
    assert!(all_rows[192..].iter().all(|r| r.0 == ScalarValue::Null));
    assert_eq!(collect(&top15), all_rows[..15]);
}

#[test]
fn cmp_scalars_cross_type_numerics_are_exact() {
    let (asc, f, i) = (SortKey::asc(0), ScalarValue::Float64, ScalarValue::Int64);
    for (a, b, mode, exp) in [
        (i(2), f(1.5), CmpMode::JqTotalOrder, Ordering::Greater),
        (i(1), f(1.5), CmpMode::JqTotalOrder, Ordering::Less),
        (i(-1), f(-1.5), CmpMode::JqTotalOrder, Ordering::Greater),
        (i(-2), f(-1.5), CmpMode::JqTotalOrder, Ordering::Less),
        (
            i((1i64 << 54) + 1),
            f((1i64 << 54) as f64),
            CmpMode::JqTotalOrder,
            Ordering::Greater,
        ),
        (
            ScalarValue::Int32(42),
            i(42),
            CmpMode::Sql3vl,
            Ordering::Equal,
        ),
        (
            ScalarValue::Int128(i128::MAX),
            f(170_141_183_460_469_231_731_687_303_715_884_105_728.0),
            CmpMode::Sql3vl,
            Ordering::Less,
        ),
        (i(0), f(f64::NAN), CmpMode::Sql3vl, Ordering::Less),
        (i(0), f(f64::NAN), CmpMode::JqTotalOrder, Ordering::Greater),
    ] {
        assert_eq!(cmp_scalars(&a, &b, &asc, mode), exp);
    }
}

#[test]
fn external_kway_sort_spill_with_variant_keys_matches_in_memory() {
    let (n_batches, per_batch) = if cfg!(miri) {
        (4usize, 32usize)
    } else {
        (10usize, 200usize)
    };
    let mut mb = VariantMetadataBuilder::with_seed(5);
    let k_n = mb.intern(b"n");
    let (meta, rm) = mb.finish();

    let mut batches = Vec::with_capacity(n_batches);
    for bi in 0..n_batches {
        let (mut arena, mut v_views, mut ids) = (
            Vec::new(),
            Vec::with_capacity(per_batch),
            Vec::with_capacity(per_batch),
        );
        let (mut bm, mut any_null) = (ValidityBitmap::all_valid(per_batch), false);
        for i in 0..per_batch {
            let g = (bi * per_batch + i) as i64;
            ids.push(g);
            if g % 19 == 0 {
                bm.set_null(i);
                any_null = true;
                v_views.push(VariantColumn::null_view());
            } else {
                let mut raw = Vec::new();
                match g % 4 {
                    0 => variant_enc::encode_i64(&mut raw, ((g * 37) % 101) - 50),
                    1 => variant_enc::encode_f64(&mut raw, (((g * 13) % 97) as f64) * 0.5),
                    2 => variant_enc::encode_str(
                        &mut raw,
                        alloc::format!("var_sort_str_{:04}", (g * 29) % 100).as_bytes(),
                    ),
                    _ => {
                        let mut inner = Vec::new();
                        variant_enc::encode_i64(&mut inner, (g * 7) % 41);
                        variant_enc::encode_object(&mut raw, &[(rm[k_n as usize], &inner)]);
                    }
                }
                if let Some(inl) = StringView::try_new_inline(&raw) {
                    v_views.push(inl);
                } else {
                    let off = arena.len() as u32;
                    arena.extend_from_slice(&raw);
                    v_views.push(StringView::new_outline(&raw, 0, off));
                }
            }
        }
        let var_bufs = if arena.is_empty() {
            BufferBackingList::Empty
        } else {
            BufferBackingList::One(BufferBacking::from_vec(arena, None).unwrap())
        };
        let mut var_col = ColumnVector::new(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(VariantColumn::from_parts(
                meta.clone(),
                v_views,
                var_bufs,
            ))),
        );
        var_col.set_arrow_validity(any_null.then_some(bm));
        batches.push(VectorBatch::dense(
            vec![var_col, col_i64(ids)],
            per_batch,
            bi as u64,
        ));
    }

    let keys = vec![
        SortKey {
            col: 0,
            descending: true,
            nulls_first: false,
        },
        SortKey::asc(1),
    ];
    let (ref_out, _) = PipelineGraph::new()
        .with_sink(Sink::Sort(keys.clone()))
        .execute(
            &BatchSliceSource::new(&batches, None),
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
        )
        .unwrap();

    let spill = Arc::new(MemSpillIo::new(32 << 20));
    let pool = Arc::new(BudgetPool::new(
        if cfg!(miri) { 2 * 1024 } else { 12 * 1024 },
        Some(Arc::clone(&spill) as _),
    ));
    let cfg = EngineConfig {
        budget_pool: Some(Arc::clone(&pool)),
        ..EngineConfig::default()
    };
    let (spill_out, prof) = PipelineGraph::with_config(cfg)
        .with_sink(Sink::Sort(keys))
        .execute(
            &BatchSliceSource::new(&batches, None),
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
        )
        .unwrap();
    assert!(prof.ops.last().unwrap().spilled_bytes > 0);
    assert_eq!((spill.spill_bytes(), pool.used()), (0, 0));

    let collect = |bs: &[OwnedBatch]| -> Vec<_> {
        bs.iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    (
                        b.columns[0].slice_row_typed_scalar(r),
                        b.columns[1].slice_row_scalar(r),
                    )
                })
            })
            .collect()
    };
    let (ref_rows, spill_rows) = (collect(&ref_out), collect(&spill_out));
    assert_eq!(
        (ref_rows.len(), &ref_rows),
        (n_batches * per_batch, &spill_rows)
    );
}

#[test]
fn decimal_date32_timestamp64_external_sort_and_topk_preserve_values_and_order() {
    let schema = [
        LogicalType::Decimal {
            precision: 9,
            scale: 2,
        },
        LogicalType::Decimal {
            precision: 18,
            scale: 4,
        },
        LogicalType::Date32,
        LogicalType::Timestamp64 {
            unit: TimeUnit::Microsecond,
            tz_id: 0,
        },
    ];
    let (n_batches, per_batch) = if cfg!(miri) {
        (3usize, 16usize)
    } else {
        (8usize, 128usize)
    };
    let batches: Vec<OwnedBatch> = (0..n_batches)
        .map(|bi| {
            let (mut d9, mut d18, mut dt, mut ts) = (
                Vec::with_capacity(per_batch),
                Vec::with_capacity(per_batch),
                Vec::with_capacity(per_batch),
                Vec::with_capacity(per_batch),
            );
            for i in 0..per_batch {
                let g = (bi * per_batch + i) as i64;
                let key = ((g * 73 + 17) % 1000) - 500;
                d9.push((key * 100) as i32);
                d18.push(key * 10_000 + g);
                dt.push(19_000 + (key as i32));
                ts.push(1_700_000_000_000_000i64 + key * 1_000 + g);
            }
            VectorBatch::dense(
                vec![
                    ColumnVector::new(schema[0].clone(), ColumnData::FlatI32(d9)),
                    ColumnVector::new(schema[1].clone(), ColumnData::FlatI64(d18)),
                    ColumnVector::new(schema[2].clone(), ColumnData::FlatI32(dt)),
                    ColumnVector::new(schema[3].clone(), ColumnData::FlatI64(ts)),
                ],
                per_batch,
                bi as u64,
            )
        })
        .collect();

    let keys = vec![SortKey::asc(0), SortKey::desc(1)];
    let spill = Arc::new(MemSpillIo::new(16 << 20));
    let tight = Arc::new(BudgetPool::new(
        if cfg!(miri) { 512 } else { 4 * 1024 },
        Some(Arc::clone(&spill) as _),
    ));
    let cfg = EngineConfig {
        budget_pool: Some(Arc::clone(&tight)),
        ..EngineConfig::default()
    };
    let (sorted_out, prof) = PipelineGraph::with_config(cfg)
        .with_sink(Sink::Sort(keys.clone()))
        .execute(
            &BatchSliceSource::new(&batches, None),
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
        )
        .unwrap();
    assert!(prof.ops.last().unwrap().spilled_bytes > 0);
    assert_eq!((spill.spill_bytes(), tight.used()), (0, 0));

    let k_limit = 15usize;
    let topk_out = topk_batches(&batches, &keys, k_limit, CmpMode::Sql3vl).unwrap();
    let extract = |bs: &[OwnedBatch]| -> Vec<(i128, i128, i32, i64)> {
        bs.iter()
            .flat_map(|b| {
                (0..b.len()).map(move |r| {
                    match (
                        b.columns[0].slice_row_typed_scalar(r),
                        b.columns[1].slice_row_typed_scalar(r),
                        b.columns[2].slice_row_typed_scalar(r),
                        b.columns[3].slice_row_typed_scalar(r),
                    ) {
                        (
                            ScalarValue::Decimal128 { value: v9, .. },
                            ScalarValue::Decimal128 { value: v18, .. },
                            ScalarValue::Date32(d),
                            ScalarValue::Timestamp64 { ticks, .. },
                        ) => (v9, v18, d, ticks),
                        other => panic!("unexpected row {other:?}"),
                    }
                })
            })
            .collect()
    };

    let (sorted_rows, topk_rows) = (extract(&sorted_out), extract(&topk_out));
    assert_eq!(
        (sorted_rows.len(), topk_rows.len()),
        (n_batches * per_batch, k_limit)
    );
    assert!(sorted_rows.iter().any(|r| r.0 != 0 && r.1 != 0));
    assert_eq!(&sorted_rows[..k_limit], &topk_rows[..]);
    for w in sorted_rows.windows(2) {
        assert!(w[0].0 < w[1].0 || (w[0].0 == w[1].0 && w[0].1 >= w[1].1));
    }

    let asc = SortKey::asc(0);
    let d9 = ScalarValue::Decimal128 {
        value: 150,
        precision: 9,
        scale: 2,
    };
    let d18 = ScalarValue::Decimal128 {
        value: 15_000,
        precision: 18,
        scale: 4,
    };
    assert_eq!(
        cmp_scalars(&d9, &d18, &asc, CmpMode::JqTotalOrder),
        Ordering::Equal
    );
    assert_eq!(
        cmp_scalars(&ScalarValue::Int64(2), &d9, &asc, CmpMode::JqTotalOrder),
        Ordering::Greater
    );
    assert_eq!(
        cmp_scalars(
            &ScalarValue::Date32(100),
            &ScalarValue::Timestamp64 {
                ticks: 0,
                tz_id: 0,
                unit: TimeUnit::Nanosecond
            },
            &asc,
            CmpMode::JqTotalOrder
        ),
        Ordering::Less
    );
}

#[test]
fn sort_fallback_multiplexes_runs_into_single_spill_file() {
    let spill = CountingSpillIo::new(32 << 20);
    let schema = vec![LogicalType::Int64];
    let batches: Vec<_> = (0..8u64)
        .map(|bi| {
            i64_batch_seq(
                (0..128i64)
                    .map(|i| 10_000 - (bi as i64 * 128 + i))
                    .collect(),
                bi,
            )
        })
        .collect();
    let runs = spill_batches_multiplexed(
        batches,
        &schema,
        &[SortKey::asc(0)],
        CmpMode::Sql3vl,
        2 * 1024,
        128,
        &(Arc::clone(&spill) as Arc<dyn SpillIo>),
        None,
        &NeverCancel,
    )
    .unwrap();
    assert!(runs.len() >= 2 && spill.created.load(AtomicOrdering::Relaxed) == 1);
    let pool = BudgetPool::new(64 * 1024, Some(Arc::clone(&spill) as _));
    let mut out_sink = CollectBatchSink::new();
    kway_merge_spill_runs_into_sink(
        runs,
        &schema,
        &Arc::from(vec![SortKey::asc(0)]),
        CmpMode::Sql3vl,
        &pool,
        None,
        &NeverCancel,
        &mut out_sink,
    )
    .unwrap();
    assert_eq!(
        (out_sink.rows(), spill.spill_bytes(), pool.used()),
        (8 * 128, 0, 0)
    );
}

#[test]
fn cmp_col_non_null_across_respects_logical_type_scale_and_unit() {
    use super::cmp_col_non_null_across;

    let dec_a = ColumnVector::new(
        LogicalType::Decimal {
            precision: 18,
            scale: 2,
        },
        ColumnData::FlatI64(vec![150]),
    );
    let dec_b = ColumnVector::new(
        LogicalType::Decimal {
            precision: 18,
            scale: 4,
        },
        ColumnData::FlatI64(vec![10_000]),
    );
    assert_eq!(
        cmp_col_non_null_across(&dec_a, 0, &dec_b, 0, CmpMode::Sql3vl),
        Ordering::Greater
    );

    let ts_a = ColumnVector::new(
        LogicalType::Timestamp64 {
            unit: TimeUnit::Second,
            tz_id: 0,
        },
        ColumnData::FlatI64(vec![2]),
    );
    let ts_b = ColumnVector::new(
        LogicalType::Timestamp64 {
            unit: TimeUnit::Millisecond,
            tz_id: 0,
        },
        ColumnData::FlatI64(vec![1_500]),
    );
    assert_eq!(
        cmp_col_non_null_across(&ts_a, 0, &ts_b, 0, CmpMode::Sql3vl),
        Ordering::Greater
    );

    let mk_sv = |ty, b| {
        ColumnVector::new(
            ty,
            ColumnData::StringView {
                views: vec![StringView::try_new_inline(b).unwrap()],
                buffers: BufferBackingList::Empty,
            },
        )
    };
    assert_eq!(
        cmp_col_non_null_across(
            &mk_sv(LogicalType::Utf8, b"z"),
            0,
            &mk_sv(LogicalType::Binary, b"a"),
            0,
            CmpMode::JqTotalOrder
        ),
        Ordering::Less
    );
}

#[cfg(feature = "std")]
#[test]
fn gather_sorted_into_sink_cancels_mid_wave() {
    use crate::engine::test_util::{CancelAfterN, i64_batch};

    if cfg!(miri) {
        return;
    }
    let n = 16_384 + 2_048;
    let batch = i64_batch((0..n).map(|i| ((i * 7_919 + 13) % n) as i64).collect());
    let exec = crate::host::ThreadPoolExecutor::new(4);
    let src = BatchSliceSource::new(core::slice::from_ref(&batch), None);
    let res = PipelineGraph::new()
        .with_sink(Sink::Sort(vec![SortKey::asc(0)]))
        .execute(&src, &exec, &CancelAfterN::new(8), &NoopClock);
    assert_eq!(res.unwrap_err(), EngineError::Cancelled);
}

#[cfg(feature = "std")]
#[test]
fn gather_sorted_into_sink_latches_one_shot_cancel_and_early_aborts_on_error() {
    use crate::engine::test_util::{FlagCancel, OneShotCancel, i64_batch};
    use crate::host::CancelToken;
    use core::sync::atomic::{AtomicBool, AtomicUsize};

    if cfg!(miri) {
        return;
    }
    let n = 16_384 + 2_048;
    let batch = i64_batch((0..n).map(|i| ((i * 7_919 + 13) % n) as i64).collect());
    let (schema, keys) = ([LogicalType::Int64], [SortKey::asc(0)]);
    let (codec, total) =
        super::radix::RowAddrCodec::try_for_batches(core::slice::from_ref(&batch)).expect("codec");
    let exec = crate::host::ThreadPoolExecutor::new(2);
    let sorted = super::radix::sort_batches_rows(
        core::slice::from_ref(&batch),
        codec,
        total,
        &keys,
        CmpMode::Sql3vl,
        None,
        &exec,
    )
    .expect("sort");

    let cancel = OneShotCancel::new(1);
    let mut sink = CollectBatchSink::new();
    let err = super::merge::gather_sorted_into_sink(
        core::slice::from_ref(&batch),
        codec,
        &sorted,
        &schema,
        &keys,
        None,
        &exec,
        &cancel,
        &mut sink,
    )
    .unwrap_err();
    assert_eq!(err, EngineError::Cancelled);
    assert!(!cancel.is_cancelled());

    let ran_inline = AtomicUsize::new(0);
    let err = super::merge::run_gather_wave(64, 1, &InlineExecutor, &NeverCancel, |i| {
        ran_inline.fetch_add(1, AtomicOrdering::Relaxed);
        if i == 2 {
            Err(EngineError::OutOfMemory)
        } else {
            Ok(i)
        }
    })
    .unwrap_err();
    assert_eq!(
        (err, ran_inline.load(AtomicOrdering::Relaxed)),
        (EngineError::OutOfMemory, 3)
    );

    let ran_par = AtomicUsize::new(0);
    let err = super::merge::run_gather_wave(64, 2, &exec, &NeverCancel, |_| {
        ran_par.fetch_add(1, AtomicOrdering::Relaxed);
        Err::<usize, _>(EngineError::OutOfMemory)
    })
    .unwrap_err();
    assert_eq!(err, EngineError::OutOfMemory);
    assert!(ran_par.load(AtomicOrdering::Relaxed) <= 2);

    let flag = Arc::new(AtomicBool::new(false));
    let cancel_after_err = FlagCancel(Arc::clone(&flag));
    let err = super::merge::run_gather_wave(64, 2, &exec, &cancel_after_err, |i| {
        if i == 0 {
            flag.store(true, AtomicOrdering::Release);
            Err(EngineError::OutOfMemory)
        } else {
            Ok(i)
        }
    })
    .unwrap_err();
    assert_eq!(err, EngineError::OutOfMemory);
}
