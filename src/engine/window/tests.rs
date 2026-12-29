use super::*;
use crate::host::{InlineExecutor, NeverCancel};
use crate::ir::{FrameBound, WindowFrame};
use crate::model::columnar::hash::f64_to_sortable_u64;
use crate::model::columnar::{ColumnVector, ScalarValue, ValidityBitmap, VariantRef};
use alloc::boxed::Box;

#[test]
fn swag_float_sum_has_zero_catastrophic_cancellation() {
    let mut batch = VectorBatch::new_with_schema(&[LogicalType::Int64, LogicalType::Float64], 8);
    if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
        v.extend_from_slice(&[1, 2, 3, 4, 5]);
    }
    if let ColumnData::FlatF64(v) = &mut batch.columns[1].data {
        v.extend_from_slice(&[1e16, 1.0, 2.0, 3.0, 4.0]);
    }
    batch.raw_len = 5;

    let spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(2),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![
            WindowOp::Sum(1),
            WindowOp::Avg(1),
            WindowOp::Min(1),
            WindowOp::Max(1),
        ],
    );

    let out = eval_window(
        &[batch],
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(out.len(), 1);
    assert_eq!(
        out[0].columns[2].slice_row_scalar(3),
        ScalarValue::Float64(6.0)
    );
    assert_eq!(
        out[0].columns[3].slice_row_scalar(3),
        ScalarValue::Float64(2.0)
    );
    assert_eq!(
        out[0].columns[4].slice_row_scalar(3),
        ScalarValue::Float64(1.0)
    );
    assert_eq!(
        out[0].columns[5].slice_row_scalar(3),
        ScalarValue::Float64(3.0)
    );
    assert_eq!(
        out[0].columns[2].slice_row_scalar(4),
        ScalarValue::Float64(9.0)
    );
}

#[test]
fn range_frame_and_ranking_and_lag_lead() {
    let mut batch = VectorBatch::new_with_schema(&[LogicalType::Int64, LogicalType::Int64], 8);
    if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
        v.extend_from_slice(&[1, 1, 1, 1, 2, 2]);
    }
    if let ColumnData::FlatI64(v) = &mut batch.columns[1].data {
        v.extend_from_slice(&[10, 10, 12, 20, 5, 8]);
    }
    batch.raw_len = 6;

    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Range,
            start: FrameBound::Preceding(2),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![
            WindowOp::RowNumber,
            WindowOp::Rank,
            WindowOp::DenseRank,
            WindowOp::Sum(1),
            WindowOp::Lag {
                col: 1,
                offset: 1,
                default: Some(ScalarValue::Int64(-1)),
                null_treatment: crate::ir::NullTreatment::RespectNulls,
            },
            WindowOp::Lead {
                col: 1,
                offset: 1,
                default: None,
                null_treatment: crate::ir::NullTreatment::RespectNulls,
            },
        ],
    );

    let out = eval_window(
        &[batch],
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let mut rows = Vec::new();
    for b in &out {
        for r in 0..b.len() {
            rows.push((
                b.columns[0].slice_row_scalar(r),
                b.columns[1].slice_row_scalar(r),
                b.columns[2].slice_row_scalar(r),
                b.columns[3].slice_row_scalar(r),
                b.columns[4].slice_row_scalar(r),
                b.columns[5].slice_row_scalar(r),
                b.columns[6].slice_row_scalar(r),
                b.columns[7].slice_row_scalar(r),
            ));
        }
    }
    rows.sort_by_key(|r| match (&r.0, &r.2) {
        (ScalarValue::Int64(p), ScalarValue::Int64(rn)) => (*p, *rn),
        _ => (0, 0),
    });
    assert_eq!(rows.len(), 6);
    assert_eq!(rows[0].2, ScalarValue::Int64(1));
    assert_eq!(rows[0].3, ScalarValue::Int64(1));
    assert_eq!(rows[0].4, ScalarValue::Int64(1));
    assert_eq!(rows[0].5, ScalarValue::Int128(20));
    assert_eq!(rows[0].6, ScalarValue::Int64(-1));
    assert_eq!(rows[0].7, ScalarValue::Int64(10));
    assert_eq!(rows[2].2, ScalarValue::Int64(3));
    assert_eq!(rows[2].3, ScalarValue::Int64(3));
    assert_eq!(rows[2].4, ScalarValue::Int64(2));
    assert_eq!(rows[2].5, ScalarValue::Int128(32));
    assert_eq!(rows[3].5, ScalarValue::Int128(20));
    assert_eq!(rows[3].7, ScalarValue::Null);
}

#[test]
fn bounded_rows_f64_minmax_nan_parity_with_general() {
    for vals in [
        vec![10.0, f64::NAN, f64::NAN],
        vec![f64::NAN, 5.0],
        vec![f64::NAN, f64::NAN],
    ] {
        let n = vals.len();
        let mut batch =
            VectorBatch::new_with_schema(&[LogicalType::Int64, LogicalType::Float64], n);
        if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
            v.extend(0..n as i64);
        }
        if let ColumnData::FlatF64(v) = &mut batch.columns[1].data {
            v.extend_from_slice(&vals);
        }
        batch.raw_len = n;

        let direct_spec = WindowSpec::new(
            Vec::new(),
            vec![SortKey::asc(0)],
            WindowFrame {
                kind: FrameKind::Rows,
                start: FrameBound::Preceding(1),
                end: FrameBound::CurrentRow,
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::Min(1), WindowOp::Max(1)],
        );
        // Including `WindowOp::Rank` forces the general `eval_framed_minmax` path.
        let general_spec = WindowSpec {
            funcs: vec![WindowOp::Rank, WindowOp::Min(1), WindowOp::Max(1)],
            ..direct_spec.clone()
        };

        let direct = eval_window(
            &[batch.clone()],
            &direct_spec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let general = eval_window(
            &[batch],
            &general_spec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();

        for i in 0..n {
            let d_min = direct[0].columns[2].slice_row_scalar(i);
            let g_min = general[0].columns[3].slice_row_scalar(i);
            let d_max = direct[0].columns[3].slice_row_scalar(i);
            let g_max = general[0].columns[4].slice_row_scalar(i);
            match (d_min, g_min) {
                (ScalarValue::Float64(a), ScalarValue::Float64(b)) => {
                    assert_eq!(
                        f64_to_sortable_u64(a),
                        f64_to_sortable_u64(b),
                        "min row {i}"
                    );
                }
                other => panic!("unexpected min: {other:?}"),
            }
            match (d_max, g_max) {
                (ScalarValue::Float64(a), ScalarValue::Float64(b)) => {
                    assert_eq!(
                        f64_to_sortable_u64(a),
                        f64_to_sortable_u64(b),
                        "max row {i}"
                    );
                }
                other => panic!("unexpected max: {other:?}"),
            }
        }
    }
}

#[test]
fn range_offset_frame_with_nan_in_order_by_asc_and_desc() {
    let mut batch = VectorBatch::new_with_schema(&[LogicalType::Float64, LogicalType::Int64], 8);
    if let ColumnData::FlatF64(v) = &mut batch.columns[0].data {
        v.extend_from_slice(&[f64::NAN, f64::NAN, 1.0, 2.0, 3.0]);
    }
    if let ColumnData::FlatI64(v) = &mut batch.columns[1].data {
        v.extend_from_slice(&[10, 20, 1, 2, 3]);
    }
    batch.raw_len = 5;

    for descending in [false, true] {
        let spec = WindowSpec::new(
            Vec::new(),
            vec![SortKey {
                col: 0,
                descending,
                nulls_first: false,
            }],
            WindowFrame {
                kind: FrameKind::Range,
                start: FrameBound::Preceding(1),
                end: FrameBound::Following(1),
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::CountStar, WindowOp::Sum(1)],
        );
        let out = eval_window(
            core::slice::from_ref(&batch),
            &spec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let b = &out[0];
        let mut got = Vec::new();
        for r in 0..b.len() {
            let ScalarValue::Float64(x) = b.columns[0].slice_row_scalar(r) else {
                panic!("expected f64");
            };
            let ScalarValue::Int64(cnt) = b.columns[2].slice_row_scalar(r) else {
                panic!("expected count");
            };
            let ScalarValue::Int128(sum) = b.columns[3].slice_row_scalar(r) else {
                panic!("expected sum");
            };
            got.push((x.is_nan(), if x.is_nan() { 0 } else { x as i64 }, cnt, sum));
        }
        got.sort_by_key(|&(is_nan, v, _, _)| (is_nan, v));
        assert_eq!(
            got,
            vec![
                (false, 1, 2, 3),
                (false, 2, 3, 6),
                (false, 3, 2, 5),
                (true, 0, 2, 30),
                (true, 0, 2, 30),
            ],
            "descending={descending}"
        );
    }
}

#[test]
fn frame_bounds_reject_negative_and_handle_i64_max_safely() {
    let mut batch = VectorBatch::new_with_schema(&[LogicalType::Int64], 4);
    if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
        v.extend_from_slice(&[10, 20, 30]);
    }
    batch.raw_len = 3;

    // Negative Preceding(-1) must fail cleanly with InvalidPlan.
    let neg_spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(-1),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::CountStar],
    );
    assert!(matches!(
        eval_window(
            &[batch.clone()],
            &neg_spec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel
        ),
        Err(EngineError::InvalidPlan(_))
    ));

    // Following(i64::MAX) must saturate cleanly without overflow or truncation.
    let max_spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::CurrentRow,
            end: FrameBound::Following(i64::MAX),
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::CountStar, WindowOp::Sum(0)],
    );
    let out = eval_window(
        &[batch],
        &max_spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(out[0].columns[1].slice_row_scalar(0), ScalarValue::Int64(3));
    assert_eq!(
        out[0].columns[2].slice_row_scalar(0),
        ScalarValue::Int128(60)
    );

    // Window SUM(Date32) must be rejected by schema validation.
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
    use alloc::format;

    let n_rows = if cfg!(miri) { 32usize } else { 128usize };
    let schema = [LogicalType::Utf8, LogicalType::Int64, LogicalType::Float64];
    let mut batch = VectorBatch::new_with_schema(&schema, n_rows);
    let mut arena = Vec::new();
    let mut val_bm = ValidityBitmap::all_valid(n_rows);
    for i in 0..n_rows {
        let key = format!("partition_key_long_{:03}", i % 40);
        if let ColumnData::StringView { views: v, .. } = &mut batch.columns[0].data {
            let off = arena.len() as u32;
            arena.extend_from_slice(key.as_bytes());
            v.push(crate::model::columnar::StringView::new_outline(
                key.as_bytes(),
                0,
                off,
            ));
        }
        if let ColumnData::FlatI64(v) = &mut batch.columns[1].data {
            v.push((n_rows - i) as i64);
        }
        if let ColumnData::FlatF64(v) = &mut batch.columns[2].data {
            if i % 9 == 0 {
                val_bm.set_null(i);
                v.push(0.0);
            } else {
                v.push((i as f64) * 1.5);
            }
        }
    }
    batch.columns[2].set_arrow_validity(Some(val_bm));
    if let ColumnData::StringView { buffers, .. } = &mut batch.columns[0].data {
        let _ = buffers.push(crate::model::columnar::BufferBacking::from_vec(arena));
    }
    batch.raw_len = n_rows;

    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(2),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Sum(2), WindowOp::Min(2), WindowOp::RowNumber],
    );

    let ref_out = eval_window(
        &[batch.clone()],
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();

    let budget = BudgetPool::new(usize::MAX, None);
    let mut col = WindowPartitionCollector::new(
        &schema,
        &spec.partition_by,
        0x1234_5678,
        budget.register_reservation(256 * 1024),
    );
    col.push_batch(&batch, None).unwrap();
    let mut sink = crate::engine::CollectBatchSink::new();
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
    let streamed_out = sink.into_batches();

    let collect = |bs: &[OwnedBatch]| {
        let mut rows = Vec::new();
        for b in bs {
            for r in 0..b.len() {
                rows.push((
                    b.columns[0].slice_row_scalar(r),
                    b.columns[1].slice_row_scalar(r),
                    b.columns[2].slice_row_scalar(r),
                    b.columns[3].slice_row_scalar(r),
                    b.columns[4].slice_row_scalar(r),
                    b.columns[5].slice_row_scalar(r),
                ));
            }
        }
        rows.sort_by(|a, b| format!("{a:?}").cmp(&format!("{b:?}")));
        rows
    };
    assert_eq!(collect(&streamed_out), collect(&ref_out));
}

#[test]
fn mixed_batch_stream_window_partition_hash_parity_via_pipeline() {
    use crate::engine::{BatchSliceSource, PipelineGraph, Sink};
    use crate::host::NoopClock;
    use alloc::boxed::Box;
    use alloc::format;

    let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Float64];

    // Batch 0: flat non-null unfiltered Int64 partition key (fast path).
    let mut b0 = VectorBatch::new_with_schema(&schema, 4);
    if let ColumnData::FlatI64(v) = &mut b0.columns[0].data {
        v.extend_from_slice(&[10, 20, 30, 10]);
    }
    if let ColumnData::FlatI64(v) = &mut b0.columns[1].data {
        v.extend_from_slice(&[1, 1, 1, 2]);
    }
    if let ColumnData::FlatF64(v) = &mut b0.columns[2].data {
        v.extend_from_slice(&[1.0, 2.0, 3.0, 4.0]);
    }
    b0.raw_len = 4;

    // Batch 1: nullable Int64 partition key with `validity: Some` (fallback path).
    let mut b1 = VectorBatch::new_with_schema(&schema, 4);
    if let ColumnData::FlatI64(v) = &mut b1.columns[0].data {
        v.extend_from_slice(&[10, 0, 20, 0]);
    }
    let mut bm1 = ValidityBitmap::all_valid(4);
    bm1.set_null(1);
    bm1.set_null(3);
    b1.columns[0].set_arrow_validity(Some(bm1));
    if let ColumnData::FlatI64(v) = &mut b1.columns[1].data {
        v.extend_from_slice(&[3, 1, 2, 2]);
    }
    if let ColumnData::FlatF64(v) = &mut b1.columns[2].data {
        v.extend_from_slice(&[5.0, 6.0, 7.0, 8.0]);
    }
    b1.raw_len = 4;

    // Batch 2: filtered batch with `sel: Some` (fallback path).
    let mut b2 = VectorBatch::new_with_schema(&schema, 4);
    if let ColumnData::FlatI64(v) = &mut b2.columns[0].data {
        v.extend_from_slice(&[99, 20, 30, 99]);
    }
    if let ColumnData::FlatI64(v) = &mut b2.columns[1].data {
        v.extend_from_slice(&[99, 3, 2, 99]);
    }
    if let ColumnData::FlatF64(v) = &mut b2.columns[2].data {
        v.extend_from_slice(&[99.0, 9.0, 10.0, 99.0]);
    }
    b2.raw_len = 4;
    b2.sel = Some(vec![1, 2]);

    // Batch 3: Dictionary-encoded Int64 partition key (fallback path).
    let dict_vals = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10, 20, 30]));
    let b3 = VectorBatch {
        columns: vec![
            ColumnVector::new(
                LogicalType::Dict {
                    key_bits: 32,
                    value_type: Box::new(LogicalType::Int64),
                },
                ColumnData::Dictionary {
                    keys: crate::model::columnar::DictKeys::U32(vec![0, 2, 1]),
                    values: alloc::sync::Arc::new(dict_vals),
                },
            ),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![4, 3, 4])),
            ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![11.0, 12.0, 13.0]),
            ),
        ],
        sel: None,
        raw_len: 3,
        batch_seq: 3,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    let batches = vec![b0, b1, b2, b3];
    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(2),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![
            WindowOp::RowNumber,
            WindowOp::Sum(2),
            WindowOp::Lag {
                col: 2,
                offset: 1,
                default: None,
                null_treatment: crate::ir::NullTreatment::RespectNulls,
            },
        ],
    );

    let ref_out = eval_window(
        &batches,
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();

    let source = BatchSliceSource::new(schema.to_vec(), &batches);
    let pipe = PipelineGraph::new().with_sink(Sink::Window(spec));
    let (pipe_out, _) = pipe
        .execute(&source, &InlineExecutor, &NeverCancel, &NoopClock)
        .unwrap();

    for (seq, b) in pipe_out.iter().enumerate() {
        assert_eq!(b.batch_seq, seq as u64);
    }

    let collect = |bs: &[OwnedBatch]| {
        let mut rows = Vec::new();
        for b in bs {
            for r in 0..b.len() {
                rows.push((
                    b.columns[0].slice_row_scalar(r),
                    b.columns[1].slice_row_scalar(r),
                    b.columns[2].slice_row_scalar(r),
                    b.columns[3].slice_row_scalar(r),
                    b.columns[4].slice_row_scalar(r),
                    b.columns[5].slice_row_scalar(r),
                ));
            }
        }
        rows.sort_by(|a, b| format!("{a:?}").cmp(&format!("{b:?}")));
        rows
    };
    assert_eq!(collect(&pipe_out), collect(&ref_out));
}

#[test]
fn huge_bounded_rows_offsets_linear_and_monotonic_batch_seq() {
    let n = if cfg!(miri) { 128usize } else { 70_000usize };
    let mut batch = VectorBatch::new_with_schema(&[LogicalType::Int64, LogicalType::Float64], n);
    if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
        v.extend(0..n as i64);
    }
    if let ColumnData::FlatF64(v) = &mut batch.columns[1].data {
        v.extend((0..n).map(|_| 1.0));
    }
    batch.raw_len = n;

    // `ROWS BETWEEN 10000000 PRECEDING AND CURRENT ROW` (exceeds BOUNDED_BLOCK_ROWS).
    let spec_prec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(10_000_000),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![
            WindowOp::Sum(1),
            WindowOp::Lag {
                col: 1,
                offset: 1,
                default: None,
                null_treatment: crate::ir::NullTreatment::RespectNulls,
            },
        ],
    );
    let out_prec = eval_window(
        &[batch.clone()],
        &spec_prec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let mut seen = 0usize;
    for (seq, b) in out_prec.iter().enumerate() {
        assert_eq!(b.batch_seq, seq as u64, "batch_seq must be monotonic");
        for r in 0..b.len() {
            let row_idx = seen + r;
            assert_eq!(
                b.columns[2].slice_row_scalar(r),
                ScalarValue::Float64((row_idx + 1) as f64)
            );
            let expected_lag = if row_idx == 0 {
                ScalarValue::Null
            } else {
                ScalarValue::Float64(1.0)
            };
            assert_eq!(b.columns[3].slice_row_scalar(r), expected_lag);
        }
        seen += b.len();
    }
    assert_eq!(seen, n);

    // `ROWS BETWEEN CURRENT ROW AND i64::MAX FOLLOWING`.
    let spec_foll = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::CurrentRow,
            end: FrameBound::Following(i64::MAX),
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Sum(1)],
    );
    let out_foll = eval_window(
        &[batch],
        &spec_foll,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let mut seen_f = 0usize;
    for (seq, b) in out_foll.iter().enumerate() {
        assert_eq!(b.batch_seq, seq as u64, "batch_seq must be monotonic");
        for r in 0..b.len() {
            let row_idx = seen_f + r;
            assert_eq!(
                b.columns[2].slice_row_scalar(r),
                ScalarValue::Float64((n - row_idx) as f64)
            );
        }
        seen_f += b.len();
    }
    assert_eq!(seen_f, n);
}

#[test]
fn range_i64_past_2_pow_53_is_exact_and_non_numeric_range_rejected() {
    let base = 1i64 << 54;
    let mut batch = VectorBatch::new_with_schema(&[LogicalType::Int64], 4);
    if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
        v.extend_from_slice(&[base, base + 1, base + 2, base + 4]);
    }
    batch.raw_len = 4;

    // `RANGE BETWEEN 1 PRECEDING AND CURRENT ROW` must distinguish `base+1` from `base+2`.
    let spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Range,
            start: FrameBound::Preceding(1),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::CountStar],
    );
    let out = eval_window(
        &[batch],
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let counts: Vec<ScalarValue> = (0..4)
        .map(|r| out[0].columns[1].slice_row_scalar(r))
        .collect();
    assert_eq!(
        counts,
        vec![
            ScalarValue::Int64(1), // {base}
            ScalarValue::Int64(2), // {base, base+1}
            ScalarValue::Int64(2), // {base+1, base+2}
            ScalarValue::Int64(1), // {base+4}
        ]
    );

    // Non-numeric Utf8 ORDER BY with RANGE numeric offset must fail with InvalidPlan.
    let mut str_batch = VectorBatch::new_with_schema(&[LogicalType::Utf8], 2);
    if let ColumnData::StringView { views: v, .. } = &mut str_batch.columns[0].data {
        v.push(crate::model::columnar::StringView::new_inline(b"a"));
        v.push(crate::model::columnar::StringView::new_inline(b"b"));
    }
    str_batch.raw_len = 2;
    assert!(matches!(
        eval_window(
            &[str_batch],
            &spec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel
        ),
        Err(EngineError::InvalidPlan(_))
    ));
}

#[test]
fn lag_lead_default_type_validation_and_coercion() {
    let mut batch = VectorBatch::new_with_schema(&[LogicalType::Int64], 3);
    if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
        v.extend_from_slice(&[10, 20, 30]);
    }
    batch.raw_len = 3;

    // Incompatible Utf8 default on Int64 column must return TypeMismatch.
    let bad_spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame::default(),
        vec![WindowOp::Lag {
            col: 0,
            offset: 1,
            default: Some(ScalarValue::Utf8(alloc::string::String::from("bad"))),
            null_treatment: crate::ir::NullTreatment::RespectNulls,
        }],
    );
    assert!(matches!(
        eval_window(
            &[batch.clone()],
            &bad_spec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel
        ),
        Err(EngineError::TypeMismatch(_))
    ));

    // Widening Int32 default on Int64 column coerces cleanly instead of pushing 0.
    let ok_spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame::default(),
        vec![WindowOp::Lag {
            col: 0,
            offset: 1,
            default: Some(ScalarValue::Int32(-7)),
            null_treatment: crate::ir::NullTreatment::RespectNulls,
        }],
    );
    let out = eval_window(
        &[batch],
        &ok_spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        out[0].columns[1].slice_row_scalar(0),
        ScalarValue::Int64(-7)
    );
}

#[test]
fn nan_minmax_consistent_between_hash_agg_and_window_matching_duckdb() {
    use crate::engine::{BatchSliceSource, PipelineGraph, Sink};
    use crate::host::NoopClock;
    use crate::ir::{AggOp, AggregateSpec};

    let mut batch = VectorBatch::new_with_schema(&[LogicalType::Float64], 3);
    if let ColumnData::FlatF64(v) = &mut batch.columns[0].data {
        v.extend_from_slice(&[1.0, f64::NAN, 5.0]);
    }
    batch.raw_len = 3;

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
    assert!(matches!(
        agg_out[0].columns[1].slice_row_scalar(0),
        ScalarValue::Float64(v) if v.is_nan()
    ));

    let win_spec = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::UnboundedFollowing,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Min(0), WindowOp::Max(0)],
    );
    let win_out = eval_window(
        &[batch],
        &win_spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        win_out[0].columns[1].slice_row_scalar(0),
        ScalarValue::Float64(1.0)
    );
    assert!(matches!(
        win_out[0].columns[2].slice_row_scalar(0),
        ScalarValue::Float64(v) if v.is_nan()
    ));
}

#[test]
fn window_variant_and_dictionary_partitions_never_collapse() {
    use crate::engine::{BatchSliceSource, PipelineGraph, Sink};
    use crate::host::NoopClock;
    use crate::model::columnar::{
        BufferBacking, BufferBackingList, DictKeys, StringView, VariantColumn,
        VariantMetadataBuilder, variant_enc,
    };
    use alloc::boxed::Box;
    use alloc::sync::Arc;

    // 1. Dictionary partition keys: 2 distinct dictionary values must produce 2 distinct
    //    partitions (`ROW_NUMBER()` resets to 1 in each).
    let dict_ty = LogicalType::Dict {
        key_bits: 32,
        value_type: Box::new(LogicalType::Utf8),
    };
    let dict_vals = Arc::new(ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: vec![
                StringView::new_inline(b"dept_a"),
                StringView::new_inline(b"dept_b"),
            ],
            buffers: BufferBackingList::Empty,
        },
    ));
    let dict_batch = VectorBatch {
        columns: vec![
            ColumnVector::new(
                dict_ty,
                ColumnData::Dictionary {
                    keys: DictKeys::U32(vec![0, 1, 0, 1]),
                    values: dict_vals,
                },
            ),
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![10, 20, 30, 40]),
            ),
        ],
        sel: None,
        raw_len: 4,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber, WindowOp::Sum(1)],
    );
    let dict_out = eval_window(
        &[dict_batch],
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let mut dict_rows = Vec::new();
    for b in &dict_out {
        for r in 0..b.len() {
            dict_rows.push((
                b.columns[0].slice_row_scalar(r),
                b.columns[2].slice_row_scalar(r),
                b.columns[3].slice_row_scalar(r),
            ));
        }
    }
    dict_rows.sort_by(|a, b| alloc::format!("{a:?}").cmp(&alloc::format!("{b:?}")));
    assert_eq!(
        dict_rows,
        vec![
            (
                ScalarValue::Utf8(alloc::string::String::from("dept_a")),
                ScalarValue::Int64(1),
                ScalarValue::Int128(10)
            ),
            (
                ScalarValue::Utf8(alloc::string::String::from("dept_a")),
                ScalarValue::Int64(2),
                ScalarValue::Int128(40)
            ),
            (
                ScalarValue::Utf8(alloc::string::String::from("dept_b")),
                ScalarValue::Int64(1),
                ScalarValue::Int128(20)
            ),
            (
                ScalarValue::Utf8(alloc::string::String::from("dept_b")),
                ScalarValue::Int64(2),
                ScalarValue::Int128(60)
            ),
        ]
    );

    // 2. Variant partition keys through Pipeline (`WindowPartitionCollector` staging):
    //    must NOT panic and must keep distinct Variant objects/numbers in distinct partitions!
    let mut mb = VariantMetadataBuilder::with_seed(9);
    let k = mb.intern(b"p");
    let (meta, rm) = mb.finish();
    let mut arena = Vec::new();
    let mut pack = |bytes: &[u8]| -> StringView {
        if let Some(inl) = StringView::try_new_inline(bytes) {
            inl
        } else {
            let off = arena.len() as u32;
            arena.extend_from_slice(bytes);
            StringView::new_outline(bytes, 0, off)
        }
    };
    let mut v1 = Vec::new();
    variant_enc::encode_i64(&mut v1, 1);
    let mut v2 = Vec::new();
    variant_enc::encode_str(&mut v2, b"partition_string_longer_than_12_bytes");
    let mut o1 = Vec::new();
    variant_enc::encode_object(&mut o1, &[(rm[k as usize], &v1)]);
    let views = vec![pack(&v1), pack(&v2), pack(&o1), pack(&v1), pack(&v2)];
    let var_bufs = if arena.is_empty() {
        BufferBackingList::Empty
    } else {
        BufferBackingList::One(BufferBacking::from_vec(arena))
    };
    let var_batch = VectorBatch {
        columns: vec![
            ColumnVector::new(
                LogicalType::Variant,
                ColumnData::Variant(Box::new(VariantColumn::from_parts(meta, views, var_bufs))),
            ),
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![10, 100, 1000, 20, 200]),
            ),
        ],
        sel: None,
        raw_len: 5,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let src = BatchSliceSource::from_batches(core::slice::from_ref(&var_batch));
    let (var_out, _) = PipelineGraph::new()
        .with_sink(Sink::Window(spec))
        .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
        .unwrap();
    let mut rn_sum_pairs = Vec::new();
    for b in &var_out {
        for r in 0..b.len() {
            rn_sum_pairs.push((
                b.columns[2].slice_row_scalar(r),
                b.columns[3].slice_row_scalar(r),
            ));
        }
    }
    rn_sum_pairs.sort_by(|a, b| alloc::format!("{a:?}").cmp(&alloc::format!("{b:?}")));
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
    use crate::engine::{BatchSliceSource, EngineConfig, PipelineGraph, Sink};
    use crate::host::{MemSpillIo, NoopClock, SpillIo};
    use alloc::sync::Arc;

    let n_batches = if cfg!(miri) { 4usize } else { 12usize };
    let per_batch = if cfg!(miri) { 32usize } else { 256usize };
    let mut batches = Vec::with_capacity(n_batches);
    for bi in 0..n_batches {
        let mut b = VectorBatch::new_with_schema(
            &[LogicalType::Int64, LogicalType::Int64, LogicalType::Float64],
            per_batch,
        );
        for i in 0..per_batch {
            let row = (bi * per_batch + i) as i64;
            if let ColumnData::FlatI64(p) = &mut b.columns[0].data {
                p.push(row % 17);
            }
            if let ColumnData::FlatI64(o) = &mut b.columns[1].data {
                o.push(row);
            }
            if let ColumnData::FlatF64(v) = &mut b.columns[2].data {
                v.push((row % 50) as f64 * 1.25);
            }
        }
        b.raw_len = per_batch;
        b.batch_seq = bi as u64;
        batches.push(b);
    }

    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(5),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Sum(2), WindowOp::Min(2), WindowOp::RowNumber],
    );

    let src_ref = BatchSliceSource::from_batches(&batches);
    let (ref_out, _) = PipelineGraph::new()
        .with_sink(Sink::Window(spec.clone()))
        .execute(&src_ref, &InlineExecutor, &NeverCancel, &NoopClock)
        .unwrap();

    let spill = Arc::new(MemSpillIo::new(32 << 20));
    let tight_limit = if cfg!(miri) { 2 * 1024 } else { 16 * 1024 };
    let pool = Arc::new(BudgetPool::new(tight_limit, Some(Arc::clone(&spill) as _)));
    let cfg = EngineConfig {
        budget_pool: Some(Arc::clone(&pool)),
        ..EngineConfig::default()
    };
    let src_spill = BatchSliceSource::from_batches(&batches);
    let (spill_out, prof) = PipelineGraph::with_config(cfg)
        .with_sink(Sink::Window(spec))
        .execute(&src_spill, &InlineExecutor, &NeverCancel, &NoopClock)
        .unwrap();
    assert!(
        prof.ops.last().unwrap().spilled_bytes > 0,
        "expected tight budget window to spill staging buckets"
    );
    assert_eq!(spill.spill_bytes(), 0);
    assert_eq!(pool.used(), 0);

    let extract = |bs: &[OwnedBatch]| -> Vec<(i64, i64, u64, u64, i64)> {
        let mut rows = Vec::new();
        for b in bs {
            for r in 0..b.len() {
                let ScalarValue::Int64(p) = b.columns[0].slice_row_scalar(r) else {
                    panic!("p");
                };
                let ScalarValue::Int64(o) = b.columns[1].slice_row_scalar(r) else {
                    panic!("o");
                };
                let ScalarValue::Float64(s) = b.columns[3].slice_row_scalar(r) else {
                    panic!("s");
                };
                let ScalarValue::Float64(m) = b.columns[4].slice_row_scalar(r) else {
                    panic!("m");
                };
                let ScalarValue::Int64(rn) = b.columns[5].slice_row_scalar(r) else {
                    panic!("rn");
                };
                rows.push((p, o, s.to_bits(), m.to_bits(), rn));
            }
        }
        rows.sort_unstable();
        rows
    };
    assert_eq!(extract(&ref_out), extract(&spill_out));
}

#[test]
fn segment_tree_range_frame_matches_general_bounds_with_floats_and_nans() {
    let mut batch = VectorBatch::new_with_schema(
        &[LogicalType::Int64, LogicalType::Float64, LogicalType::Utf8],
        10,
    );
    let orders = [1i64, 2, 2, 5, 6, 10, 11];
    let vals = [1e16, 1.0, 2.0, -5.0, 3.0, f64::NAN, 7.0];
    let strs = [
        "delta", "bravo", "charlie", "alpha", "echo", "golf", "foxtrot",
    ];
    let mut arena = Vec::new();
    if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
        v.extend_from_slice(&orders);
    }
    if let ColumnData::FlatF64(v) = &mut batch.columns[1].data {
        v.extend_from_slice(&vals);
    }
    if let ColumnData::StringView { views: v, buffers } = &mut batch.columns[2].data {
        for s in strs {
            let b = s.as_bytes();
            if let Some(inl) = crate::model::columnar::StringView::try_new_inline(b) {
                v.push(inl);
            } else {
                let off = arena.len() as u32;
                arena.extend_from_slice(b);
                v.push(crate::model::columnar::StringView::new_outline(b, 0, off));
            }
        }
        if !arena.is_empty() {
            let _ = buffers.push(crate::model::columnar::BufferBacking::from_vec(arena));
        }
    }
    batch.raw_len = orders.len();

    let spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Range,
            start: FrameBound::Preceding(3),
            end: FrameBound::Following(1),
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![
            WindowOp::Sum(1),
            WindowOp::Avg(1),
            WindowOp::Min(1),
            WindowOp::Max(1),
            WindowOp::Min(2),
            WindowOp::Max(2),
        ],
    );
    let out = eval_window(
        &[batch],
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let b = &out[0];
    // Row 3 (order=5, range [2, 6] -> indices 1..=4: vals [1.0, 2.0, -5.0, 3.0]):
    // sum = 1.0 (no 1e16 cancellation!), avg = 0.25, min = -5.0, max = 3.0,
    // min_str = "alpha", max_str = "echo".
    assert_eq!(b.columns[3].slice_row_scalar(3), ScalarValue::Float64(1.0));
    assert_eq!(b.columns[4].slice_row_scalar(3), ScalarValue::Float64(0.25));
    assert_eq!(b.columns[5].slice_row_scalar(3), ScalarValue::Float64(-5.0));
    assert_eq!(b.columns[6].slice_row_scalar(3), ScalarValue::Float64(3.0));
    assert_eq!(
        b.columns[7].slice_row_scalar(3),
        ScalarValue::Utf8(alloc::string::String::from("alpha"))
    );
    assert_eq!(
        b.columns[8].slice_row_scalar(3),
        ScalarValue::Utf8(alloc::string::String::from("echo"))
    );
    // Row 6 (order=11, range [8, 12] -> indices 5..=6: [NaN, 7.0]):
    // min = 7.0, max = NaN (DuckDB order).
    assert_eq!(b.columns[5].slice_row_scalar(6), ScalarValue::Float64(7.0));
    assert!(matches!(
        b.columns[6].slice_row_scalar(6),
        ScalarValue::Float64(v) if v.is_nan()
    ));
}

#[test]
fn window_multi_chunk_variant_remap_absent_dict_constant_range_and_1fd_spill() {
    use crate::engine::{CollectBatchSink, MemoryReservation};
    use crate::host::{IoError, MemSpillIo, SpillFile, SpillIo};
    use crate::ir::{FrameBound, FrameKind, WindowFrame, WindowOp};
    use crate::model::columnar::{
        BufferBacking, BufferBackingList, DictKeys, ScalarValue, StringView, VariantColumn,
        VariantMetadataBuilder, variant_enc,
    };
    use alloc::sync::Arc;
    use core::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};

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
    let dict_vals = Arc::new(ColumnVector::new(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![10, 20, 30]),
    ));
    let dict_col = ColumnVector::new(
        LogicalType::Dict {
            key_bits: 32,
            value_type: Box::new(LogicalType::Int64),
        },
        ColumnData::Dictionary {
            keys: DictKeys::U32(vec![0, 1, 2, 1]),
            values: dict_vals,
        },
    );
    let const_col = ColumnVector::new(
        LogicalType::Float64,
        ColumnData::Constant {
            value: ScalarValue::Float64(2.5),
            len: 4,
        },
    );
    let mut absent_col =
        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 0, 3, 0]));
    let mut v_bm = ValidityBitmap::all_valid(4);
    v_bm.set_null(1);
    v_bm.set_null(3);
    let mut a_bm = ValidityBitmap::all_null(4);
    a_bm.set_valid(3); // row 1 is Null, row 3 is Absent
    absent_col.set_validity_and_absent(Some(v_bm), Some(Box::new(a_bm)));

    let batch = VectorBatch {
        columns: vec![dict_col, const_col, absent_col],
        sel: None,
        raw_len: 4,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    let spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Range,
            start: FrameBound::Preceding(10),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![
            WindowOp::Sum(0),
            WindowOp::Avg(0),
            WindowOp::Sum(1),
            WindowOp::Avg(1),
            WindowOp::Lag {
                col: 2,
                offset: 0,
                default: None,
                null_treatment: crate::ir::NullTreatment::RespectNulls,
            },
        ],
    );
    let out = eval_window(
        core::slice::from_ref(&batch),
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let ob = &out[0];
    // Sorted order by col 0: [10 (r0), 20 (r1), 20 (r3), 30 (r2)].
    // Row 0 (val=10, range [0, 10]): sum=10, avg=10.0, const sum=2.5, avg=2.5
    assert_eq!(ob.columns[3].slice_row_scalar(0), ScalarValue::Int128(10));
    assert_eq!(
        ob.columns[4].slice_row_scalar(0),
        ScalarValue::Float64(10.0)
    );
    assert_eq!(ob.columns[5].slice_row_scalar(0), ScalarValue::Float64(2.5));
    assert_eq!(ob.columns[6].slice_row_scalar(0), ScalarValue::Float64(2.5));
    // Row 3 (val=30, range [20, 30] -> 20, 20, 30): sum=70
    assert_eq!(ob.columns[3].slice_row_scalar(3), ScalarValue::Int128(70));
    // Absent row (original r3, now at sorted pos 1 or 2) must preserve `is_absent` on both
    // passthrough col 2 and LAG(..., 0) col 7.
    let absent_count_in = (0..4).filter(|&r| ob.columns[2].is_absent(r)).count();
    let absent_count_lag = (0..4).filter(|&r| ob.columns[7].is_absent(r)).count();
    assert_eq!(absent_count_in, 1);
    assert_eq!(absent_count_lag, 1);

    // 3. Degenerate UNBOUNDED FOLLOWING / PRECEDING mixed with numeric RANGE offsets.
    let peer_batch = VectorBatch {
        columns: vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![10, 10, 20, 30, 30]),
        )],
        sel: None,
        raw_len: 5,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let deg_spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Range,
            start: FrameBound::Preceding(5),
            end: FrameBound::UnboundedPreceding,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::CountStar],
    );
    let deg_out = eval_window(
        &[peer_batch],
        &deg_spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    // For order=10 (rows 0, 1), range [5, peer_end[0]=1] has 2 rows; for 20, 30, lo > peer_end[0] -> 0.
    assert_eq!(
        deg_out[0].columns[1].slice_row_scalar(0),
        ScalarValue::Int64(2)
    );
    assert_eq!(
        deg_out[0].columns[1].slice_row_scalar(1),
        ScalarValue::Int64(2)
    );
    assert_eq!(
        deg_out[0].columns[1].slice_row_scalar(2),
        ScalarValue::Int64(0)
    );

    // 4. Multi-chunk WindowPartitionCollector Variant metadata remap (outline Variant values
    // across >= 2 chunks with distinct metadata dictionaries -> zero remap_buf_idx collision!).
    let make_var_batch = |key_name: &[u8], n_rows: usize, base_id: i64| -> VectorBatch<'static> {
        let mut mb = VariantMetadataBuilder::with_seed(13);
        let kid = mb.intern(key_name);
        let (meta, rm) = mb.finish();
        let mut arena = Vec::new();
        let mut views = Vec::with_capacity(n_rows);
        let mut pkeys = Vec::with_capacity(n_rows);
        let mut ords = Vec::with_capacity(n_rows);
        for i in 0..n_rows {
            let mut val = Vec::new();
            variant_enc::encode_str(
                &mut val,
                alloc::format!("outline_variant_payload_{:04}", base_id + i as i64).as_bytes(),
            );
            let mut obj = Vec::new();
            variant_enc::encode_object(&mut obj, &[(rm[kid as usize], &val)]);
            let off = arena.len() as u32;
            arena.extend_from_slice(&obj);
            views.push(StringView::new_outline(&obj, 0, off));
            pkeys.push(42i64); // all rows in same bucket so chunks merge into one bucket!
            ords.push(base_id + i as i64);
        }
        VectorBatch {
            columns: vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(pkeys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
                ColumnVector::new(
                    LogicalType::Variant,
                    ColumnData::Variant(Box::new(VariantColumn::from_parts(
                        meta,
                        views,
                        BufferBackingList::One(BufferBacking::from_vec(arena)),
                    ))),
                ),
            ],
            sel: None,
            raw_len: n_rows,
            batch_seq: 0,
            batch_sub_seq: 0,
            outlier_mask: None,
            outlier_rows: None,
        }
    };
    let chunk_n = if cfg!(miri) {
        64
    } else {
        crate::model::columnar::BATCH_SIZE
    };
    let vb0 = make_var_batch(b"first_key", chunk_n, 0);
    let vb1 = make_var_batch(b"second_key", 16, chunk_n as i64);
    let v_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Variant];
    let v_spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::CurrentRow,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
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
    // Every single output Variant object must decode with its exact original key and payload!
    let mut decoded_first = 0usize;
    let mut decoded_second = 0usize;
    for b in sink.batches() {
        let ColumnData::Variant(col) = &b.columns[2].data else {
            panic!("expected Variant column");
        };
        for r in 0..b.len() {
            let vr = col.value_ref(r).unwrap();
            let VariantRef::Object(obj) = vr else {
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
    assert_eq!(decoded_first, chunk_n);
    assert_eq!(decoded_second, 16);

    // 5. WindowPartitionCollector spill multiplexes all 256 buckets into 1 SpillFile per flush!
    struct CountingSpillIo {
        inner: MemSpillIo,
        created: AtomicUsize,
    }
    impl SpillIo for CountingSpillIo {
        fn create_file(&self) -> Result<Box<dyn SpillFile>, IoError> {
            self.created.fetch_add(1, AtomicOrdering::Relaxed);
            self.inner.create_file()
        }
        fn spill_bytes(&self) -> u64 {
            self.inner.spill_bytes()
        }
    }
    let c_spill = Arc::new(CountingSpillIo {
        inner: MemSpillIo::new(32 << 20),
        created: AtomicUsize::new(0),
    });
    let tight_pool = BudgetPool::new(16 * 1024, Some(Arc::clone(&c_spill) as _));
    let p_schema = [LogicalType::Int64, LogicalType::Int64];
    let mut sp_col = WindowPartitionCollector::new(
        &p_schema,
        &[0],
        7,
        tight_pool.register_default_reservation(),
    );
    // Push 1 batch spanning hundreds of distinct partition keys (> 16 KiB) -> 1 flush, 1 FD!
    let sp_batch = VectorBatch {
        columns: vec![
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((0..1200i64).collect()),
            ),
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((0..1200i64).collect()),
            ),
        ],
        sel: None,
        raw_len: 1200,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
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
    assert_eq!(sp_sink.rows(), 1200);
    assert_eq!(c_spill.spill_bytes(), 0);
    assert_eq!(tight_pool.used(), 0);
}

#[test]
fn window_variant_minmax_nan_aligns_with_cmp_mode() {
    use crate::ir::{FrameBound, FrameKind, WindowFrame, WindowOp};
    use crate::model::columnar::{
        BufferBacking, BufferBackingList, StringView, VARIANT_EMPTY_METADATA, VariantColumn,
        variant_enc,
    };

    let mut arena = Vec::new();
    let mut views = Vec::new();
    for &f in &[5.0f64, f64::NAN, -2.0] {
        let mut raw = Vec::new();
        variant_enc::encode_f64(&mut raw, f);
        if let Some(inl) = StringView::try_new_inline(&raw) {
            views.push(inl);
        } else {
            let off = arena.len() as u32;
            arena.extend_from_slice(&raw);
            views.push(StringView::new_outline(&raw, 0, off));
        }
    }
    let bufs = if arena.is_empty() {
        BufferBackingList::Empty
    } else {
        BufferBackingList::One(BufferBacking::from_vec(arena))
    };
    let batch = VectorBatch {
        columns: vec![ColumnVector::new(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(VariantColumn::from_parts(
                VARIANT_EMPTY_METADATA.to_vec(),
                views,
                bufs,
            ))),
        )],
        sel: None,
        raw_len: 3,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    // Sql3vl: -2.0 < 5.0 < NaN (MIN = -2.0, MAX = NaN).
    let sql_spec = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::UnboundedFollowing,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Min(0), WindowOp::Max(0)],
    );
    let sql_out = eval_window(
        core::slice::from_ref(&batch),
        &sql_spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let ColumnData::Variant(min_vc) = &sql_out[0].columns[1].data else {
        panic!("expected variant");
    };
    let ColumnData::Variant(max_vc) = &sql_out[0].columns[2].data else {
        panic!("expected variant");
    };
    assert!(matches!(
        min_vc.value_ref(0),
        Some(VariantRef::Float64(v)) if (v - (-2.0)).abs() == 0.0
    ));
    assert!(matches!(
        max_vc.value_ref(0),
        Some(VariantRef::Float64(v)) if v.is_nan()
    ));

    // JqTotalOrder: NaN < -2.0 < 5.0 (MIN = NaN, MAX = 5.0).
    let jq_out = eval_window(
        &[batch],
        &sql_spec,
        CmpMode::JqTotalOrder,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let ColumnData::Variant(jq_min) = &jq_out[0].columns[1].data else {
        panic!("expected variant");
    };
    let ColumnData::Variant(jq_max) = &jq_out[0].columns[2].data else {
        panic!("expected variant");
    };
    assert!(matches!(
        jq_min.value_ref(0),
        Some(VariantRef::Float64(v)) if v.is_nan()
    ));
    assert!(matches!(
        jq_max.value_ref(0),
        Some(VariantRef::Float64(v)) if (v - 5.0).abs() == 0.0
    ));
}

#[test]
fn window_range_decimal_scale_and_variant_sum_avg() {
    use crate::model::columnar::{
        BufferBacking, BufferBackingList, StringView, VARIANT_EMPTY_METADATA, VariantColumn,
        variant_enc,
    };

    // 1. Decimal(9, 2): values 1.00 (100), 1.50 (150), 2.00 (200), 3.50 (350).
    //    RANGE BETWEEN 1 PRECEDING AND CURRENT ROW must scale offset 1 -> 100 (1.00)!
    let dec_ty = LogicalType::Decimal {
        precision: 9,
        scale: 2,
    };
    let dec_batch = VectorBatch {
        columns: vec![ColumnVector::new(
            dec_ty,
            ColumnData::FlatI32(vec![100, 150, 200, 350]),
        )],
        sel: None,
        raw_len: 4,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let dec_spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Range,
            start: FrameBound::Preceding(1),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::CountStar],
    );
    let dec_out = eval_window(
        &[dec_batch],
        &dec_spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let counts: Vec<i64> = (0..4)
        .map(|r| match dec_out[0].columns[1].slice_row_scalar(r) {
            ScalarValue::Int64(c) => c,
            other => panic!("expected count, got {other:?}"),
        })
        .collect();
    // [0..=1.00]->1, [0.50..=1.50]->2, [1.00..=2.00]->3, [2.50..=3.50]->1.
    assert_eq!(counts, vec![1, 2, 3, 1]);

    // 2. Window SUM(Variant) and AVG(Variant) over mixed numeric/string/null Variant values.
    let mut views = Vec::new();
    let mut arena = Vec::new();
    let mut push_var = |encode: &dyn Fn(&mut Vec<u8>)| {
        let mut raw = Vec::new();
        encode(&mut raw);
        let sv = StringView::try_new_inline(&raw).unwrap_or_else(|| {
            let off = arena.len() as u32;
            arena.extend_from_slice(&raw);
            StringView::new_outline(&raw, 0, off)
        });
        views.push(sv);
    };
    push_var(&|r| variant_enc::encode_i64(r, 10));
    push_var(&|r| variant_enc::encode_f64(r, 20.5));
    push_var(&|r| variant_enc::encode_str(r, b"skip"));
    push_var(&|r| variant_enc::encode_i64(r, 9));

    let v_bufs = if arena.is_empty() {
        BufferBackingList::Empty
    } else {
        BufferBackingList::One(BufferBacking::from_vec(arena))
    };
    let var_batch = VectorBatch {
        columns: vec![ColumnVector::new(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(VariantColumn::from_parts(
                VARIANT_EMPTY_METADATA.to_vec(),
                views,
                v_bufs,
            ))),
        )],
        sel: None,
        raw_len: 4,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let var_spec = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::UnboundedFollowing,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Sum(0), WindowOp::Avg(0)],
    );
    let var_out = eval_window(
        &[var_batch],
        &var_spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        var_out[0].columns[1].slice_row_scalar(0),
        ScalarValue::Float64(39.5)
    );
    let ScalarValue::Float64(avg) = var_out[0].columns[2].slice_row_scalar(0) else {
        panic!("expected Float64 avg");
    };
    assert!((avg - (39.5 / 3.0)).abs() < 1e-12);

    // Scaled Decimal AVG in framed ROWS and parallel unpartitioned window evaluation.
    let dec_ty = LogicalType::Decimal {
        precision: 18,
        scale: 2,
    };
    let b_dec = VectorBatch {
        columns: vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2])),
            ColumnVector::new(dec_ty, ColumnData::FlatI64(vec![150, 250])),
        ],
        sel: None,
        raw_len: 2,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let w_spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Avg(1)],
    );
    let w_seq = eval_window(
        core::slice::from_ref(&b_dec),
        &w_spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        w_seq[0].columns[2].slice_row_scalar(0),
        ScalarValue::Float64(1.5)
    );
    assert_eq!(
        w_seq[0].columns[2].slice_row_scalar(1),
        ScalarValue::Float64(2.0)
    );

    #[cfg(feature = "std")]
    {
        let tp = crate::host::ThreadPoolExecutor::new(2);
        let w_par = eval_window(&[b_dec], &w_spec, CmpMode::Sql3vl, &tp, &NeverCancel).unwrap();
        assert_eq!(
            w_par[0].columns[2].slice_row_scalar(0),
            ScalarValue::Float64(1.5)
        );
        assert_eq!(
            w_par[0].columns[2].slice_row_scalar(1),
            ScalarValue::Float64(2.0)
        );
    }
}

#[test]
fn window_budget_64kib_multi_partition_spills_bit_exact_and_fails_without_spill() {
    use crate::engine::{BatchSliceSource, EngineConfig, PipelineGraph, Sink};
    use crate::host::{IoError, MemSpillIo, NoopClock, SpillIo};
    use alloc::sync::Arc;

    // 11 uneven batches so residual in-memory chunks remain after auto-spill during ingestion.
    let n_batches = if cfg!(miri) { 5usize } else { 11usize };
    let per_batch = if cfg!(miri) { 32usize } else { 400usize };
    let mut batches = Vec::with_capacity(n_batches);
    for bi in 0..n_batches {
        let mut b = VectorBatch::new_with_schema(
            &[LogicalType::Int64, LogicalType::Int64, LogicalType::Float64],
            per_batch,
        );
        for i in 0..per_batch {
            let row = (bi * per_batch + i) as i64;
            if let ColumnData::FlatI64(p) = &mut b.columns[0].data {
                p.push(row % 37);
            }
            if let ColumnData::FlatI64(o) = &mut b.columns[1].data {
                o.push((n_batches * per_batch) as i64 - row);
            }
            if let ColumnData::FlatF64(v) = &mut b.columns[2].data {
                v.push(((row * 13) % 97) as f64 * 0.5 - 10.0);
            }
        }
        b.raw_len = per_batch;
        b.batch_seq = bi as u64;
        batches.push(b);
    }

    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(3),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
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
                null_treatment: crate::ir::NullTreatment::RespectNulls,
            },
        ],
    );

    type WinRow = (i64, i64, i64, u64, u64, u64, u64, u64);
    let extract = |bs: &[OwnedBatch]| -> Vec<WinRow> {
        let mut rows = Vec::new();
        for b in bs {
            for r in 0..b.len() {
                let ScalarValue::Int64(p) = b.columns[0].slice_row_scalar(r) else {
                    panic!("p");
                };
                let ScalarValue::Int64(o) = b.columns[1].slice_row_scalar(r) else {
                    panic!("o");
                };
                let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                    panic!("rn");
                };
                let bits = |col_i: usize| match b.columns[col_i].slice_row_scalar(r) {
                    ScalarValue::Float64(v) => v.to_bits(),
                    other => panic!("expected f64 at col {col_i}, got {other:?}"),
                };
                rows.push((p, o, rn, bits(4), bits(5), bits(6), bits(7), bits(8)));
            }
        }
        rows.sort_unstable();
        rows
    };

    let ref_out = eval_window(
        &batches,
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let ref_rows = extract(&ref_out);

    let tight_limit = if cfg!(miri) { 4 * 1024 } else { 64 * 1024 };

    // 1. Tight 64 KiB budget WITH MemSpillIo via PipelineGraph: spills, stays <= limit, bit-exact.
    let spill = Arc::new(MemSpillIo::new(32 << 20));
    let pool = Arc::new(BudgetPool::new(tight_limit, Some(Arc::clone(&spill) as _)));
    let cfg = EngineConfig {
        budget_pool: Some(Arc::clone(&pool)),
        ..EngineConfig::default()
    };
    let src = BatchSliceSource::from_batches(&batches);
    let (pipe_out, prof) = PipelineGraph::with_config(cfg)
        .with_sink(Sink::Window(spec.clone()))
        .execute(&src, &InlineExecutor, &NeverCancel, &NoopClock)
        .unwrap();
    assert!(
        prof.ops.last().unwrap().spilled_bytes > 0,
        "expected window operator to spill under 64 KiB budget"
    );
    assert!(
        pool.peak() <= tight_limit,
        "budget peak {} exceeded limit {}",
        pool.peak(),
        tight_limit
    );
    assert_eq!(pool.used(), 0);
    assert_eq!(spill.spill_bytes(), 0);
    assert_eq!(extract(&pipe_out), ref_rows);

    // 2. Direct eval_window_with_budget under same 64 KiB cap WITH MemSpillIo.
    let direct_out = eval_window_with_budget(
        &batches,
        &spec,
        CmpMode::Sql3vl,
        Some(&pool),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert!(pool.peak() <= tight_limit);
    assert_eq!(pool.used(), 0);
    assert_eq!(spill.spill_bytes(), 0);
    assert_eq!(extract(&direct_out), ref_rows);

    // 3. Same tight budget WITHOUT SpillIo must deterministically fail with OutOfMemory.
    let no_spill_pool = Arc::new(BudgetPool::new(tight_limit, None));
    assert_eq!(
        eval_window_with_budget(
            &batches,
            &spec,
            CmpMode::Sql3vl,
            Some(&no_spill_pool),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_err(),
        EngineError::OutOfMemory
    );
    assert_eq!(no_spill_pool.used(), 0);

    let cfg_no_spill = EngineConfig {
        budget_pool: Some(Arc::clone(&no_spill_pool)),
        ..EngineConfig::default()
    };
    let src_no_spill = BatchSliceSource::from_batches(&batches);
    assert_eq!(
        PipelineGraph::with_config(cfg_no_spill)
            .with_sink(Sink::Window(spec.clone()))
            .execute(&src_no_spill, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap_err(),
        EngineError::OutOfMemory
    );
    assert_eq!(no_spill_pool.used(), 0);

    // 4. Exceeding max_spill_bytes fails deterministically with SpillLimitExceeded.
    let tiny_spill = Arc::new(MemSpillIo::new(2 * 1024));
    let tiny_spill_pool = BudgetPool::new(tight_limit, Some(Arc::clone(&tiny_spill) as _));
    assert_eq!(
        eval_window_with_budget(
            &batches,
            &spec,
            CmpMode::Sql3vl,
            Some(&tiny_spill_pool),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_err(),
        EngineError::Io(IoError::SpillLimitExceeded)
    );
    assert_eq!(tiny_spill_pool.used(), 0);
    assert_eq!(tiny_spill.spill_bytes(), 0);
}

#[test]
fn window_phase_b_repartitions_colliding_bucket_and_enforces_eval_budget() {
    use crate::host::{MemSpillIo, SpillIo};
    use crate::model::columnar::hash::hash_i64;
    use alloc::sync::Arc;

    let seed = 0x517c_c1b7_2722_0a95u64;
    let target_bucket = (hash_i64(0, seed) >> 56) as usize;
    let mut colliding_keys = vec![0i64];
    for k in 1i64..200_000 {
        if (hash_i64(k, seed) >> 56) as usize == target_bucket {
            colliding_keys.push(k);
            if colliding_keys.len() == 4 {
                break;
            }
        }
    }
    assert_eq!(colliding_keys.len(), 4);

    // Each of the 4 colliding partitions has 250 rows (~6 KiB in + ~12 KiB out = ~18 KiB <= 28 KiB),
    // while their combined bucket (1000 rows = ~24 KiB in + ~48 KiB out) exceeds the 28 KiB cap.
    let per_part = if cfg!(miri) { 24usize } else { 250usize };
    let total = colliding_keys.len() * per_part;
    let mut pkeys = Vec::with_capacity(total);
    let mut ords = Vec::with_capacity(total);
    let mut vals = Vec::with_capacity(total);
    for (ki, &k) in colliding_keys.iter().enumerate() {
        for i in 0..per_part {
            pkeys.push(k);
            ords.push((per_part - i) as i64);
            vals.push((ki * 1000 + i) as f64 * 0.25);
        }
    }
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(pkeys)),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
            ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(vals)),
        ],
        total,
        0,
    );
    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(2),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber, WindowOp::Sum(2), WindowOp::Max(2)],
    );

    let extract = |bs: &[OwnedBatch]| -> Vec<(i64, i64, i64, u64, u64)> {
        let mut out = Vec::new();
        for b in bs {
            for r in 0..b.len() {
                let ScalarValue::Int64(p) = b.columns[0].slice_row_scalar(r) else {
                    panic!("p");
                };
                let ScalarValue::Int64(o) = b.columns[1].slice_row_scalar(r) else {
                    panic!("o");
                };
                let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                    panic!("rn");
                };
                let ScalarValue::Float64(s) = b.columns[4].slice_row_scalar(r) else {
                    panic!("s");
                };
                let ScalarValue::Float64(m) = b.columns[5].slice_row_scalar(r) else {
                    panic!("m");
                };
                out.push((p, o, rn, s.to_bits(), m.to_bits()));
            }
        }
        out.sort_unstable();
        out
    };

    let ref_rows = extract(
        &eval_window(
            core::slice::from_ref(&batch),
            &spec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap(),
    );

    // 1. Phase-B re-partitions the colliding bucket cleanly inside 28 KiB (or 4 KiB on Miri).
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
    assert_eq!(pool.used(), 0);
    assert_eq!(spill.spill_bytes(), 0);
    assert_eq!(extract(&got), ref_rows);

    // 2. When staged input fits (e.g. 24 KiB <= 30 KiB) but evaluation output exceeds 30 KiB:
    //    without SpillIo it MUST fail with OutOfMemory (proving eval-phase budget enforcement).
    let eval_tight = if cfg!(miri) { 3 * 1024 } else { 30 * 1024 };
    let no_spill = BudgetPool::new(eval_tight, None);
    assert_eq!(
        eval_window_with_budget(
            core::slice::from_ref(&batch),
            &spec,
            CmpMode::Sql3vl,
            Some(&no_spill),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_err(),
        EngineError::OutOfMemory
    );
    assert_eq!(no_spill.used(), 0);
}

#[test]
fn window_spilled_utf8_outline_and_jq_total_order_parity() {
    use crate::host::{MemSpillIo, SpillIo};
    use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};
    use alloc::format;
    use alloc::sync::Arc;

    let n = if cfg!(miri) { 64usize } else { 800usize };
    let mut arena = Vec::new();
    let mut views = Vec::with_capacity(n);
    let mut ords = Vec::with_capacity(n);
    let mut vals = Vec::with_capacity(n);
    let mut bm = ValidityBitmap::all_valid(n);
    for i in 0..n {
        let key = format!("partition_outline_utf8_key_{:03}", i % 29);
        let off = arena.len() as u32;
        arena.extend_from_slice(key.as_bytes());
        views.push(StringView::new_outline(key.as_bytes(), 0, off));
        ords.push((n - i) as i64);
        if i % 11 == 0 {
            bm.set_null(i);
            vals.push(0.0);
        } else if i % 13 == 0 {
            vals.push(f64::NAN);
        } else {
            vals.push((i % 41) as f64 * 1.5 - 12.0);
        }
    }
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views,
                    buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                },
            ),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
            ColumnVector::with_validity(LogicalType::Float64, ColumnData::FlatF64(vals), Some(bm)),
        ],
        n,
        0,
    );
    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(2),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber, WindowOp::Min(2), WindowOp::Max(2)],
    );

    type Utf8Row = (alloc::string::String, i64, i64, Option<u64>, Option<u64>);
    let extract = |bs: &[OwnedBatch]| -> Vec<Utf8Row> {
        let mut out = Vec::new();
        for b in bs {
            for r in 0..b.len() {
                let ScalarValue::Utf8(p) = b.columns[0].slice_row_scalar(r) else {
                    panic!("utf8");
                };
                let ScalarValue::Int64(o) = b.columns[1].slice_row_scalar(r) else {
                    panic!("ord");
                };
                let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                    panic!("rn");
                };
                let opt_f64 = |c: usize| match b.columns[c].slice_row_scalar(r) {
                    ScalarValue::Null => None,
                    ScalarValue::Float64(v) => Some(f64_to_sortable_u64(v)),
                    other => panic!("unexpected {other:?}"),
                };
                out.push((p, o, rn, opt_f64(4), opt_f64(5)));
            }
        }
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
        assert_eq!(pool.used(), 0);
        assert_eq!(spill.spill_bytes(), 0);
        assert_eq!(extract(&got), ref_rows, "mode={mode:?}");
    }
}

#[cfg(feature = "std")]
#[test]
fn window_parallel_and_serial_decimal_sum_overflow_match() {
    if cfg!(miri) {
        return;
    }
    let n = 16_384usize;
    let val = 10i128.pow(35);
    let ty = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    let batch = VectorBatch::dense(
        vec![ColumnVector::new(ty, ColumnData::FlatI128(vec![val; n]))],
        n,
        0,
    );
    let spec = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Sum(0)],
    );
    let exec = crate::host::ThreadPoolExecutor::new(4);
    let serial = eval_window(
        core::slice::from_ref(&batch),
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    );
    let parallel = eval_window(
        core::slice::from_ref(&batch),
        &spec,
        CmpMode::Sql3vl,
        &exec,
        &NeverCancel,
    );
    assert_eq!(serial.unwrap_err(), EngineError::Overflow);
    assert_eq!(parallel.unwrap_err(), EngineError::Overflow);
}

#[test]
fn window_uint64_numeric_range_frame() {
    let vals = vec![10u64, 12, 15, 25, u64::MAX - 2, u64::MAX];
    let batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::UInt64,
            ColumnData::FlatU64(vals),
        )],
        6,
        0,
    );
    let spec = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        WindowFrame {
            kind: FrameKind::Range,
            start: FrameBound::Preceding(3),
            end: FrameBound::Following(2),
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::CountStar],
    );
    let out = eval_window(
        core::slice::from_ref(&batch),
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let got: Vec<i64> = (0..6)
        .map(|r| match out[0].columns[1].slice_row_scalar(r) {
            ScalarValue::Int64(c) => c,
            other => panic!("unexpected {other:?}"),
        })
        .collect();
    assert_eq!(got, vec![2, 2, 2, 1, 2, 2]);
}

#[test]
fn window_range_zero_preceding_following_validates_order_by() {
    let frame = WindowFrame {
        kind: FrameKind::Range,
        start: FrameBound::Preceding(0),
        end: FrameBound::Following(0),
        exclude: crate::ir::FrameExclude::NoOthers,
    };
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2])),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![3, 4])),
        ],
        2,
        0,
    );
    // Multiple ORDER BY columns must be rejected even with 0 offset.
    let spec_multi = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0), SortKey::asc(1)],
        frame,
        vec![WindowOp::CountStar],
    );
    assert!(matches!(
        eval_window(
            core::slice::from_ref(&batch),
            &spec_multi,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        ),
        Err(EngineError::InvalidPlan(_))
    ));
    // Non-numeric ORDER BY column must also be rejected.
    let str_batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8("a".into()),
                len: 2,
            },
        )],
        2,
        0,
    );
    let spec_str = WindowSpec::new(
        Vec::new(),
        vec![SortKey::asc(0)],
        frame,
        vec![WindowOp::CountStar],
    );
    assert!(matches!(
        eval_window(
            core::slice::from_ref(&str_batch),
            &spec_str,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        ),
        Err(EngineError::InvalidPlan(_))
    ));
}

#[test]
fn window_bounded_halo_rows_do_not_cause_spurious_overflow() {
    let ty = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    // With range (2, 6) and span (2, 0), halo is [0..6] and local output window is [2..6].
    // Halo row 1 sits genuinely inside the halo and its window [0..=1] sums to
    // i128::MAX + i128::MAX (overflowing if evaluated), while every output row's window stays
    // strictly inside i128: [MAX, 1, -MAX + 2, 3].
    let vals = vec![i128::MAX, i128::MAX, -i128::MAX, 1i128, 1i128, 1i128];
    let batch = VectorBatch::dense(
        vec![ColumnVector::new(ty, ColumnData::FlatI128(vals))],
        6,
        0,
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
    let got: Vec<ScalarValue> = out
        .iter()
        .flat_map(|b| (0..b.len()).map(|r| b.columns[1].slice_row_scalar(r)))
        .collect();
    assert_eq!(
        got,
        vec![
            ScalarValue::Int128(i128::MAX),
            ScalarValue::Int128(1),
            ScalarValue::Int128(-i128::MAX + 2),
            ScalarValue::Int128(3),
        ]
    );
}

#[test]
fn window_sum_i192_exact_associative_cancellation() {
    let ty = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    // Intermediate overflow in [i128::MAX, 1] genuinely overflows i128, while every 3-row window
    // ([i128::MAX, 1, -1], [1, -1, i128::MAX], [-1, i128::MAX, 1]) cancels back to i128::MAX.
    let vals1 = vec![i128::MAX, 1i128, -1i128, i128::MAX, 1i128];
    let batch1 = VectorBatch::dense(
        vec![ColumnVector::new(
            ty.clone(),
            ColumnData::FlatI128(vals1.clone()),
        )],
        vals1.len(),
        0,
    );
    let spec_2prec = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(2),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Sum(0)],
    );
    assert_eq!(
        eval_window(
            core::slice::from_ref(&batch1),
            &spec_2prec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_err(),
        EngineError::Overflow
    );

    // Verify exact I192 SegmentTree cancellation on every non-overflowing 3-row window above.
    let tree1 = super::segtree::SegmentTree::build(
        super::segtree::SumI128Monoid,
        vals1.iter().map(|&v| (super::segtree::I192::from(v), 1u64)),
    );
    assert_eq!(tree1.query(0, 2).0.try_to_i128(), Some(i128::MAX));
    assert_eq!(tree1.query(1, 3).0.try_to_i128(), Some(i128::MAX));
    assert_eq!(tree1.query(2, 4).0.try_to_i128(), Some(i128::MAX));

    // Full-partition sum where 10^38 + 10^38 exceeds i128::MAX cancels exactly back to 0.
    let p38 = 10i128.pow(38);
    let vals2 = vec![p38, p38, -p38, -p38];
    let batch2 = VectorBatch::dense(
        vec![ColumnVector::new(ty, ColumnData::FlatI128(vals2))],
        4,
        0,
    );
    let spec_all = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::UnboundedFollowing,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Sum(0)],
    );
    let out2 = eval_window(
        core::slice::from_ref(&batch2),
        &spec_all,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let got2: Vec<ScalarValue> = (0..4)
        .map(|r| out2[0].columns[1].slice_row_scalar(r))
        .collect();
    assert_eq!(got2, vec![ScalarValue::Int128(0); 4]);
}

#[test]
fn window_unspilled_wide_string_bucket_budgets_concat_and_output_copy() {
    use super::partition::{WindowPartitionCollector, eval_window_partitioned_into_sink};
    use crate::engine::budget::BudgetPool;
    use crate::engine::pipeline::CollectBatchSink;
    use crate::host::{MemSpillIo, SpillIo};
    use crate::model::columnar::StringView;

    let schema = [LogicalType::Int64, LogicalType::Utf8];
    let make_wide_batch = |keys: &[i64], tag: u8, seq: u64| {
        let mut arena = Vec::with_capacity(keys.len() * 16 * 1024);
        let mut views = Vec::with_capacity(keys.len());
        for (i, _) in keys.iter().enumerate() {
            let s = vec![tag.wrapping_add((i % 13) as u8); 16 * 1024];
            let off = arena.len() as u32;
            arena.extend_from_slice(&s);
            views.push(StringView::new_outline(&s, 0, off));
        }
        VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys.to_vec())),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: crate::model::columnar::BufferBackingList::One(
                            crate::model::columnar::BufferBacking::from_vec(arena),
                        ),
                    },
                ),
            ],
            keys.len(),
            seq,
        )
    };

    // Two distinct keys that land in the same radix bucket across two collectors (multi-chunk).
    let seed = 0x55aa_u64;
    let bucket_shift = 64 - super::PARTITION_BUCKETS.trailing_zeros();
    let hash_bucket =
        |k: i64| (crate::model::columnar::hash::hash_i64(k, seed) >> bucket_shift) as usize;
    let k0 = 1i64;
    let target_b = hash_bucket(k0);
    let k1 = (2..10_000i64)
        .find(|&k| hash_bucket(k) == target_b)
        .unwrap();
    let b0 = make_wide_batch(&[k0; 8], b'a', 0);
    let b1 = make_wide_batch(&[k1; 8], b'A', 1);

    // Exact logical bytes for 16 rows of (Int64 + 16 KiB Utf8), with `bb < limit < 2 * bb` so
    // both chunks fit staged while the transient multi-chunk concat copy cannot.
    let bb = 16 * (16 * 1024 + 8 + 16);
    let limit = bb + bb / 2;
    let spec = WindowSpec::new(
        vec![0],
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::UnboundedFollowing,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber],
    );

    // Without spill support, Wave 1 must return OOM instead of silently allocating 2 * bb.
    let no_spill_pool = BudgetPool::new(limit, None);
    let mut c0 =
        WindowPartitionCollector::new(&schema, &[0], seed, no_spill_pool.register_reservation(0));
    let mut c1 =
        WindowPartitionCollector::new(&schema, &[0], seed, no_spill_pool.register_reservation(0));
    c0.push_batch(&b0, None).unwrap();
    c1.push_batch(&b1, None).unwrap();
    let mut sink = CollectBatchSink::new();
    let err = eval_window_partitioned_into_sink(
        vec![c0, c1],
        &spec,
        CmpMode::Sql3vl,
        Some(&no_spill_pool),
        None,
        &InlineExecutor,
        &NeverCancel,
        &mut sink,
    )
    .unwrap_err();
    assert_eq!(err, EngineError::OutOfMemory);
    assert_eq!(no_spill_pool.used(), 0);

    // With spill support, Wave 1 falls back to re-partitioning/spilling and produces exact output.
    let spill = alloc::sync::Arc::new(MemSpillIo::new(16 << 20));
    let spill_pool = BudgetPool::new(limit, Some(alloc::sync::Arc::clone(&spill) as _));
    let mut s0 =
        WindowPartitionCollector::new(&schema, &[0], seed, spill_pool.register_reservation(0));
    let mut s1 =
        WindowPartitionCollector::new(&schema, &[0], seed, spill_pool.register_reservation(0));
    s0.push_batch(&b0, None).unwrap();
    s1.push_batch(&b1, None).unwrap();
    let mut out_sink = CollectBatchSink::new();
    eval_window_partitioned_into_sink(
        vec![s0, s1],
        &spec,
        CmpMode::Sql3vl,
        Some(&spill_pool),
        None,
        &InlineExecutor,
        &NeverCancel,
        &mut out_sink,
    )
    .unwrap();
    let out_rows: usize = out_sink.batches().iter().map(VectorBatch::len).sum();
    assert_eq!(out_rows, 16);
    assert_eq!(spill.spill_bytes(), 0);
    assert_eq!(spill_pool.used(), 0);
}

#[cfg(feature = "std")]
#[test]
fn window_parallel_and_serial_i192_block_split_match() {
    if cfg!(miri) {
        return;
    }
    let n = 16_384usize;
    let mut vals = vec![0i128; n];
    vals[0] = -10;
    vals[4096] = i128::MAX;
    vals[4097] = 5;
    let ty = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    let batch = VectorBatch::dense(
        vec![ColumnVector::new(ty, ColumnData::FlatI128(vals))],
        n,
        0,
    );
    let spec = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Sum(0)],
    );
    let exec = crate::host::ThreadPoolExecutor::new(4);
    let serial = eval_window(
        core::slice::from_ref(&batch),
        &spec,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let parallel = eval_window(
        core::slice::from_ref(&batch),
        &spec,
        CmpMode::Sql3vl,
        &exec,
        &NeverCancel,
    )
    .unwrap();
    let collect = |batches: &[OwnedBatch]| -> Vec<ScalarValue> {
        batches
            .iter()
            .flat_map(|b| (0..b.len()).map(|r| b.columns[1].slice_row_scalar(r)))
            .collect()
    };
    let ser = collect(&serial);
    let par = collect(&parallel);
    assert_eq!(ser.len(), n);
    assert_eq!(par, ser);
    assert_eq!(ser[0], ScalarValue::Int128(-10));
    assert_eq!(ser[4095], ScalarValue::Int128(-10));
    assert_eq!(ser[4096], ScalarValue::Int128(i128::MAX - 10));
    assert_eq!(ser[4097], ScalarValue::Int128(i128::MAX - 5));
    assert_eq!(ser[n - 1], ScalarValue::Int128(i128::MAX - 5));
}

#[test]
fn window_prefix_overflow_uses_i192_exact_cancellation() {
    let ty = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    // Prefix overflows at row 1 (i128::MAX + 1), while row 2's bounded window [1, 2] sums to 0.
    let vals = vec![i128::MAX, 1i128, -1i128, 5i128];
    let batch = VectorBatch::dense(
        vec![ColumnVector::new(ty, ColumnData::FlatI128(vals))],
        4,
        0,
    );
    let spec = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Preceding(1),
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Sum(0)],
    );
    // Row 1 window is [i128::MAX, 1] -> Overflow.
    assert_eq!(
        eval_window(
            core::slice::from_ref(&batch),
            &spec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_err(),
        EngineError::Overflow
    );
    // With ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING, the prefix overflows i128 at row 1,
    // while every window avoids the overflowing pair and succeeds via exact I192 cancellation.
    let vals2 = vec![i128::MAX, 1i128, 10i128, 20i128];
    let batch2 = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Decimal {
                precision: 38,
                scale: 0,
            },
            ColumnData::FlatI128(vals2),
        )],
        4,
        0,
    );
    let spec2 = WindowSpec::new(
        Vec::new(),
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::Following(1),
            end: FrameBound::Following(2),
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::Sum(0)],
    );
    // Rows 0: [1, 10]=11, 1: [10, 20]=30, 2: [20]=20, 3: NULL (empty).
    let out = eval_window(
        core::slice::from_ref(&batch2),
        &spec2,
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let got: Vec<ScalarValue> = (0..4)
        .map(|r| out[0].columns[1].slice_row_scalar(r))
        .collect();
    assert_eq!(
        got,
        vec![
            ScalarValue::Int128(11),
            ScalarValue::Int128(30),
            ScalarValue::Int128(20),
            ScalarValue::Null,
        ]
    );
}

#[test]
fn window_materialized_bucket_needs_spill_and_variant_meta_expansion() {
    use super::partition::{BucketScratch, WindowPartitionCollector};
    use super::spill::SpillCtx;
    use crate::engine::budget::{BudgetPool, estimate_batch_untracked_bytes};
    use crate::engine::pipeline::{CollectBatchSink, LockedSeqSink};
    use crate::engine::radix_partition::{
        MaterializedBucket, RadixPartitionStore, materialize_buckets_owned,
    };
    use crate::host::{MemSpillIo, SpillIo, SyncLock};
    use crate::model::columnar::{BufferBackingList, VariantColumn, VariantMetadataBuilder};
    use core::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

    let make_meta = |prefix: &str| {
        let mut b = VariantMetadataBuilder::new();
        for i in 0..8 {
            b.intern(alloc::format!("{prefix}_{i}").as_bytes());
        }
        b.finish().0
    };
    let m0 = make_meta("alpha");
    let m1 = make_meta("beta_");
    assert!(m0.len() > 12 && m1.len() > 12 && m0 != m1);

    let schema = [LogicalType::Int64, LogicalType::Variant];
    let rows_per = 128usize;
    let seed = 0x1234_u64;
    let shift = 64 - super::PARTITION_BUCKETS.trailing_zeros();
    let bucket_of = |k: i64| (crate::model::columnar::hash::hash_i64(k, seed) >> shift) as usize;
    let k0 = 7i64;
    let tb = bucket_of(k0);
    let k1 = (8..10_000i64).find(|&k| bucket_of(k) == tb).unwrap();

    let make_var_batch = |k: i64, meta: Vec<u8>, seq: u64| {
        let vc = VariantColumn::from_parts(
            meta,
            vec![crate::model::columnar::variant_enc::int64_view(k); rows_per],
            BufferBackingList::Empty,
        );
        VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![k; rows_per])),
                ColumnVector::new(LogicalType::Variant, ColumnData::Variant(Box::new(vc))),
            ],
            rows_per,
            seq,
        )
    };
    let b0 = make_var_batch(k0, m0, 0);
    let b1 = make_var_batch(k1, m1, 1);
    let est = estimate_batch_untracked_bytes(&b0) + estimate_batch_untracked_bytes(&b1);
    let expanded_extra = rows_per * 2 * 16; // Shared -> PerRow adds 16 B per row.

    // Part A: limit sits strictly between `est` and `combined_bytes` so concat_res must stay
    // shrunk-only instead of returning OOM from `materialize_buckets_owned`.
    let mid_limit = est + expanded_extra / 2;
    let mid_pool = BudgetPool::new(mid_limit, None);
    let mut s0 = RadixPartitionStore::new(&schema, 2, mid_pool.register_reservation(0));
    let mut s1 = RadixPartitionStore::new(&schema, 2, mid_pool.register_reservation(0));
    let zhashes = vec![0u64; rows_per];
    s0.push_batch_with_hashes(&b0, &zhashes, None).unwrap();
    s1.push_batch_with_hashes(&b1, &zhashes, None).unwrap();
    let (mut bs0, r0) = s0.into_parts();
    let (mut bs1, r1) = s1.into_parts();
    drop((r0, r1));
    let staged = vec![bs0.swap_remove(0), bs1.swap_remove(0)];
    let mat = materialize_buckets_owned(staged, &schema, Some(&mid_pool), None).unwrap();
    let (combined, concat_res) = match mat {
        MaterializedBucket::Combined(c, r) => (c, r.expect("budgeted concat reservation")),
        MaterializedBucket::NeedsSpill(_) => {
            panic!("expected Combined with shrink-only concat_res")
        }
    };
    assert!(estimate_batch_untracked_bytes(&combined) > mid_limit);
    assert_eq!(concat_res.used(), est);
    drop((combined, concat_res));
    assert_eq!(mid_pool.used(), 0);

    // Part B: tight limit forces `MaterializedBucket::NeedsSpill`, then `sctx.eval_batches`
    // evaluates the returned batches cleanly through spill re-partitioning. Use 3 distinct
    // sub-bucket keys so each single-key partition fits `bb + max_out_est <= tight_limit` while
    // all 3 chunks together exceed `tight_limit`.
    let sub_seed = seed
        .wrapping_mul(0x9e37_79b9_7f4a_7c15)
        .wrapping_add(0xbf58_476d_1ce4_e5b9);
    let sub_of = |k: i64| crate::model::columnar::hash::hash_i64(k, sub_seed) >> 60;
    let rk0 = 1i64;
    let rk1 = (2..1000i64).find(|&k| sub_of(k) != sub_of(rk0)).unwrap();
    let rk2 = (2..1000i64)
        .find(|&k| sub_of(k) != sub_of(rk0) && sub_of(k) != sub_of(rk1))
        .unwrap();
    let rb0 = make_var_batch(rk0, make_meta("alpha"), 0);
    let rb1 = make_var_batch(rk1, make_meta("beta_"), 1);
    let rb2 = make_var_batch(rk2, make_meta("gamma"), 2);
    let est3 = estimate_batch_untracked_bytes(&rb0)
        + estimate_batch_untracked_bytes(&rb1)
        + estimate_batch_untracked_bytes(&rb2);
    let tight_limit = est3.saturating_sub(1);
    let spill = alloc::sync::Arc::new(MemSpillIo::new(16 << 20));
    let pool = BudgetPool::new(tight_limit, Some(alloc::sync::Arc::clone(&spill) as _));
    let mut staged_b = Vec::new();
    for b in [&rb0, &rb1, &rb2] {
        let mut p = RadixPartitionStore::new(&schema, 2, pool.register_reservation(0));
        p.push_batch_with_hashes(b, &zhashes, None).unwrap();
        let (mut pbs, pr) = p.into_parts();
        drop(pr);
        staged_b.push(pbs.swap_remove(0));
    }
    let batches = match materialize_buckets_owned(staged_b, &schema, Some(&pool), None).unwrap() {
        MaterializedBucket::NeedsSpill(bs) => bs,
        MaterializedBucket::Combined(..) => panic!("expected NeedsSpill under tight budget"),
    };
    let spec = WindowSpec::new(
        vec![0],
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::UnboundedFollowing,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber],
    );
    let mut sink = CollectBatchSink::new();
    let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
    let spilled = AtomicU64::new(0);
    let sctx = SpillCtx {
        schema: &schema,
        in_w: 24,
        out_w: 32,
        spec: &spec,
        cmp_mode: CmpMode::Sql3vl,
        budget: &pool,
        spilled_counter: Some(&spilled),
        cancel: &NeverCancel,
        sink: &locked_sink,
    };
    let mut sc = BucketScratch::default();
    sctx.eval_batches(batches, None, rows_per * 3, seed, 0, true, None, &mut sc)
        .unwrap();
    let out_rows: usize = sink.batches().iter().map(VectorBatch::len).sum();
    assert_eq!(out_rows, rows_per * 3);
    assert!(spilled.load(AtomicOrdering::Relaxed) > 0);
    assert_eq!(spill.spill_bytes(), 0);
    assert_eq!(pool.used(), 0);

    // Ensure partitioned collector entry point also succeeds with VariantMeta expansion.
    let mid_spill = alloc::sync::Arc::new(MemSpillIo::new(16 << 20));
    let part_pool = BudgetPool::new(mid_limit, Some(alloc::sync::Arc::clone(&mid_spill) as _));
    let mut c0 =
        WindowPartitionCollector::new(&schema, &[0], seed, part_pool.register_reservation(0));
    let mut c1 =
        WindowPartitionCollector::new(&schema, &[0], seed, part_pool.register_reservation(0));
    c0.push_batch(&b0, None).unwrap();
    c1.push_batch(&b1, None).unwrap();
    let mut out_sink = CollectBatchSink::new();
    super::partition::eval_window_partitioned_into_sink(
        vec![c0, c1],
        &spec,
        CmpMode::Sql3vl,
        Some(&part_pool),
        None,
        &InlineExecutor,
        &NeverCancel,
        &mut out_sink,
    )
    .unwrap();
    assert_eq!(
        out_sink
            .batches()
            .iter()
            .map(VectorBatch::len)
            .sum::<usize>(),
        rows_per * 2
    );
    assert_eq!(part_pool.used(), 0);
}

#[test]
fn window_eval_stream_post_feed_concat_reserve_failure_falls_back_to_rp() {
    use super::partition::BucketScratch;
    use super::spill::SpillCtx;
    use crate::engine::budget::{BudgetPool, estimate_batch_untracked_bytes};
    use crate::engine::pipeline::{CollectBatchSink, LockedSeqSink};
    use crate::host::{MemSpillIo, SpillIo, SyncLock};
    use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};
    use core::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

    let schema = [LogicalType::Int64, LogicalType::Utf8];
    let make_wide = |key: i64, tag: u8, seq: u64| {
        let mut arena = Vec::with_capacity(8 * 16 * 1024);
        let mut views = Vec::with_capacity(8);
        for i in 0..8usize {
            let s = vec![tag.wrapping_add(i as u8); 16 * 1024];
            let off = arena.len() as u32;
            arena.extend_from_slice(&s);
            views.push(StringView::new_outline(&s, 0, off));
        }
        VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![key; 8])),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                    },
                ),
            ],
            8,
            seq,
        )
    };
    let seed = 0x55aa_u64;
    let sub_seed = seed
        .wrapping_mul(0x9e37_79b9_7f4a_7c15)
        .wrapping_add(0xbf58_476d_1ce4_e5b9);
    let sub_bucket = |k: i64| crate::model::columnar::hash::hash_i64(k, sub_seed) >> 60;
    let k0 = 1i64;
    let k1 = (2..1000i64)
        .find(|&k| sub_bucket(k) != sub_bucket(k0))
        .unwrap();
    let b0 = make_wide(k0, b'a', 0);
    let b1 = make_wide(k1, b'A', 1);
    let sum_bytes = estimate_batch_untracked_bytes(&b0) + estimate_batch_untracked_bytes(&b1);
    // All batches fit in `Mode::Mem` (`sum_bytes <= limit`), while post-feed concat reservation
    // (`peak = sum_bytes + sum_bytes > limit`) fails and triggers `Mode::Rp` fallback.
    let limit = sum_bytes + sum_bytes / 4;
    let spill = alloc::sync::Arc::new(MemSpillIo::new(16 << 20));
    let pool = BudgetPool::new(limit, Some(alloc::sync::Arc::clone(&spill) as _));
    let spec = WindowSpec::new(
        vec![0],
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::UnboundedFollowing,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber],
    );
    let mut sink = CollectBatchSink::new();
    let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
    let spilled = AtomicU64::new(0);
    let sctx = SpillCtx {
        schema: &schema,
        in_w: 24,
        out_w: 32,
        spec: &spec,
        cmp_mode: CmpMode::Sql3vl,
        budget: &pool,
        spilled_counter: Some(&spilled),
        cancel: &NeverCancel,
        sink: &locked_sink,
    };
    let mut sc = BucketScratch::default();
    sctx.eval_batches(vec![b0, b1], None, 16, 0x55aa, 0, true, None, &mut sc)
        .unwrap();
    let out_rows: usize = sink.batches().iter().map(VectorBatch::len).sum();
    assert_eq!(out_rows, 16);
    assert!(spilled.load(AtomicOrdering::Relaxed) > 0);
    assert_eq!(spill.spill_bytes(), 0);
    assert_eq!(pool.used(), 0);
}

#[test]
fn window_eval_stream_mid_feed_mem_to_rp_drains_non_empty_prev() {
    use super::partition::BucketScratch;
    use super::spill::SpillCtx;
    use crate::engine::budget::{BudgetPool, estimate_batch_untracked_bytes};
    use crate::engine::pipeline::{CollectBatchSink, LockedSeqSink};
    use crate::host::{MemSpillIo, SpillIo, SyncLock};
    use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};
    use core::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

    let schema = [LogicalType::Int64, LogicalType::Utf8];
    let rows_per = 4usize;
    let str_len = if cfg!(miri) { 1024usize } else { 16 * 1024 };
    let make_wide = |key: i64, tag: u8, seq: u64| {
        let mut arena = Vec::with_capacity(rows_per * str_len);
        let mut views = Vec::with_capacity(rows_per);
        for i in 0..rows_per {
            let s = vec![tag.wrapping_add(i as u8); str_len];
            let off = arena.len() as u32;
            arena.extend_from_slice(&s);
            views.push(StringView::new_outline(&s, 0, off));
        }
        VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![key; rows_per])),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                    },
                ),
            ],
            rows_per,
            seq,
        )
    };

    // Pick 4 keys landing in distinct depth-0 re-partition sub-buckets so every sub-bucket
    // fits `bb + max_out_est <= limit` while 3+ wide batches overflow `Mode::Mem` mid-feed.
    let seed = 0x55aa_u64;
    let sub_seed = seed
        .wrapping_mul(0x9e37_79b9_7f4a_7c15)
        .wrapping_add(0xbf58_476d_1ce4_e5b9);
    let sub_bucket = |k: i64| crate::model::columnar::hash::hash_i64(k, sub_seed) >> 60;
    let mut keys = Vec::new();
    let mut seen_buckets = Vec::new();
    for k in 1..10_000i64 {
        let sb = sub_bucket(k);
        if !seen_buckets.contains(&sb) {
            seen_buckets.push(sb);
            keys.push(k);
            if keys.len() == 4 {
                break;
            }
        }
    }
    assert_eq!(keys.len(), 4);

    let b0 = make_wide(keys[0], b'a', 0);
    let b1 = make_wide(keys[1], b'e', 1);
    let b2 = make_wide(keys[2], b'i', 2);
    let b3 = make_wide(keys[3], b'm', 3);
    let single_bytes = estimate_batch_untracked_bytes(&b0);
    let total_rows = rows_per * 4;
    let (in_w, out_w) = (24usize, 32usize);

    // Budget satisfies:
    // - `over_est == false` (`total_rows * (in_w + out_w) <= limit`), so `eval_stream` starts in `Mode::Mem`;
    // - `b0 + b1` fit in `Mode::Mem` (so `prev` is non-empty), while `b2` overflows `Mode::Mem` mid-feed;
    // - `b3` exercises the already-transitioned `Mode::Rp` arm;
    // - each single-key sub-bucket (`bb + max_out_est`) fits comfortably within `limit`.
    let limit = single_bytes * 2 + single_bytes / 2;
    assert!(total_rows * (in_w + out_w) <= limit);
    assert!(single_bytes * 2 <= limit);
    assert!(single_bytes * 3 > limit);

    let spill = alloc::sync::Arc::new(MemSpillIo::new(16 << 20));
    let pool = BudgetPool::new(limit, Some(alloc::sync::Arc::clone(&spill) as _));
    let spec = WindowSpec::new(
        vec![0],
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::UnboundedFollowing,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber],
    );
    let mut sink = CollectBatchSink::new();
    let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
    let spilled = AtomicU64::new(0);
    let sctx = SpillCtx {
        schema: &schema,
        in_w,
        out_w,
        spec: &spec,
        cmp_mode: CmpMode::Sql3vl,
        budget: &pool,
        spilled_counter: Some(&spilled),
        cancel: &NeverCancel,
        sink: &locked_sink,
    };
    let mut sc = BucketScratch::default();
    sctx.eval_batches(
        vec![b0, b1, b2, b3],
        None,
        total_rows,
        seed,
        0,
        true,
        None,
        &mut sc,
    )
    .unwrap();

    let mut got: Vec<(i64, i64)> = sink
        .batches()
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(|r| {
                let ScalarValue::Int64(k) = b.columns[0].slice_row_scalar(r) else {
                    panic!("expected Int64 key");
                };
                let ScalarValue::Int64(rn) = b.columns[2].slice_row_scalar(r) else {
                    panic!("expected Int64 row_number");
                };
                (k, rn)
            })
        })
        .collect();
    got.sort_unstable();
    let mut want: Vec<(i64, i64)> = keys
        .iter()
        .flat_map(|&k| (1..=rows_per as i64).map(move |rn| (k, rn)))
        .collect();
    want.sort_unstable();
    assert_eq!(got, want);
    assert!(spilled.load(AtomicOrdering::Relaxed) > 0);
    assert!(pool.peak() <= limit);
    assert_eq!(spill.spill_bytes(), 0);
    assert_eq!(pool.used(), 0);
}

#[test]
fn window_tracked_buf_batch_accounts_bb_total_in_partition_out_est() {
    use super::partition::{BucketScratch, eval_materialized_bucket_into_sink};
    use super::spill::{SpillCtx, partition_out_est};
    use crate::engine::budget::{BudgetPool, estimate_batch_untracked_bytes};
    use crate::engine::pipeline::{CollectBatchSink, LockedSeqSink};
    use crate::host::SyncLock;
    use crate::model::columnar::{BudgetAccount, BufferBacking, BufferBackingList, StringView};
    use alloc::sync::Arc;

    let schema = [LogicalType::Int64, LogicalType::Utf8];
    let n = 8usize;
    let str_len = 8 * 1024usize;
    let tracked_bytes = n * str_len;
    let (in_w, out_w) = (24usize, 32usize);

    let make_tracked_batch = |acct: &Arc<dyn BudgetAccount>| {
        let mut arena = Vec::with_capacity(tracked_bytes);
        let mut views = Vec::with_capacity(n);
        for i in 0..n {
            let off = arena.len() as u32;
            arena.extend(core::iter::repeat_n(b'x'.wrapping_add(i as u8), str_len));
            views.push(StringView::new_outline(&arena[off as usize..], 0, off));
        }
        let bk = BufferBacking::from_vec_with_budget(arena, Some(acct))
            .expect("tracked buffer fits in budget");
        VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1; n])),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(bk),
                    },
                ),
            ],
            n,
            0,
        )
    };
    let spec = WindowSpec::new(
        vec![0],
        Vec::new(),
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::UnboundedFollowing,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber],
    );

    // 1. Tight budget: fits `tracked_bytes + untracked_bb + small headroom`, so if
    //    `partition_out_est` ignored `tracked_buffer_bytes()`, both calls would falsely succeed.
    let tight_limit = tracked_bytes + 16 * 1024;
    let tight_pool = Arc::new(BudgetPool::new(tight_limit, None));
    let tight_acct: Arc<dyn BudgetAccount> = Arc::clone(&tight_pool) as _;

    // 1a. Direct `eval_materialized_bucket_into_sink` rejects via `bb_total` in `partition_out_est`.
    {
        let batch = make_tracked_batch(&tight_acct);
        let bb = estimate_batch_untracked_bytes(&batch);
        assert_eq!(batch.tracked_buffer_bytes(), tracked_bytes);
        assert!(bb < 1024);
        let bb_total = bb + tracked_bytes;
        let out_est = partition_out_est(bb_total, n, n, in_w, out_w);
        assert!(tracked_bytes + bb + out_est > tight_limit);
        assert!(tracked_bytes + bb + partition_out_est(bb, n, n, in_w, out_w) < tight_limit);

        let mut res = tight_pool.register_reservation(0);
        res.set_usage(bb).unwrap();
        let mut sink = CollectBatchSink::new();
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let mut sc = BucketScratch::default();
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
            &mut sc,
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
        let res = tight_pool.register_reservation(0);
        let mut sink = CollectBatchSink::new();
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let sctx = SpillCtx {
            schema: &schema,
            in_w,
            out_w,
            spec: &spec,
            cmp_mode: CmpMode::Sql3vl,
            budget: &tight_pool,
            spilled_counter: None,
            cancel: &NeverCancel,
            sink: &locked_sink,
        };
        let mut sc = BucketScratch::default();
        let err = sctx
            .eval_checked(batch, res, 0x1234, 0, false, None, &mut sc)
            .unwrap_err();
        assert_eq!(err, EngineError::OutOfMemory);
        assert!(sink.batches().is_empty());
    }
    assert_eq!(tight_pool.used(), 0);

    // 2. Sufficient budget: `eval_checked` -> `eval_materialized_bucket_into_sink` succeeds,
    //    records `peak >= tracked_bytes + bb + partition_out_est(bb_total, ...)`, and frees all.
    let ok_limit = tracked_bytes * 2 + 32 * 1024;
    let ok_pool = Arc::new(BudgetPool::new(ok_limit, None));
    let ok_acct: Arc<dyn BudgetAccount> = Arc::clone(&ok_pool) as _;
    let batch = make_tracked_batch(&ok_acct);
    let bb = estimate_batch_untracked_bytes(&batch);
    let bb_total = bb + batch.tracked_buffer_bytes();
    let expected_peak = tracked_bytes + bb + partition_out_est(bb_total, n, n, in_w, out_w);
    let res = ok_pool.register_reservation(0);
    let mut sink = CollectBatchSink::new();
    let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
    let sctx = SpillCtx {
        schema: &schema,
        in_w,
        out_w,
        spec: &spec,
        cmp_mode: CmpMode::Sql3vl,
        budget: &ok_pool,
        spilled_counter: None,
        cancel: &NeverCancel,
        sink: &locked_sink,
    };
    let mut sc = BucketScratch::default();
    sctx.eval_checked(batch, res, 0x1234, 0, false, None, &mut sc)
        .unwrap();
    let rns: Vec<i64> = sink
        .batches()
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(|r| match b.columns[2].slice_row_scalar(r) {
                ScalarValue::Int64(v) => v,
                other => panic!("expected Int64 row_number, got {other:?}"),
            })
        })
        .collect();
    assert_eq!(rns, (1..=n as i64).collect::<Vec<_>>());
    assert!(ok_pool.peak() >= expected_peak);
    assert_eq!(ok_pool.used(), 0);
}

#[test]
fn window_heavy_hitter_and_materialized_into_budgeted_spool_no_double_count() {
    use super::partition::{
        BucketScratch, eval_heavy_hitter_bucket_into_sink, eval_materialized_bucket_into_sink,
        group_bucket_rows,
    };
    use super::spill::partition_out_est;
    use crate::engine::budget::{BudgetPool, estimate_batch_untracked_bytes};
    use crate::engine::pipeline::{BatchSpool, LockedSeqSink, SpoolBatchSink};
    use crate::host::SyncLock;
    use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};
    use core::sync::atomic::AtomicU64;

    let seed = 0x517c_c1b7_2722_0a95u64;
    let n_per_group = if cfg!(miri) { 16usize } else { 2_048usize };
    let str_len = if cfg!(miri) { 4 * 1024usize } else { 256usize };
    let (in_row_w, out_row_w) = (32usize, 40usize);

    let make_wide_batch = |keys: &[i64]| {
        let n = keys.len();
        let mut arena = Vec::with_capacity(n * str_len);
        let mut views = Vec::with_capacity(n);
        let mut ords = Vec::with_capacity(n);
        for i in 0..n {
            let off = arena.len() as u32;
            arena.extend(core::iter::repeat_n(
                b'a'.wrapping_add((i % 26) as u8),
                str_len,
            ));
            views.push(StringView::new_outline(&arena[off as usize..], 0, off));
            ords.push((n - i) as i64);
        }
        VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys.to_vec())),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                    },
                ),
            ],
            n,
            0,
        )
    };
    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber],
    );

    // 1a. Multi-batch single-group heavy hitter into budgeted SpoolBatchSink (no spill backend):
    //     4 output batches with budget `< 2 * out_est`, proving `out_guard` releases per batch
    //     before `BatchSpool::push` reserves each chunk.
    {
        let n = if cfg!(miri) { 64usize } else { 8_192usize };
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![7i64; n])),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..n as i64).rev().collect()),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..n as i64).map(|i| i * 3).collect()),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..n as i64).map(|i| i * 5).collect()),
                ),
            ],
            n,
            0,
        );
        let (f_in_w, f_out_w) = (32usize, 40usize);
        let in_bytes = estimate_batch_untracked_bytes(&batch);
        let out_est = in_bytes
            .max(n * f_in_w)
            .saturating_add(n * (f_out_w - f_in_w));
        let headroom = if cfg!(miri) { 1024 } else { 64 * 1024 };
        let limit = out_est + headroom;
        assert!(
            out_est * 2 > limit,
            "single-group multi-batch double-count must exceed limit"
        );
        let budget = BudgetPool::new(limit, None);
        let out_guard = Some(budget.reserve(out_est).unwrap());
        let spilled = AtomicU64::new(0);
        let mut sink = SpoolBatchSink(
            BatchSpool::new(Vec::new(), budget.register_reservation(0)),
            &spilled,
        );
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        eval_heavy_hitter_bucket_into_sink(
            batch,
            None,
            &spec,
            CmpMode::Sql3vl,
            seed,
            f_in_w,
            f_out_w,
            out_guard,
            &InlineExecutor,
            &NeverCancel,
            &locked_sink,
        )
        .unwrap();
        assert!(budget.peak() <= limit);
        let _ = locked_sink.into_inner();
        let out = sink.0.materialize_batches().unwrap();
        if !cfg!(miri) {
            assert_eq!(out.len(), 4);
        }
        let rns: Vec<i64> = out
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| match b.columns[4].slice_row_scalar(r) {
                    ScalarValue::Int64(v) => v,
                    other => panic!("expected Int64 row_number, got {other:?}"),
                })
            })
            .collect();
        assert_eq!(rns, (1..=n as i64).collect::<Vec<_>>());
        drop(out);
        drop(sink);
        assert_eq!(budget.used(), 0);
    }

    // 1b. Single-group wide-string heavy hitter into budgeted SpoolBatchSink (`< 2 * out_est`).
    {
        let n = n_per_group;
        let batch = make_wide_batch(&vec![7i64; n]);
        let in_bytes = estimate_batch_untracked_bytes(&batch);
        let out_est = in_bytes
            .max(n * in_row_w)
            .saturating_add(n * (out_row_w - in_row_w));
        let limit = out_est + 64 * 1024;
        assert!(
            out_est * 2 > limit,
            "single-group wide-string double-count must exceed limit"
        );
        let budget = BudgetPool::new(limit, None);
        let out_guard = Some(budget.reserve(out_est).unwrap());
        let spilled = AtomicU64::new(0);
        let mut sink = SpoolBatchSink(
            BatchSpool::new(Vec::new(), budget.register_reservation(0)),
            &spilled,
        );
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        eval_heavy_hitter_bucket_into_sink(
            batch,
            None,
            &spec,
            CmpMode::Sql3vl,
            seed,
            in_row_w,
            out_row_w,
            out_guard,
            &InlineExecutor,
            &NeverCancel,
            &locked_sink,
        )
        .unwrap();
        assert!(budget.peak() <= limit);
        let _ = locked_sink.into_inner();
        let out = sink.0.materialize_batches().unwrap();
        let rns: Vec<i64> = out
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| match b.columns[3].slice_row_scalar(r) {
                    ScalarValue::Int64(v) => v,
                    other => panic!("expected Int64 row_number, got {other:?}"),
                })
            })
            .collect();
        assert_eq!(rns, (1..=n as i64).collect::<Vec<_>>());
        drop(out);
        drop(sink);
        assert_eq!(budget.used(), 0);
    }

    // 2. Multi-group heavy hitter with wide strings and active `reload_res` into budgeted
    //    SpoolBatchSink: budget fits `in_bytes + out_est + 64 KiB` (< in_bytes + 1.5 * out_est),
    //    proving per-batch proportional wide-string release before handing ownership to sink.
    {
        let mut keys = Vec::with_capacity(n_per_group * 2);
        keys.extend(core::iter::repeat_n(1i64, n_per_group));
        keys.extend(core::iter::repeat_n(2i64, n_per_group));
        let n = keys.len();
        let batch = make_wide_batch(&keys);
        let in_bytes = estimate_batch_untracked_bytes(&batch);
        let out_est = in_bytes
            .max(n * in_row_w)
            .saturating_add(n * (out_row_w - in_row_w));
        let limit = in_bytes + out_est + 64 * 1024;
        assert!(
            in_bytes + out_est + out_est / 2 > limit,
            "multi-group double-count must exceed limit"
        );
        let budget = BudgetPool::new(limit, None);
        let reload_res = Some(budget.reserve(in_bytes).unwrap());
        let out_guard = Some(budget.reserve(out_est).unwrap());
        let spilled = AtomicU64::new(0);
        let mut sink = SpoolBatchSink(
            BatchSpool::new(Vec::new(), budget.register_reservation(0)),
            &spilled,
        );
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        eval_heavy_hitter_bucket_into_sink(
            batch,
            reload_res,
            &spec,
            CmpMode::Sql3vl,
            seed,
            in_row_w,
            out_row_w,
            out_guard,
            &InlineExecutor,
            &NeverCancel,
            &locked_sink,
        )
        .unwrap();
        assert!(budget.peak() <= limit);
        let _ = locked_sink.into_inner();
        let out = sink.0.materialize_batches().unwrap();
        let mut pairs: Vec<(i64, i64)> = out
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| {
                    let ScalarValue::Int64(k) = b.columns[0].slice_row_scalar(r) else {
                        panic!("key");
                    };
                    let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                        panic!("rn");
                    };
                    (k, rn)
                })
            })
            .collect();
        pairs.sort_unstable();
        let mut want = Vec::with_capacity(n);
        for k in [1i64, 2i64] {
            for rn in 1..=n_per_group as i64 {
                want.push((k, rn));
            }
        }
        assert_eq!(pairs, want);
        drop(out);
        drop(sink);
        assert_eq!(budget.used(), 0);
    }

    // 3. `eval_materialized_bucket_into_sink` (multi-group) into budgeted SpoolBatchSink:
    //    budget fits `bb + out_est + 64 KiB` (< bb + out_est + group_out_est).
    {
        let mut keys = Vec::with_capacity(n_per_group * 2);
        keys.extend(core::iter::repeat_n(1i64, n_per_group));
        keys.extend(core::iter::repeat_n(2i64, n_per_group));
        let n = keys.len();
        let batch = make_wide_batch(&keys);
        let bb = estimate_batch_untracked_bytes(&batch);
        let out_est = partition_out_est(bb, n, n, in_row_w, out_row_w);
        let group_est = partition_out_est(bb, n_per_group, n, in_row_w, out_row_w);
        let limit = bb + out_est + 64 * 1024;
        assert!(
            bb + out_est + group_est > limit,
            "materialized multi-group double-count must exceed limit"
        );
        let budget = BudgetPool::new(limit, None);
        let mut res = budget.register_reservation(0);
        res.set_usage(bb).unwrap();
        let spilled = AtomicU64::new(0);
        let mut sink = SpoolBatchSink(
            BatchSpool::new(Vec::new(), budget.register_reservation(0)),
            &spilled,
        );
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let mut sc = BucketScratch::default();
        let single = group_bucket_rows(&batch, &spec, seed, &mut sc);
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
            &locked_sink,
        )
        .unwrap();
        assert_eq!(res.used(), 0);
        assert_eq!(res.reserved(), 0);
        assert!(budget.peak() <= limit);
        let _ = locked_sink.into_inner();
        drop(res);
        let out_rows: usize = sink
            .0
            .materialize_batches()
            .unwrap()
            .iter()
            .map(VectorBatch::len)
            .sum();
        assert_eq!(out_rows, n);
        drop(sink);
        assert_eq!(budget.used(), 0);
    }

    // 4. `eval_materialized_bucket_into_sink` single-group path with multi-batch output into
    //    budgeted `SpoolBatchSink`: budget fits `bb + out_est + headroom` (`< 2 * out_est`),
    //    proving `bucket_batch` drop + per-batch guard release prevent double-counting against
    //    `BatchSpool::push`.
    {
        let n = if cfg!(miri) { 64usize } else { 6_144usize };
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42i64; n])),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..n as i64).rev().collect()),
                ),
            ],
            n,
            0,
        );
        let multi_op_spec = WindowSpec::new(
            vec![0],
            vec![SortKey::asc(1)],
            WindowFrame {
                kind: FrameKind::Rows,
                start: FrameBound::UnboundedPreceding,
                end: FrameBound::CurrentRow,
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::RowNumber, WindowOp::Sum(1), WindowOp::Min(1)],
        );
        // Input: 2 × i64 (16 B/row); Output: 2 × i64 + RowNumber(i64) + Sum(i128) + Min(i64) = 48 B/row.
        let (sg_in_w, sg_out_w) = (16usize, 48usize);
        let bb = estimate_batch_untracked_bytes(&batch);
        let out_est = partition_out_est(bb, n, n, sg_in_w, sg_out_w);
        let headroom = if cfg!(miri) { 512 } else { 32 * 1024 };
        let limit = bb + out_est + headroom;
        assert!(
            out_est * 2 > limit,
            "single-group multi-batch double-count ({}) must exceed limit ({limit})",
            out_est * 2
        );
        let budget = BudgetPool::new(limit, None);
        let mut res = budget.register_reservation(0);
        res.set_usage(bb).unwrap();
        let spilled = AtomicU64::new(0);
        let mut sink = SpoolBatchSink(
            BatchSpool::new(Vec::new(), budget.register_reservation(0)),
            &spilled,
        );
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let mut sc = BucketScratch::default();
        let single = group_bucket_rows(&batch, &multi_op_spec, seed, &mut sc);
        assert!(single);
        eval_materialized_bucket_into_sink(
            batch,
            single,
            &multi_op_spec,
            CmpMode::Sql3vl,
            sg_in_w,
            sg_out_w,
            Some((&mut res, bb)),
            &NeverCancel,
            None,
            &mut sc,
            &locked_sink,
        )
        .unwrap();
        assert!(budget.peak() <= limit);
        let _ = locked_sink.into_inner();
        drop(res);
        let out = sink.0.materialize_batches().unwrap();
        if !cfg!(miri) {
            assert_eq!(out.len(), 3);
        }
        let mut got = Vec::with_capacity(n);
        for b in &out {
            for r in 0..b.len() {
                let ScalarValue::Int64(rn) = b.columns[2].slice_row_scalar(r) else {
                    panic!("expected Int64 row_number");
                };
                let ScalarValue::Int128(sum) = b.columns[3].slice_row_scalar(r) else {
                    panic!("expected Int128 sum");
                };
                let ScalarValue::Int64(min_v) = b.columns[4].slice_row_scalar(r) else {
                    panic!("expected Int64 min");
                };
                got.push((rn, sum, min_v));
            }
        }
        assert_eq!(got.len(), n);
        for (i, &(rn, sum, min_v)) in got.iter().enumerate() {
            let v = i as i64;
            let expected_sum = i128::from(v) * i128::from(v + 1) / 2;
            assert_eq!((rn, sum, min_v), ((i + 1) as i64, expected_sum, 0));
        }
        drop(out);
        drop(sink);
        assert_eq!(budget.used(), 0);
    }
}

#[test]
fn window_wave1_single_direct_atomic_transfer_and_repart_accounting() {
    use super::partition::{BucketScratch, WindowPartitionCollector};
    use super::spill::{SpillCtx, partition_out_est};
    use crate::engine::budget::{BudgetPool, estimate_batch_untracked_bytes};
    use crate::engine::pipeline::{CollectBatchSink, LockedSeqSink};
    use crate::host::{MemSpillIo, SpillIo, SyncLock};
    use crate::model::columnar::hash::hash_i64;
    use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};
    use alloc::sync::Arc;
    use core::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

    let seed = 0x517c_c1b7_2722_0a95u64;
    let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber],
    );

    let make_wide_rows = |rows: &[(i64, i64)], str_len: usize| {
        let mut arena = Vec::with_capacity(rows.len() * str_len);
        let mut views = Vec::with_capacity(rows.len());
        let mut keys = Vec::with_capacity(rows.len());
        let mut ords = Vec::with_capacity(rows.len());
        for (i, &(k, o)) in rows.iter().enumerate() {
            let off = arena.len() as u32;
            arena.extend(core::iter::repeat_n(
                b'a'.wrapping_add((i % 26) as u8),
                str_len,
            ));
            views.push(StringView::new_outline(&arena[off as usize..], 0, off));
            keys.push(k);
            ords.push(o);
        }
        VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                    },
                ),
            ],
            rows.len(),
            0,
        )
    };

    // 1. Wave 1 `single_direct` tight budget with non-chunk-aligned staged bytes:
    //    Verifies `res.shrink_to_fit()` releases coarse-chunk slack on `input_reservations` and
    //    `transfer_to` hands off `single_direct` bucket bytes without spurious OOM.
    {
        let k0 = 0i64;
        let b0 = (hash_i64(k0, seed) >> 56) as usize;
        let k1 = (1i64..100_000)
            .find(|&k| (hash_i64(k, seed) >> 56) as usize != b0)
            .expect("distinct bucket key");
        let n0 = if cfg!(miri) { 32usize } else { 1_024usize };
        let n1 = if cfg!(miri) { 16usize } else { 512usize };
        let str_len = 200usize;
        let mut rows = Vec::with_capacity(n0 + n1);
        for i in 0..n0 {
            rows.push((k0, (n0 - i) as i64));
        }
        for i in 0..n1 {
            rows.push((k1, (n1 - i) as i64));
        }
        let batch = make_wide_rows(&rows, str_len);
        // Each row stages `32 + str_len` bytes (`in_row_w = 32`, `out_row_w = 40`).
        let row_bytes = 32 + str_len;
        let b0_bytes = n0 * row_bytes;
        let b1_bytes = n1 * row_bytes;
        let total_staged = b0_bytes + b1_bytes;
        let max_out_est = partition_out_est(b0_bytes, n0, n0, 32, 40);
        // Headroom (4 KiB) is intentionally smaller than the leftover coarse-chunk slack on
        // `total_staged` (36 KiB for non-miri) so unshrunk slack would OOM.
        let headroom = if cfg!(miri) { 1024 } else { 4 * 1024 };
        let limit = total_staged + max_out_est + headroom;
        let budget = BudgetPool::new(limit, None);
        let mut col = WindowPartitionCollector::new(
            &schema,
            &[0],
            seed,
            budget.register_default_reservation(),
        );
        col.push_batch(&batch, None).unwrap();
        let mut sink = CollectBatchSink::new();
        super::partition::eval_window_partitioned_into_sink(
            vec![col],
            &spec,
            CmpMode::Sql3vl,
            Some(&budget),
            None,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        assert!(budget.peak() <= limit);
        assert_eq!(budget.used(), 0);
        let mut got: Vec<(i64, i64)> = sink
            .batches()
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| {
                    let ScalarValue::Int64(k) = b.columns[0].slice_row_scalar(r) else {
                        panic!("key");
                    };
                    let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                        panic!("rn");
                    };
                    (k, rn)
                })
            })
            .collect();
        got.sort_unstable();
        let mut want: Vec<(i64, i64)> = (1..=n0 as i64)
            .map(|rn| (k0, rn))
            .chain((1..=n1 as i64).map(|rn| (k1, rn)))
            .collect();
        want.sort_unstable();
        assert_eq!(got, want);
    }

    // 2. `SpillCtx::eval_checked` keeps `res` alive while re-partitioning `batch` into `st`,
    //    spilling cleanly without exceeding `budget.limit()` and freeing all memory/spill bytes.
    {
        let n_per = if cfg!(miri) { 16usize } else { 256usize };
        let str_len = 256usize;
        let mut rows = Vec::with_capacity(n_per * 2);
        for i in 0..n_per {
            rows.push((10i64, (n_per - i) as i64));
            rows.push((20i64, (n_per - i) as i64));
        }
        let batch = make_wide_rows(&rows, str_len);
        let bb = estimate_batch_untracked_bytes(&batch);
        let half_out = partition_out_est(bb, n_per, n_per * 2, 32, 40);
        // Fits live `batch` (`bb`) and each re-partitioned single-key sub-bucket (`half + half_out`),
        // but NOT `bb + half_out`, forcing `eval_checked` down the re-partitioning branch while
        // `res` stays held until `drop(batch)`.
        let limit = bb + half_out / 2;
        assert!(bb + half_out > limit);
        let spill = Arc::new(MemSpillIo::new(16 << 20));
        let budget = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
        let spilled = AtomicU64::new(0);
        let mut res = budget.register_reservation(0);
        res.set_usage(bb).unwrap();
        let mut sink = CollectBatchSink::new();
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let sctx = SpillCtx {
            schema: &schema,
            in_w: 32,
            out_w: 40,
            spec: &spec,
            cmp_mode: CmpMode::Sql3vl,
            budget: &budget,
            spilled_counter: Some(&spilled),
            cancel: &NeverCancel,
            sink: &locked_sink,
        };
        let mut sc = BucketScratch::default();
        sctx.eval_checked(batch, res, seed, 0, true, None, &mut sc)
            .unwrap();
        assert!(spilled.load(AtomicOrdering::Relaxed) > 0);
        assert!(budget.peak() <= limit);
        assert_eq!(budget.used(), 0);
        assert_eq!(spill.spill_bytes(), 0);
        let out_rows: usize = sink.batches().iter().map(VectorBatch::len).sum();
        assert_eq!(out_rows, n_per * 2);
    }

    // 3. Direct `SpillCtx::eval_batches(..., Some(held_res), ...)`:
    //    exercises upfront `held_res.shrink_to_fit()`, per-batch `transfer_to` / `release`, and
    //    post-feed `drop(held_res)` across multiple batches.
    {
        // 3a. Tight spillable budget (`limit < total_bytes + 2 * batch_bytes`) where
        //     `batch_bytes < 2 * chunk_size` so upfront `shrink_to_fit` + per-batch `transfer_to`
        //     / `release` are required while feeding batches.
        let num_batches = 4usize;
        let rows_per_key_per_batch = if cfg!(miri) { 4usize } else { 32usize };
        let keys = [10i64, 20, 30, 40];
        let str_len = 256usize;
        let mut batches = Vec::with_capacity(num_batches);
        for bi in 0..num_batches {
            let mut rows = Vec::with_capacity(keys.len() * rows_per_key_per_batch);
            for &k in &keys {
                for r in 0..rows_per_key_per_batch {
                    let ord = (bi * rows_per_key_per_batch + r) as i64;
                    rows.push((k, ord));
                }
            }
            batches.push(make_wide_rows(&rows, str_len));
        }
        let batch_bytes = estimate_batch_untracked_bytes(&batches[0]);
        let total_bytes: usize = batches.iter().map(estimate_batch_untracked_bytes).sum();
        let total_rows: usize = batches.iter().map(VectorBatch::len).sum();
        let headroom = if cfg!(miri) { 4 * 1024 } else { 16 * 1024 };
        let limit = total_bytes + batch_bytes + headroom;
        assert!(
            total_bytes + 2 * batch_bytes > limit,
            "holding two extra batches without per-batch release must exceed limit"
        );
        let chunk_size = (limit / 8).clamp(1024, 64 * 1024);
        assert!(
            batch_bytes < chunk_size * 2,
            "batch_bytes ({batch_bytes}) must be < 2 * chunk_size ({}) so shrink_to_fit is exercised",
            chunk_size * 2
        );

        let spill = Arc::new(MemSpillIo::new(16 << 20));
        let budget = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
        let spilled = AtomicU64::new(0);
        let mut held_res = budget.register_reservation(0);
        held_res.set_usage(total_bytes).unwrap();
        assert!(
            held_res.reserved() > held_res.used(),
            "held_res should start with coarse-chunk slack"
        );

        let mut sink = CollectBatchSink::new();
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let sctx = SpillCtx {
            schema: &schema,
            in_w: 32,
            out_w: 40,
            spec: &spec,
            cmp_mode: CmpMode::Sql3vl,
            budget: &budget,
            spilled_counter: Some(&spilled),
            cancel: &NeverCancel,
            sink: &locked_sink,
        };
        let mut sc = BucketScratch::default();
        sctx.eval_batches(
            batches.clone(),
            Some(held_res),
            total_rows,
            seed,
            0,
            true,
            None,
            &mut sc,
        )
        .unwrap();
        assert!(budget.peak() <= limit);
        assert_eq!(budget.used(), 0);
        assert_eq!(spill.spill_bytes(), 0);
        let mut got: Vec<(i64, i64, i64)> = sink
            .batches()
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| {
                    let ScalarValue::Int64(k) = b.columns[0].slice_row_scalar(r) else {
                        panic!("key");
                    };
                    let ScalarValue::Int64(ord) = b.columns[1].slice_row_scalar(r) else {
                        panic!("ord");
                    };
                    let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                        panic!("rn");
                    };
                    (k, ord, rn)
                })
            })
            .collect();
        got.sort_unstable();
        let per_key = num_batches * rows_per_key_per_batch;
        let mut want = Vec::with_capacity(total_rows);
        for &k in &keys {
            for i in 0..per_key {
                want.push((k, i as i64, (i + 1) as i64));
            }
        }
        want.sort_unstable();
        assert_eq!(got, want);

        // 3b. No-spill tight budget (`limit < 3 * total_bytes`) with over-estimated `held_res`:
        //     proves per-batch `transfer_to` + post-feed `drop(held_res)` release any remaining
        //     over-estimated balance before `concat_to_owned_batch` and `eval_checked`.
        let extra = if cfg!(miri) { 512usize } else { 2048usize };
        let no_spill_headroom = if cfg!(miri) { 2048usize } else { 16 * 1024 };
        let no_spill_limit = 2 * total_bytes + (total_bytes / 4) + no_spill_headroom;
        assert!(3 * total_bytes > no_spill_limit);
        let no_spill_budget = BudgetPool::new(no_spill_limit, None);
        let mut held_over = no_spill_budget.register_reservation(0);
        held_over.set_usage(total_bytes + extra).unwrap();
        let mut sink2 = CollectBatchSink::new();
        let locked_sink2 = SyncLock::new(LockedSeqSink::new(&mut sink2));
        let sctx2 = SpillCtx {
            schema: &schema,
            in_w: 32,
            out_w: 40,
            spec: &spec,
            cmp_mode: CmpMode::Sql3vl,
            budget: &no_spill_budget,
            spilled_counter: None,
            cancel: &NeverCancel,
            sink: &locked_sink2,
        };
        let mut sc2 = BucketScratch::default();
        sctx2
            .eval_batches(
                batches,
                Some(held_over),
                total_rows,
                seed,
                0,
                false,
                None,
                &mut sc2,
            )
            .unwrap();
        assert!(no_spill_budget.peak() <= no_spill_limit);
        assert_eq!(no_spill_budget.used(), 0);
        let out_rows2: usize = sink2.batches().iter().map(VectorBatch::len).sum();
        assert_eq!(out_rows2, total_rows);
    }
}

#[cfg(feature = "std")]
#[test]
fn window_wave1_single_direct_concurrent_contention_and_wave3_tight_budget() {
    use super::partition::WindowPartitionCollector;
    use super::spill::partition_out_est;
    use crate::engine::budget::BudgetPool;
    use crate::engine::pipeline::{BatchSpool, CollectBatchSink, SpoolBatchSink};
    use crate::host::{Executor, SyncLock, ThreadPoolExecutor};
    use crate::model::columnar::hash::hash_i64;
    use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};
    use core::sync::atomic::{AtomicBool, AtomicU64, Ordering as AtomicOrdering};

    let seed = 0x517c_c1b7_2722_0a95u64;
    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber],
    );

    // 1. Wave 1 `single_direct` atomic transfer under concurrent `BudgetPool` contention:
    //    A competing worker probes for `out_est + 16 KiB`, which is larger than free headroom
    //    while `bucket_batch` stays accounted (`transfer_to`), so it can only steal if the
    //    bucket were transiently released before `eval_checked`.
    {
        let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
        let n = if cfg!(miri) { 64usize } else { 1_024usize };
        let str_len = 200usize;
        let row_bytes = 32 + str_len;
        let bb = n * row_bytes;
        let out_est = partition_out_est(bb, n, n, 32, 40);
        let limit = bb + out_est + 4 * 1024;
        let probe_bytes = out_est + 16 * 1024;
        assert!(limit - bb < probe_bytes);
        assert!(limit >= probe_bytes);

        let mut arena = Vec::with_capacity(n * str_len);
        let mut views = Vec::with_capacity(n);
        for _ in 0..n {
            let off = arena.len() as u32;
            arena.extend(core::iter::repeat_n(b'k', str_len));
            views.push(StringView::new_outline(&arena[off as usize..], 0, off));
        }
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0i64; n])),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..n as i64).rev().collect()),
                ),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                    },
                ),
            ],
            n,
            0,
        );

        let exec_race = ThreadPoolExecutor::new(2);
        let rounds = if cfg!(miri) { 2usize } else { 8usize };
        for _ in 0..rounds {
            let budget = BudgetPool::new(limit, None);
            let mut col = WindowPartitionCollector::new(
                &schema,
                &[0],
                seed,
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
                    let r = super::partition::eval_window_partitioned_into_sink(
                        vec![col],
                        &spec,
                        CmpMode::Sql3vl,
                        Some(&budget),
                        None,
                        &InlineExecutor,
                        &NeverCancel,
                        &mut sink,
                    )
                    .map(|()| sink.batches().iter().map(VectorBatch::len).sum());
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
            assert_eq!(budget.used(), 0);
            assert_eq!(total_out, n);
        }
    }

    // 2. Wave 1 `single_direct` siblings + Wave 3 `heavy_bucket` into budgeted `SpoolBatchSink`
    //    under tight exact-threshold budget (`limit = 2 * (in_est + out_est)`).
    if !cfg!(miri) {
        let schema = [LogicalType::Int64, LogicalType::Int64];
        let heavy_n = SINGLE_PART_PAR_MIN_ROWS;
        let b0 = (hash_i64(0, seed) >> 56) as usize;
        let mut sibling_keys = Vec::with_capacity(4);
        let mut used_buckets = vec![b0];
        for k in 1i64..100_000 {
            let b = (hash_i64(k, seed) >> 56) as usize;
            if !used_buckets.contains(&b) {
                used_buckets.push(b);
                sibling_keys.push(k);
                if sibling_keys.len() == 4 {
                    break;
                }
            }
        }
        let sib_n = 512usize;
        let total = heavy_n + sibling_keys.len() * sib_n;
        let mut pkeys = Vec::with_capacity(total);
        let mut ords = Vec::with_capacity(total);
        for i in 0..heavy_n {
            pkeys.push(0i64);
            ords.push((heavy_n - i) as i64);
        }
        for &sk in &sibling_keys {
            for i in 0..sib_n {
                pkeys.push(sk);
                ords.push((sib_n - i) as i64);
            }
        }
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(pkeys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
            ],
            total,
            0,
        );

        let hb_in_est = heavy_n * 16;
        let hb_out_est = heavy_n * 24;
        let limit = 2 * (hb_in_est + hb_out_est);
        let budget = BudgetPool::new(limit, None);
        let mut col = WindowPartitionCollector::new(
            &schema,
            &[0],
            seed,
            budget.register_default_reservation(),
        );
        col.push_batch(&batch, None).unwrap();

        let exec = ThreadPoolExecutor::new(2);
        let spilled = AtomicU64::new(0);
        let mut sink = SpoolBatchSink(
            BatchSpool::new(Vec::new(), budget.register_reservation(0)),
            &spilled,
        );
        super::partition::eval_window_partitioned_into_sink(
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
        let total_out: usize = out.iter().map(VectorBatch::len).sum();
        assert_eq!(total_out, total);
        drop(out);
        drop(sink);
        assert_eq!(budget.used(), 0);
    }
}

#[test]
fn window_eval_batches_mem_atomic_transfer_avoids_double_charge() {
    use super::partition::BucketScratch;
    use super::spill::SpillCtx;
    use crate::engine::budget::{BudgetPool, estimate_batch_untracked_bytes};
    use crate::engine::pipeline::{CollectBatchSink, LockedSeqSink};
    use crate::host::SyncLock;
    use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};

    let seed = 0x517c_c1b7_2722_0a95u64;
    let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber],
    );

    // 32 rows across 4 distinct keys with 3,168 B strings -> exact 100 KiB batch
    // (32 * (8 + 8 + 16 + 3168) = 102,400 B), while each 8-row group's output is ~25 KiB.
    let keys = [10i64, 20, 30, 40];
    let per_key = 8usize;
    let total_rows = keys.len() * per_key;
    let str_len = 3_168usize;
    let mut pkeys = Vec::with_capacity(total_rows);
    let mut ords = Vec::with_capacity(total_rows);
    let mut arena = Vec::with_capacity(total_rows * str_len);
    let mut views = Vec::with_capacity(total_rows);
    for &k in &keys {
        for r in 0..per_key {
            pkeys.push(k);
            ords.push((per_key - r) as i64);
            let off = arena.len() as u32;
            arena.extend(core::iter::repeat_n(b'a' + (r as u8), str_len));
            views.push(StringView::new_outline(&arena[off as usize..], 0, off));
        }
    }
    let b0 = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(pkeys)),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views,
                    buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                },
            ),
        ],
        total_rows,
        0,
    );
    let bb = estimate_batch_untracked_bytes(&b0);
    let limit = 150 * 1024usize;
    assert_eq!(bb, 100 * 1024);
    assert!(bb < limit && bb * 2 > limit);

    // Exact held_res (~100 KiB) under 150 KiB budget with spill_io = None: atomic transfer_to
    // moves b0 into Mode::Mem without double-charging and succeeds instead of spurious OOM.
    for extra in [0usize, 4096usize] {
        let budget = BudgetPool::new(limit, None);
        let mut held_res = budget.register_reservation(0);
        held_res.set_usage(bb + extra).unwrap();
        let mut sink = CollectBatchSink::new();
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let sctx = SpillCtx {
            schema: &schema,
            in_w: 32,
            out_w: 40,
            spec: &spec,
            cmp_mode: CmpMode::Sql3vl,
            budget: &budget,
            spilled_counter: None,
            cancel: &NeverCancel,
            sink: &locked_sink,
        };
        let mut sc = BucketScratch::default();
        sctx.eval_batches(
            vec![b0.clone()],
            Some(held_res),
            total_rows,
            seed,
            0,
            false,
            None,
            &mut sc,
        )
        .unwrap();
        assert!(budget.peak() <= limit);
        assert_eq!(budget.used(), 0);

        let mut got: Vec<(i64, i64, i64)> = sink
            .batches()
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| {
                    let ScalarValue::Int64(k) = b.columns[0].slice_row_scalar(r) else {
                        panic!("key");
                    };
                    let ScalarValue::Int64(ord) = b.columns[1].slice_row_scalar(r) else {
                        panic!("ord");
                    };
                    let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                        panic!("rn");
                    };
                    (k, ord, rn)
                })
            })
            .collect();
        got.sort_unstable();
        let mut want = Vec::with_capacity(total_rows);
        for &k in &keys {
            for r in 1..=per_key as i64 {
                want.push((k, r, r));
            }
        }
        want.sort_unstable();
        assert_eq!(got, want);
    }
}

#[test]
fn window_eval_checked_repart_multi_batch_size_stays_bounded() {
    if cfg!(miri) {
        return;
    }
    use super::partition::BucketScratch;
    use super::spill::{SpillCtx, partition_out_est};
    use crate::engine::budget::{BudgetPool, estimate_batch_untracked_bytes};
    use crate::engine::pipeline::{CollectBatchSink, LockedSeqSink};
    use crate::host::{IoError, MemSpillIo, SpillFile, SpillIo, SyncLock};
    use crate::model::columnar::hash::hash_i64;
    use crate::model::columnar::{BATCH_SIZE, BufferBacking, BufferBackingList, StringView};
    use alloc::boxed::Box;
    use alloc::sync::Arc;
    use core::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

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
            let cnt = self.counter.load(AtomicOrdering::Relaxed);
            let end = offset.saturating_add(data.len() as u64);
            self.tracker.with(|t| {
                if t.flushes == 0 || cnt != t.last_counter {
                    t.flushes += 1;
                    t.last_counter = cnt;
                    t.cur_start = offset;
                }
                let span = end.saturating_sub(t.cur_start);
                if span > t.max_flush_bytes {
                    t.max_flush_bytes = span;
                }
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

    let seed = 0x517c_c1b7_2722_0a95u64;
    let sub_seed = seed
        .wrapping_mul(0x9e37_79b9_7f4a_7c15)
        .wrapping_add(0xbf58_476d_1ce4_e5b9);
    // Pick 4 keys that land in 4 distinct `REPART_BUCKETS = 16` sub-buckets at depth 0.
    let mut keys = Vec::with_capacity(4);
    let mut seen_b = Vec::with_capacity(4);
    for k in 1i64..10_000 {
        let b = (hash_i64(k, sub_seed) >> 60) as usize;
        if !seen_b.contains(&b) {
            seen_b.push(b);
            keys.push(k);
            if keys.len() == 4 {
                break;
            }
        }
    }
    assert_eq!(keys.len(), 4);

    // 6 * BATCH_SIZE = 12,288 rows (3,072/key) with 64 B strings -> 96 B/row:
    // total `bb = 1,152 KiB`, single `BATCH_SIZE` slice = `192 KiB`, `max_out_est = 312 KiB`.
    let num_slices = 6usize;
    let total_rows = num_slices * BATCH_SIZE;
    let per_key = total_rows / keys.len();
    let str_len = 64usize;
    let mut pkeys = Vec::with_capacity(total_rows);
    let mut ords = Vec::with_capacity(total_rows);
    let mut arena = Vec::with_capacity(total_rows * str_len);
    let mut views = Vec::with_capacity(total_rows);
    for i in 0..total_rows {
        let k = keys[i % keys.len()];
        let r = i / keys.len();
        pkeys.push(k);
        ords.push((per_key - r) as i64);
        let off = arena.len() as u32;
        arena.extend(core::iter::repeat_n(
            b'a'.wrapping_add((i % 26) as u8),
            str_len,
        ));
        views.push(StringView::new_outline(&arena[off as usize..], 0, off));
    }

    let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![WindowOp::RowNumber],
    );
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(pkeys)),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views,
                    buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                },
            ),
        ],
        total_rows,
        0,
    );
    let bb = estimate_batch_untracked_bytes(&batch);
    let max_out_est = partition_out_est(bb, per_key, total_rows, 32, 40);
    // Headroom (128 KiB) is smaller than BOTH `max_out_est` (312 KiB) and a single `BATCH_SIZE`
    // slice (192 KiB), so `eval_checked` enters repartitioning and flushes every `BATCH_SIZE`
    // slice incrementally instead of buffering the full 1,152 KiB batch in RAM before spilling.
    let limit = bb + 128 * 1024;
    assert!(bb + max_out_est > limit);

    let mem_spill = Arc::new(MemSpillIo::new(32 << 20));
    let spilled = Arc::new(AtomicU64::new(0));
    let tracker = Arc::new(SyncLock::new(FlushTracker::default()));
    let spill_io = Arc::new(TrackingSpillIo {
        inner: Arc::clone(&mem_spill),
        counter: Arc::clone(&spilled),
        tracker: Arc::clone(&tracker),
    });
    let budget = BudgetPool::new(limit, Some(spill_io));
    let mut res = budget.register_reservation(0);
    res.set_usage(bb).unwrap();

    let mut sink = CollectBatchSink::new();
    let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
    let sctx = SpillCtx {
        schema: &schema,
        in_w: 32,
        out_w: 40,
        spec: &spec,
        cmp_mode: CmpMode::Sql3vl,
        budget: &budget,
        spilled_counter: Some(spilled.as_ref()),
        cancel: &NeverCancel,
        sink: &locked_sink,
    };
    let mut sc = BucketScratch::default();
    sctx.eval_checked(batch, res, seed, 0, true, None, &mut sc)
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
    assert_eq!(budget.used(), 0);
    assert_eq!(mem_spill.spill_bytes(), 0);

    let mut got: Vec<(i64, i64, i64)> = sink
        .batches()
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(|r| {
                let ScalarValue::Int64(k) = b.columns[0].slice_row_scalar(r) else {
                    panic!("key");
                };
                let ScalarValue::Int64(ord) = b.columns[1].slice_row_scalar(r) else {
                    panic!("ord");
                };
                let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                    panic!("rn");
                };
                (k, ord, rn)
            })
        })
        .collect();
    got.sort_unstable();
    let mut want = Vec::with_capacity(total_rows);
    for &k in &keys {
        for r in 1..=per_key as i64 {
            want.push((k, r, r));
        }
    }
    want.sort_unstable();
    assert_eq!(got, want);
}

#[cfg(all(feature = "std", not(target_family = "wasm")))]
#[test]
fn window_wave3_heavy_bucket_reserve_oom_falls_back_to_eval_checked() {
    if cfg!(miri) {
        return;
    }
    use super::partition::WindowPartitionCollector;
    use crate::engine::budget::BudgetPool;
    use crate::engine::pipeline::{BatchSink, BatchSpool, SpoolBatchSink};
    use crate::host::{MemSpillIo, SpillIo, ThreadPoolExecutor};
    use crate::model::columnar::hash::hash_i64;
    use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};
    use alloc::sync::Arc;
    use core::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

    let seed = 0x517c_c1b7_2722_0a95u64;
    let b0 = (hash_i64(0, seed) >> 56) as usize;
    // 4 hash-colliding keys in the heavy bucket `b0` so `sctx.eval_checked` evaluates per-group.
    let mut hb_keys = vec![0i64];
    for k in 1i64..100_000 {
        if (hash_i64(k, seed) >> 56) as usize == b0 {
            hb_keys.push(k);
            if hb_keys.len() == 4 {
                break;
            }
        }
    }
    assert_eq!(hb_keys.len(), 4);

    // 8 Wave 1 sibling keys in distinct non-`b0` buckets.
    let mut sib_keys = Vec::with_capacity(8);
    let mut used_buckets = vec![b0];
    for k in 1i64..100_000 {
        let b = (hash_i64(k, seed) >> 56) as usize;
        if !used_buckets.contains(&b) {
            used_buckets.push(b);
            sib_keys.push(k);
            if sib_keys.len() == 8 {
                break;
            }
        }
    }
    assert_eq!(sib_keys.len(), 8);

    let heavy_n = SINGLE_PART_PAR_MIN_ROWS;
    let hb_per_key = heavy_n / hb_keys.len();
    let sib_per_key = 1_024usize;
    let sib_total = sib_keys.len() * sib_per_key;
    let total = heavy_n + sib_total;
    assert!(heavy_n > total / 2);

    let sib_str_len = 160usize;
    let mut pkeys = Vec::with_capacity(total);
    let mut ords = Vec::with_capacity(total);
    let mut arena = Vec::with_capacity(sib_total * sib_str_len);
    let mut views = Vec::with_capacity(total);
    for &k in &hb_keys {
        for r in 0..hb_per_key {
            pkeys.push(k);
            ords.push((hb_per_key - r) as i64);
            views.push(StringView::try_new_inline(b"hb").unwrap());
        }
    }
    for &sk in &sib_keys {
        for r in 0..sib_per_key {
            pkeys.push(sk);
            ords.push((sib_per_key - r) as i64);
            let off = arena.len() as u32;
            arena.extend(core::iter::repeat_n(b'w', sib_str_len));
            views.push(StringView::new_outline(&arena[off as usize..], 0, off));
        }
    }

    let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
    let spec = WindowSpec::new(
        vec![0],
        vec![SortKey::asc(1)],
        WindowFrame {
            kind: FrameKind::Rows,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: crate::ir::FrameExclude::NoOthers,
        },
        vec![
            WindowOp::RowNumber,
            WindowOp::Sum(1),
            WindowOp::Min(1),
            WindowOp::Max(1),
        ],
    );
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(pkeys)),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views,
                    buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                },
            ),
        ],
        total,
        0,
    );

    // `in_row_w = 32`, `out_row_w = 72` (32 + RowNumber:8 + Sum:16 + Min:8 + Max:8).
    // `hb_in_est = 512 KiB`, `hb_out_est = 1,152 KiB`, `limit = 2 * (512 + 1,152) = 3,328 KiB`.
    // Wave 1 fills the shared `SpoolBatchSink` with `8,192 * (72 + 160) = 1,856 KiB` so Wave 3
    // enters with `512 + 1,856 = 2,368 KiB` used, causing `sctx.budget.reserve(1,152 KiB)` to
    // fail (`3,520 > 3,328`) and fall back to `sctx.eval_checked` (4 groups × 288 KiB each).
    let hb_in_est = heavy_n * 32;
    let hb_out_est = heavy_n * 72;
    let limit = 2 * (hb_in_est + hb_out_est);
    let wave1_spool_bytes = sib_total * (72 + sib_str_len);
    assert!(hb_in_est + wave1_spool_bytes + hb_out_est > limit);

    let spill = Arc::new(MemSpillIo::new(32 << 20));
    let budget = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
    let spilled = AtomicU64::new(0);
    let mut col =
        WindowPartitionCollector::new(&schema, &[0], seed, budget.register_default_reservation());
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
                assert!(
                    !self.inner.0.is_spilled(),
                    "Wave 1 must keep SpoolBatchSink resident entering Wave 3"
                );
                assert!(
                    self.budget.used().saturating_add(self.hb_out_est) > self.budget.limit(),
                    "Wave 1 spool ({}) + hb_out_est ({}) must exceed limit ({}) so Wave 3 falls back to eval_checked",
                    self.budget.used(),
                    self.hb_out_est,
                    self.budget.limit()
                );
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
    super::partition::eval_window_partitioned_into_sink(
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

    assert!(sink.wave1_verified);
    assert!(sink.inner.0.is_spilled());
    assert!(budget.peak() <= limit);
    let out = sink.inner.0.materialize_batches().unwrap();
    let mut got: Vec<(i64, i64, i64, i128, i64, i64)> = out
        .iter()
        .flat_map(|b| {
            (0..b.len()).map(|r| {
                let ScalarValue::Int64(k) = b.columns[0].slice_row_scalar(r) else {
                    panic!("key");
                };
                let ScalarValue::Int64(ord) = b.columns[1].slice_row_scalar(r) else {
                    panic!("ord");
                };
                let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                    panic!("rn");
                };
                let ScalarValue::Int128(sum) = b.columns[4].slice_row_scalar(r) else {
                    panic!("sum");
                };
                let ScalarValue::Int64(min_v) = b.columns[5].slice_row_scalar(r) else {
                    panic!("min");
                };
                let ScalarValue::Int64(max_v) = b.columns[6].slice_row_scalar(r) else {
                    panic!("max");
                };
                (k, ord, rn, sum, min_v, max_v)
            })
        })
        .collect();
    got.sort_unstable();
    let mut want = Vec::with_capacity(total);
    for &k in &hb_keys {
        for r in 1..=hb_per_key as i64 {
            let sum = i128::from(r) * i128::from(r + 1) / 2;
            want.push((k, r, r, sum, 1, r));
        }
    }
    for &sk in &sib_keys {
        for r in 1..=sib_per_key as i64 {
            let sum = i128::from(r) * i128::from(r + 1) / 2;
            want.push((sk, r, r, sum, 1, r));
        }
    }
    want.sort_unstable();
    assert_eq!(got, want);
    drop(out);
    drop(sink);
    assert_eq!(budget.used(), 0);
    assert_eq!(spill.spill_bytes(), 0);
}
