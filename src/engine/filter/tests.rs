use super::*;
use crate::ir::BuiltinId;
use crate::model::columnar::{
    BufferBacking, BufferBackingList, DictKeys, StringView, TimeUnit, ValidityBitmap,
    VariantColumn, VariantRef, decode_variant_framed, variant_enc,
};
use alloc::boxed::Box;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

#[test]
fn filter_fast_paths_compaction_and_3vl() {
    let mut batch = VectorBatch::new_with_schema(&[LogicalType::Int64, LogicalType::Float64], 16);
    if let ColumnData::FlatI64(v) = &mut batch.columns[0].data {
        v.extend_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
    }
    if let ColumnData::FlatF64(v) = &mut batch.columns[1].data {
        v.extend_from_slice(&[10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0, 90.0, 100.0]);
    }
    let mut bm = ValidityBitmap::all_valid(10);
    bm.set_null(7);
    batch.columns[1].set_arrow_validity(Some(bm));
    batch.raw_len = 10;

    let mut a = ExprArena::new();
    let (c0, c1) = (a.col(crate::ir::ColId(0)), a.col(crate::ir::ColId(1)));
    let l7 = a.lit_expr(ScalarValue::Int64(7));
    let l75 = a.lit_expr(ScalarValue::Float64(75.0));
    let l9 = a.lit_expr(ScalarValue::Int64(9));
    let ge7 = a.binary(BinaryOp::Ge, c0, l7);
    let gt75 = a.binary(BinaryOp::Gt, c1, l75);
    let eq9 = a.binary(BinaryOp::Eq, c0, l9);
    let or_rhs = a.binary(BinaryOp::Or, gt75, eq9);
    let expr = a.binary(BinaryOp::And, ge7, or_rhs);

    let mut scratch = Vec::new();
    apply_filter_arena(&mut batch, &a, expr, EvalDialect::Sql3vl, &mut scratch).unwrap();
    assert!(batch.sel.is_none());
    assert_eq!(batch.len(), 2);
    assert_eq!(batch.columns[0].slice_row_scalar(0), ScalarValue::Int64(9));
    assert_eq!(batch.columns[0].slice_row_scalar(1), ScalarValue::Int64(10));
}

#[test]
fn filter_general_path_out_of_line_string_view_or_not_cast() {
    use crate::model::columnar::BufferBacking;
    let s0 = b"long_string_alpha_0001";
    let s1 = b"long_string_beta__0002";
    let s2 = b"long_string_gamma_0003";
    let n0 = b"0000000000000042";
    let n1 = b"0000000000000100";
    let n2 = b"0000000000000007";
    let mut arena = Vec::new();
    let mut add = |b: &[u8]| -> StringView {
        let off = arena.len() as u32;
        arena.extend_from_slice(b);
        StringView::new_outline(b, 0, off)
    };
    let col0 = vec![add(s0), add(s1), add(s2)];
    let col1 = vec![add(n0), add(n1), add(n2)];

    let mk_batch = || VectorBatch {
        columns: vec![
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: col0.clone(),
                    buffers: BufferBackingList::One(BufferBacking::from_vec(arena.clone())),
                },
            ),
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: col1.clone(),
                    buffers: BufferBackingList::One(BufferBacking::from_vec(arena.clone())),
                },
            ),
        ],
        sel: None,
        raw_len: 3,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    let mut scratch = Vec::new();
    let mut ea = ExprArena::new();
    let (c0, c1) = (ea.col(crate::ir::ColId(0)), ea.col(crate::ir::ColId(1)));
    let la = ea.lit_expr(ScalarValue::Utf8(alloc::string::String::from(
        "long_string_alpha_0001",
    )));
    let lg = ea.lit_expr(ScalarValue::Utf8(alloc::string::String::from(
        "long_string_gamma_0003",
    )));
    let lb = ea.lit_expr(ScalarValue::Utf8(alloc::string::String::from(
        "long_string_beta__0002",
    )));
    let mut b_or = mk_batch();
    let eq_a = ea.binary(BinaryOp::Eq, c0, la);
    let eq_g = ea.binary(BinaryOp::Eq, c0, lg);
    let expr_or = ea.binary(BinaryOp::Or, eq_a, eq_g);
    apply_filter_arena(&mut b_or, &ea, expr_or, EvalDialect::Sql3vl, &mut scratch).unwrap();
    assert_eq!(b_or.len(), 2);

    let mut b_not = mk_batch();
    let eq_b = ea.binary(BinaryOp::Eq, c0, lb);
    let expr_not = ea.unary(UnaryOp::Not, eq_b);
    apply_filter_arena(&mut b_not, &ea, expr_not, EvalDialect::Sql3vl, &mut scratch).unwrap();
    assert_eq!(b_not.len(), 2);

    let mut b_cast = mk_batch();
    let cast_c1 = ea.cast(c1, LogicalType::Int64);
    let l50 = ea.lit_expr(ScalarValue::Int64(50));
    let expr_cast = ea.binary(BinaryOp::Gt, cast_c1, l50);
    apply_filter_arena(
        &mut b_cast,
        &ea,
        expr_cast,
        EvalDialect::Sql3vl,
        &mut scratch,
    )
    .unwrap();
    assert_eq!(b_cast.len(), 1);
    let phys = b_cast.sel.as_ref().map_or(0, |s| s[0] as usize);
    assert_eq!(
        b_cast.columns[0].slice_row_scalar(phys),
        ScalarValue::Utf8(alloc::string::String::from("long_string_beta__0002"))
    );
}

#[test]
fn eval_binary_const_cmp_and_const_utf8_cast() {
    use crate::model::columnar::BufferBacking;
    let payload = b"binary_payload_longer_than_12_bytes";
    let batch = VectorBatch {
        columns: vec![ColumnVector::new(
            LogicalType::Binary,
            ColumnData::StringView {
                views: vec![
                    StringView::new_outline(payload, 0, 0),
                    StringView::new_inline(b"short"),
                ],
                buffers: BufferBackingList::One(BufferBacking::from_vec(payload.to_vec())),
            },
        )],
        sel: None,
        raw_len: 2,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    let mut a = ExprArena::new();
    let c0 = a.col(crate::ir::ColId(0));
    let lp = a.lit_expr(ScalarValue::Binary(payload.to_vec()));
    let ls = a.lit_expr(ScalarValue::Binary(b"short".to_vec()));
    let eq_r = a.binary(BinaryOp::Eq, c0, lp);
    let eq_l = a.binary(BinaryOp::Eq, ls, c0);
    let cmp_r = eval_expr_arena(&batch, &a, eq_r, EvalDialect::Sql3vl).unwrap();
    assert!(matches!(cmp_r.data, ColumnData::FlatBool(ref v) if v == &[1, 0]));

    let cmp_l = eval_expr_arena(&batch, &a, eq_l, EvalDialect::Sql3vl).unwrap();
    assert!(matches!(cmp_l.data, ColumnData::FlatBool(ref v) if v == &[0, 1]));
}

#[test]
fn sq_is_null_excludes_absent_and_string_builtins_preserve_absent_error() {
    let mut valid = ValidityBitmap::all_valid(3);
    valid.set_null(1);
    valid.set_null(2);
    let mut absent = ValidityBitmap::all_null(3);
    absent.set_valid(2);
    let mut b = VectorBatch {
        columns: vec![ColumnVector::with_validity_and_absent(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![
                    StringView::new_inline(b"AbC"),
                    StringView::EMPTY,
                    StringView::EMPTY,
                ],
                buffers: BufferBackingList::Empty,
            },
            Some(valid),
            Some(Box::new(absent)),
        )],
        sel: None,
        raw_len: 3,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let mut arena = ExprArena::new();
    let c0 = arena.col(crate::ir::ColId(0));
    let is_null = arena.unary(UnaryOp::IsNull, c0);
    let mut b_flt = b.clone();
    let mut scratch = Vec::new();
    apply_filter_arena(&mut b_flt, &arena, is_null, EvalDialect::Sq, &mut scratch).unwrap();
    assert_eq!(b_flt.sel.as_deref(), Some(&[1u32][..]));

    let lower_id = arena.call(BuiltinId::Lower, &[c0]);
    let len_id = arena.call(BuiltinId::StrLen, &[c0]);
    assert!(eval_expr_arena(&b, &arena, lower_id, EvalDialect::Sq).is_err());
    assert!(eval_expr_arena(&b, &arena, len_id, EvalDialect::Sq).is_err());

    let (low_col, low_err) =
        eval_expr_arena_capturing(&b, &arena, lower_id, EvalDialect::Sq).unwrap();
    assert_eq!(low_err.code_at(2), Some(EvalErrorCode::AbsentInStrictOp));
    assert!(low_col.is_absent(2));
    assert!(low_col.is_null(1) && !low_col.is_absent(1));
    assert_eq!(
        low_col.slice_row_scalar(0),
        ScalarValue::Utf8(alloc::string::String::from("abc"))
    );

    let jq_len = eval_expr_arena(&b, &arena, len_id, EvalDialect::Jq2vl).unwrap();
    assert_eq!(jq_len.slice_row_scalar(0), ScalarValue::Int64(3));
    assert!(jq_len.is_absent(2));
    b.raw_len = 3;
}

#[test]
fn coalesce_short_circuits_resolved_rows_and_masks_errors() {
    let mut valid = ValidityBitmap::all_valid(2);
    valid.set_null(1);
    let batch = VectorBatch {
        columns: vec![
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![42, 0]),
                Some(valid),
            ),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0, 2])),
        ],
        sel: None,
        raw_len: 2,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let mut arena = ExprArena::new();
    let c0 = arena.col(crate::ir::ColId(0));
    let c1 = arena.col(crate::ir::ColId(1));
    let ten = arena.lit_expr(ScalarValue::Int64(10));
    let div = arena.binary(BinaryOp::Div, ten, c1);
    let coal = arena.call(BuiltinId::Coalesce, &[c0, div]);

    let out_ff = eval_expr_arena(&batch, &arena, coal, EvalDialect::Sql3vl).unwrap();
    assert_eq!(out_ff.slice_row_scalar(0), ScalarValue::Int64(42));
    assert_eq!(out_ff.slice_row_scalar(1), ScalarValue::Int64(5));

    let (out_cap, err_cap) =
        eval_expr_arena_capturing(&batch, &arena, coal, EvalDialect::Sql3vl).unwrap();
    assert!(!err_cap.any_error());
    assert_eq!(out_cap.slice_row_scalar(0), ScalarValue::Int64(42));
    assert_eq!(out_cap.slice_row_scalar(1), ScalarValue::Int64(5));

    let mut batch_err = batch;
    batch_err.columns[1] = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0, 0]));
    assert!(matches!(
        eval_expr_arena(&batch_err, &arena, coal, EvalDialect::Sql3vl),
        Err(EngineError::DivisionByZero)
    ));
    let (_, err_mask) =
        eval_expr_arena_capturing(&batch_err, &arena, coal, EvalDialect::Sql3vl).unwrap();
    assert_eq!(err_mask.code_at(0), None);
    assert_eq!(err_mask.code_at(1), Some(EvalErrorCode::DivisionByZero));
}

#[test]
fn path_get_handles_constant_dict_struct_variant_chain_and_sq_absent() {
    use crate::model::columnar::{DictKeys, VariantMetadataBuilder};

    let mut mb = VariantMetadataBuilder::new();
    let k_x = mb.intern(b"x");
    let (meta, rm) = mb.finish();
    let (mut v1, mut o1) = (Vec::new(), Vec::new());
    variant_enc::encode_i64(&mut v1, 99);
    variant_enc::encode_object(&mut o1, &[(rm[k_x as usize], v1.as_slice())]);
    let mut framed = Vec::new();
    framed.extend_from_slice(&(meta.len() as u32).to_le_bytes());
    framed.extend_from_slice(&meta);
    framed.extend_from_slice(&o1);

    let var_col = ColumnVector::new(
        LogicalType::Variant,
        ColumnData::Variant(Box::new(VariantColumn::from_parts(
            meta.clone(),
            vec![
                StringView::try_new_inline(&o1)
                    .unwrap_or_else(|| StringView::new_outline(&o1, 0, 0)),
                StringView::try_new_inline(&o1)
                    .unwrap_or_else(|| StringView::new_outline(&o1, 0, 0)),
            ],
            crate::model::columnar::BufferBackingList::One(
                crate::model::columnar::BufferBacking::from_vec(o1.clone()),
            ),
        ))),
    );
    let mut s_valid = ValidityBitmap::all_valid(2);
    s_valid.set_null(1);
    let struct_col = ColumnVector::with_validity(
        LogicalType::Struct(Arc::from(
            vec![(Box::from("payload"), LogicalType::Variant)].into_boxed_slice(),
        )),
        ColumnData::Struct {
            fields: vec![(Box::from("payload"), var_col.clone())],
            len: 2,
        },
        Some(s_valid),
    );
    let const_var = ColumnVector::new(
        LogicalType::Variant,
        ColumnData::Constant {
            value: ScalarValue::Variant(framed),
            len: 2,
        },
    );
    let dict_var = ColumnVector::new(
        LogicalType::Dict {
            key_bits: 16,
            value_type: Box::new(LogicalType::Variant),
        },
        ColumnData::Dictionary {
            keys: DictKeys::U16(vec![0, 1]),
            values: Arc::new(var_col),
        },
    );
    let batch = VectorBatch {
        columns: vec![struct_col, const_var, dict_var],
        sel: None,
        raw_len: 2,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    let mut arena = ExprArena::new();
    let s_payload = arena.intern_sym("payload");
    let s_x = arena.intern_sym("x");
    let c0 = arena.col(crate::ir::ColId(0));
    let c1 = arena.col(crate::ir::ColId(1));
    let c2 = arena.col(crate::ir::ColId(2));
    let p_chain = arena.path_get(c0, &[s_payload, s_x]);
    let p_const = arena.path_get(c1, &[s_x]);
    let p_dict = arena.path_get(c2, &[s_x]);

    let out_chain = eval_expr_arena(&batch, &arena, p_chain, EvalDialect::Sq).unwrap();
    assert_eq!(out_chain.slice_row_scalar(0), ScalarValue::Int64(99));
    assert!(out_chain.is_absent(1));

    let out_const = eval_expr_arena(&batch, &arena, p_const, EvalDialect::Sql3vl).unwrap();
    let ScalarValue::Variant(const_framed) = out_const.slice_row_scalar(0) else {
        panic!("expected Constant Variant output");
    };
    let (cm, cr) = decode_variant_framed(&const_framed).unwrap();
    assert!(matches!(
        VariantRef::decode(cm, cr),
        Some(VariantRef::Int64(99))
    ));

    let out_dict = eval_expr_arena(&batch, &arena, p_dict, EvalDialect::Sql3vl).unwrap();
    assert_eq!(out_dict.slice_row_scalar(0), ScalarValue::Int64(99));
}

#[test]
fn i128_vs_f64_comparison_preserves_precision_above_two_pow_53() {
    let dec_ty = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    let batch = VectorBatch {
        columns: vec![
            ColumnVector::new(
                dec_ty,
                ColumnData::FlatI128(vec![9_007_199_254_740_993, 9_007_199_254_740_992]),
            ),
            ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![9_007_199_254_740_992.0, 9_007_199_254_740_992.0]),
            ),
        ],
        sel: None,
        raw_len: 2,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let mut a = ExprArena::new();
    let (c0, c1) = (a.col(crate::ir::ColId(0)), a.col(crate::ir::ColId(1)));
    let e_gt = a.binary(BinaryOp::Gt, c0, c1);
    let e_eq = a.binary(BinaryOp::Eq, c0, c1);
    let gt = eval_expr_arena(&batch, &a, e_gt, EvalDialect::Sql3vl).unwrap();
    let eq = eval_expr_arena(&batch, &a, e_eq, EvalDialect::Sql3vl).unwrap();
    assert!(matches!(gt.data, ColumnData::FlatBool(ref v) if v == &[1, 0]));
    assert!(matches!(eq.data, ColumnData::FlatBool(ref v) if v == &[0, 1]));
}

#[test]
fn cast_timestamp_and_date_respects_source_and_target_time_unit() {
    let day_ms: i64 = 86_400_000;
    let day_ns: i64 = 86_400_000_000_000;
    let ts_ms = LogicalType::Timestamp64 {
        unit: TimeUnit::Millisecond,
        tz_id: 0,
    };
    let ts_us = LogicalType::Timestamp64 {
        unit: TimeUnit::Microsecond,
        tz_id: 0,
    };
    let ts_ns = LogicalType::Timestamp64 {
        unit: TimeUnit::Nanosecond,
        tz_id: 0,
    };
    let ts_s = LogicalType::Timestamp64 {
        unit: TimeUnit::Second,
        tz_id: 0,
    };
    let batch = VectorBatch {
        columns: vec![
            ColumnVector::new(ts_ms, ColumnData::FlatI64(vec![2 * day_ms + 500, -1])),
            ColumnVector::new(ts_ns.clone(), ColumnData::FlatI64(vec![3 * day_ns, 1_500])),
            ColumnVector::new(LogicalType::Date32, ColumnData::FlatI32(vec![1, -1])),
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: vec![
                        StringView::new_inline(b"1970-01-02"),
                        StringView::new_inline(b"1970-01-01"),
                    ],
                    buffers: BufferBackingList::Empty,
                },
            ),
        ],
        sel: None,
        raw_len: 2,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    let mut a = ExprArena::new();
    let (c0, c1, c2, c3) = (
        a.col(crate::ir::ColId(0)),
        a.col(crate::ir::ColId(1)),
        a.col(crate::ir::ColId(2)),
        a.col(crate::ir::ColId(3)),
    );
    // CAST(ts_millis AS DATE): 2 days + 500ms -> day 2; -1ms (1969-12-31 23:59:59.999) -> day -1.
    let e_date = a.cast(c0, LogicalType::Date32);
    let as_date = eval_expr_arena(&batch, &a, e_date, EvalDialect::Sql3vl).unwrap();
    assert_eq!(as_date.slice_row_typed_scalar(0), ScalarValue::Date32(2));
    assert_eq!(as_date.slice_row_typed_scalar(1), ScalarValue::Date32(-1));

    // CAST(ts_nanos AS TIMESTAMP(us)): divides by 1000.
    let e_ns_us = a.cast(c1, ts_us.clone());
    let ns_to_us = eval_expr_arena(&batch, &a, e_ns_us, EvalDialect::Sql3vl).unwrap();
    assert_eq!(
        ns_to_us.slice_row_typed_scalar(0),
        ScalarValue::Timestamp64 {
            ticks: 3 * 86_400_000_000,
            unit: TimeUnit::Microsecond,
            tz_id: 0,
        }
    );
    assert_eq!(
        ns_to_us.slice_row_typed_scalar(1),
        ScalarValue::Timestamp64 {
            ticks: 1,
            unit: TimeUnit::Microsecond,
            tz_id: 0,
        }
    );

    // CAST(Date32 AS TIMESTAMP(s)) and CAST(Utf8 AS TIMESTAMP(ms)).
    let e_d_s = a.cast(c2, ts_s);
    let d_to_s = eval_expr_arena(&batch, &a, e_d_s, EvalDialect::Sql3vl).unwrap();
    assert_eq!(
        d_to_s.slice_row_typed_scalar(0),
        ScalarValue::Timestamp64 {
            ticks: 86_400,
            unit: TimeUnit::Second,
            tz_id: 0,
        }
    );
    assert_eq!(
        d_to_s.slice_row_typed_scalar(1),
        ScalarValue::Timestamp64 {
            ticks: -86_400,
            unit: TimeUnit::Second,
            tz_id: 0,
        }
    );

    let e_str_ms = a.cast(
        c3,
        LogicalType::Timestamp64 {
            unit: TimeUnit::Millisecond,
            tz_id: 0,
        },
    );
    let str_to_ms = eval_expr_arena(&batch, &a, e_str_ms, EvalDialect::Sql3vl).unwrap();
    assert_eq!(
        str_to_ms.slice_row_typed_scalar(0),
        ScalarValue::Timestamp64 {
            ticks: 86_400_000,
            unit: TimeUnit::Millisecond,
            tz_id: 0,
        }
    );
}

#[test]
fn decimal_add_sub_preserves_and_rescales_scale_and_filters_accurately() {
    let dec10_2 = LogicalType::Decimal {
        precision: 10,
        scale: 2,
    };
    let dec10_3 = LogicalType::Decimal {
        precision: 10,
        scale: 3,
    };
    let mut batch = VectorBatch {
        columns: vec![
            ColumnVector::new(dec10_2.clone(), ColumnData::FlatI128(vec![1050, 1950])),
            ColumnVector::new(dec10_2.clone(), ColumnData::FlatI128(vec![125, 125])),
            ColumnVector::new(dec10_3, ColumnData::FlatI128(vec![1255, 500])),
        ],
        sel: None,
        raw_len: 2,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    let mut a = ExprArena::new();
    let (c0, c1, c2) = (
        a.col(crate::ir::ColId(0)),
        a.col(crate::ir::ColId(1)),
        a.col(crate::ir::ColId(2)),
    );
    // CAST('10.50' AS DECIMAL(10,2)) + CAST('1.25' AS DECIMAL(10,2)) == 11.75 (Decimal(11,2)).
    let s10 = a.lit_expr(ScalarValue::Utf8(alloc::string::String::from("10.50")));
    let s1 = a.lit_expr(ScalarValue::Utf8(alloc::string::String::from("1.25")));
    let d10 = a.cast(s10, dec10_2.clone());
    let d1 = a.cast(s1, dec10_2);
    let e_sum = a.binary(BinaryOp::Add, d10, d1);
    let sum = eval_expr_arena(&batch, &a, e_sum, EvalDialect::Sql3vl).unwrap();
    assert_eq!(
        sum.logical_type,
        LogicalType::Decimal {
            precision: 11,
            scale: 2,
        }
    );
    assert_eq!(
        sum.slice_row_typed_scalar(0),
        ScalarValue::Decimal128 {
            value: 1175,
            precision: 11,
            scale: 2,
        }
    );

    // Mixed-scale Decimal(10, 2) + Decimal(10, 3): 10.50 + 1.255 = 11.755 (Decimal(12, 3)).
    let e_mixed = a.binary(BinaryOp::Add, c0, c2);
    let mixed = eval_expr_arena(&batch, &a, e_mixed, EvalDialect::Sql3vl).unwrap();
    assert_eq!(
        mixed.logical_type,
        LogicalType::Decimal {
            precision: 12,
            scale: 3,
        }
    );
    assert_eq!(
        mixed.slice_row_typed_scalar(0),
        ScalarValue::Decimal128 {
            value: 11_755,
            precision: 12,
            scale: 3,
        }
    );

    // WHERE price + tax > 20: row 0 (11.75) filtered out, row 1 (20.75) kept!
    let mut scratch = Vec::new();
    let add01 = a.binary(BinaryOp::Add, c0, c1);
    let l20 = a.lit_expr(ScalarValue::Int64(20));
    let gt20 = a.binary(BinaryOp::Gt, add01, l20);
    apply_filter_arena(&mut batch, &a, gt20, EvalDialect::Sql3vl, &mut scratch).unwrap();
    assert_eq!(batch.len(), 1);
    let phys = batch.sel.as_ref().map_or(0, |s| s[0] as usize);
    assert_eq!(
        batch.columns[0].slice_row_typed_scalar(phys),
        ScalarValue::Decimal128 {
            value: 1950,
            precision: 10,
            scale: 2,
        }
    );
}

#[test]
fn peel_dict_ignores_unreferenced_errors_and_matches_flat_eval() {
    use crate::model::columnar::BufferBacking;

    // Dictionary has 4 entries (index 3 is unreferenced `"bad_int"` and `0` divisor);
    // batch has 24 rows (> 2 * 4) so peeling engages.
    let mut arena_bytes = Vec::new();
    let mut views = Vec::new();
    for s in ["  Alpha_01  ", "Beta_02", "GAMMA_03", "not_a_number"] {
        let off = arena_bytes.len() as u32;
        arena_bytes.extend_from_slice(s.as_bytes());
        let sv = StringView::try_new_inline(s.as_bytes())
            .unwrap_or_else(|| StringView::new_outline(s.as_bytes(), 0, off));
        views.push(sv);
    }
    let str_vals = Arc::new(ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views,
            buffers: BufferBackingList::One(BufferBacking::from_vec(arena_bytes)),
        },
    ));
    let num_str_vals = Arc::new(ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::StringView {
            views: vec![
                StringView::new_inline(b"10"),
                StringView::new_inline(b"20"),
                StringView::new_inline(b"30"),
                StringView::new_inline(b"not_an_int"),
            ],
            buffers: BufferBackingList::Empty,
        },
    ));
    // Entry 3 is 0 (div-by-zero) and entry 2 is i64::MIN (neg overflow), unreferenced!
    let int_vals = Arc::new(ColumnVector::new(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![2, 5, i64::MIN, 0]),
    ));

    let n = 24usize;
    // Only reference dict codes 0 and 1 on valid rows; put code 3 on NULL rows to ensure
    // outer-null rows never inspect or fail on their dummy dictionary index.
    let mut str_keys = Vec::with_capacity(n);
    let mut int_keys = Vec::with_capacity(n);
    let mut bm = ValidityBitmap::all_valid(n);
    for i in 0..n {
        if i % 6 == 5 {
            bm.set_null(i);
            str_keys.push(3u16); // points at "not_a_number" / "not_an_int"
            int_keys.push(3u16); // points at 0
        } else {
            str_keys.push((i % 3) as u16);
            int_keys.push((i % 2) as u16);
        }
    }
    let mk_dict =
        |keys: Vec<u16>, vals: Arc<ColumnVector<'static>>, val: Option<ValidityBitmap>| {
            ColumnVector::with_validity(
                LogicalType::Dict {
                    key_bits: 16,
                    value_type: Box::new(vals.logical_type.clone()),
                },
                ColumnData::Dictionary {
                    keys: DictKeys::U16(keys),
                    values: vals,
                },
                val,
            )
        };
    let dict_batch = VectorBatch {
        columns: vec![
            mk_dict(str_keys.clone(), str_vals, Some(bm.clone())),
            mk_dict(str_keys, num_str_vals, Some(bm.clone())),
            mk_dict(int_keys, int_vals, Some(bm)),
        ],
        sel: None,
        raw_len: n,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    // Materialized flat reference batch for exact row-by-row parity checks.
    let flat_batch = VectorBatch {
        columns: dict_batch
            .columns
            .iter()
            .map(|c| materialize_flat_if_needed(c, n))
            .collect(),
        sel: None,
        raw_len: n,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    let mut arena = ExprArena::new();
    let (c0, c1, c2) = (
        arena.col(crate::ir::ColId(0)),
        arena.col(crate::ir::ColId(1)),
        arena.col(crate::ir::ColId(2)),
    );
    let lower_c0 = arena.call(BuiltinId::Lower, &[c0]);
    let trim_c0 = arena.call(BuiltinId::Trim, &[c0]);
    let upper_trim = arena.call(BuiltinId::Upper, &[trim_c0]);
    let len_c0 = arena.call(BuiltinId::StrLen, &[c0]);
    let lit_like = arena.lit_expr(ScalarValue::Utf8("%beta%".into()));
    let ilike_c0 = arena.call(BuiltinId::ILike, &[c0, lit_like]);
    let lit_a = arena.lit_expr(ScalarValue::Utf8("  alpha_01  ".into()));
    let lit_b = arena.lit_expr(ScalarValue::Utf8("gamma_03".into()));
    let lower_eq = arena.binary(BinaryOp::Eq, lower_c0, lit_a);
    let lower_in = arena.in_list(lower_c0, &[lit_a, lit_b]);
    let cast_c1 = arena.cast(c1, LogicalType::Int64);
    let lit_10 = arena.lit_expr(ScalarValue::Int64(10));
    let lit_25 = arena.lit_expr(ScalarValue::Int64(25));
    let cast_between = arena.between(cast_c1, lit_10, lit_25, true, true);
    let div_100 = {
        let l100 = arena.lit_expr(ScalarValue::Int64(100));
        arena.binary(BinaryOp::Div, l100, c2)
    };
    let neg_c2 = arena.unary(UnaryOp::Neg, c2);

    for expr in [
        lower_c0,
        upper_trim,
        len_c0,
        ilike_c0,
        lower_eq,
        lower_in,
        cast_c1,
        cast_between,
        div_100,
        neg_c2,
    ] {
        let got = eval_expr_arena(&dict_batch, &arena, expr, EvalDialect::Sql3vl).unwrap();
        let exp = eval_expr_arena(&flat_batch, &arena, expr, EvalDialect::Sql3vl).unwrap();
        assert_eq!(got.len(), exp.len());
        for r in 0..n {
            assert_eq!(
                got.is_valid(r),
                exp.is_valid(r),
                "row {r} validity mismatch"
            );
            if exp.is_valid(r) {
                assert_eq!(
                    got.slice_row_typed_scalar(r),
                    exp.slice_row_typed_scalar(r),
                    "row {r} value mismatch"
                );
            }
        }
    }
    // Projections stay Dictionary-encoded while predicates materialize FlatBool.
    let low_out = eval_expr_arena(&dict_batch, &arena, lower_c0, EvalDialect::Sql3vl).unwrap();
    assert!(matches!(low_out.data, ColumnData::Dictionary { .. }));
    let eq_out = eval_expr_arena(&dict_batch, &arena, lower_eq, EvalDialect::Sql3vl).unwrap();
    assert!(matches!(eq_out.data, ColumnData::FlatBool(_)));

    // When a valid row DOES reference dict entry 3 ("not_an_int"), FailFast errors and
    // Capture records ONLY the referencing row(s).
    let mut bad_batch = dict_batch.clone();
    if let ColumnData::Dictionary {
        keys: DictKeys::U16(ks),
        ..
    } = &mut bad_batch.columns[1].data
    {
        ks[2] = 3; // row 2 is valid -> must fail!
    }
    assert!(eval_expr_arena(&bad_batch, &arena, cast_c1, EvalDialect::Sql3vl).is_err());
    let (cap_col, cap_err) =
        eval_expr_arena_capturing(&bad_batch, &arena, cast_c1, EvalDialect::Sql3vl).unwrap();
    assert_eq!(cap_err.entries(), &[(2, EvalErrorCode::InvalidCast)]);
    assert!(!cap_col.is_valid(2));
    assert_eq!(cap_col.slice_row_typed_scalar(0), ScalarValue::Int64(10));
}

#[test]
fn peeled_dict_constant_filter_respects_outer_nulls() {
    // Dictionary values all satisfy the predicate (finish_peeled_dict emits Constant(Bool(true))
    // with validity = Some(outer_bm)), while outer rows 1 and 4 are NULL.
    let n = 6usize;
    let dict_vals = Arc::new(ColumnVector::new(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![10, 20]),
    ));
    let mut bm = ValidityBitmap::all_valid(n);
    bm.set_null(1);
    bm.set_null(4);
    let dict_col = ColumnVector::with_validity(
        LogicalType::Dict {
            key_bits: 16,
            value_type: Box::new(LogicalType::Int64),
        },
        ColumnData::Dictionary {
            keys: DictKeys::U16(vec![0, 0, 1, 0, 1, 1]),
            values: dict_vals,
        },
        Some(bm),
    );
    // Builtin `ABS(col0) > 0` bypasses direct ScanPredicate fast path, peels the dict,
    // and produces a Constant(Bool(true)) with outer validity bitmap on `eval_expr`.
    // Also test direct `BinaryOp::Eq` on a peeled builtin returning a uniform constant.
    let mut arena = ExprArena::new();
    let c0 = arena.col(crate::ir::ColId(0));
    let zero = arena.lit_expr(ScalarValue::Int64(0));
    let sign = arena.call(BuiltinId::Sign, &[c0]);
    let one = arena.lit_expr(ScalarValue::Int64(1));
    let pred = arena.binary(BinaryOp::Eq, sign, one);
    let pred_gt = arena.binary(BinaryOp::Gt, sign, zero);

    for dialect in [EvalDialect::Sql3vl, EvalDialect::Jq2vl, EvalDialect::Sq] {
        for expr in [pred, pred_gt] {
            for use_sel in [false, true] {
                let mut batch = VectorBatch {
                    columns: vec![dict_col.clone()],
                    sel: use_sel.then(|| vec![0, 1, 2, 3, 4, 5]),
                    raw_len: n,
                    batch_seq: 0,
                    batch_sub_seq: 0,
                    outlier_mask: None,
                    outlier_rows: None,
                };
                let mut flat_batch = VectorBatch {
                    columns: vec![materialize_flat_if_needed(&dict_col, n)],
                    sel: batch.sel.clone(),
                    raw_len: n,
                    batch_seq: 0,
                    batch_sub_seq: 0,
                    outlier_mask: None,
                    outlier_rows: None,
                };
                let mut scratch = Vec::new();
                apply_filter_arena(&mut batch, &arena, expr, dialect, &mut scratch).unwrap();
                apply_filter_arena(&mut flat_batch, &arena, expr, dialect, &mut scratch).unwrap();
                assert_eq!(
                    batch.len(),
                    4,
                    "outer-NULL rows leaked under {dialect:?} (use_sel={use_sel})"
                );
                assert_eq!(batch.len(), flat_batch.len());
                for r in 0..batch.len() {
                    let bp = batch.sel.as_ref().map_or(r, |s| s[r] as usize);
                    let fp = flat_batch.sel.as_ref().map_or(r, |s| s[r] as usize);
                    assert!(batch.columns[0].is_valid(bp));
                    assert_eq!(
                        batch.columns[0].slice_row_typed_scalar(bp),
                        flat_batch.columns[0].slice_row_typed_scalar(fp)
                    );
                }
            }
        }
    }

    // Also test preserve_outliers path (`has_outliers() == true`) with Constant + outer NULLs.
    let mut outlier_mask = ValidityBitmap::all_null(n);
    outlier_mask.set_valid(0);
    let mut outlier_batch = VectorBatch {
        columns: vec![dict_col.clone()],
        sel: None,
        raw_len: n,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: Some(outlier_mask),
        outlier_rows: None,
    };
    let mut scratch = Vec::new();
    apply_filter_arena(
        &mut outlier_batch,
        &arena,
        pred,
        EvalDialect::Jq2vl,
        &mut scratch,
    )
    .unwrap();
    assert_eq!(outlier_batch.len(), 4);
}

#[test]
fn peeled_dict_builtin_falls_back_on_unreferenced_poison_entry() {
    let n = 24usize;
    let poison = "a".repeat(100_000);
    let dict_vals = Arc::new(
        crate::engine::stdlib::scalars_to_column(
            LogicalType::Utf8,
            &[
                ScalarValue::Utf8("hi".into()),
                ScalarValue::Utf8("ok".into()),
                ScalarValue::Utf8("yo".into()),
                ScalarValue::Utf8(poison),
            ],
        )
        .unwrap(),
    );
    // Only entries 0, 1, 2 are referenced; entry 3 ("a" * 100_000) is unreferenced.
    let keys: Vec<u16> = (0..n).map(|i| (i % 3) as u16).collect();
    let dict_col = ColumnVector::new(
        LogicalType::Dict {
            key_bits: 16,
            value_type: Box::new(LogicalType::Utf8),
        },
        ColumnData::Dictionary {
            keys: DictKeys::U16(keys),
            values: dict_vals,
        },
    );
    let dict_batch = VectorBatch {
        columns: vec![dict_col.clone()],
        sel: None,
        raw_len: n,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let flat_batch = VectorBatch {
        columns: vec![materialize_flat_if_needed(&dict_col, n)],
        sel: None,
        raw_len: n,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let mut arena = ExprArena::new();
    let c0 = arena.col(crate::ir::ColId(0));
    let pat = arena.lit_expr(ScalarValue::Utf8("a".into()));
    let rep = arena.lit_expr(ScalarValue::Utf8("b".repeat(100_000)));
    let replace_expr = arena.call(BuiltinId::Replace, &[c0, pat, rep]);

    let got = eval_expr_arena(&dict_batch, &arena, replace_expr, EvalDialect::Sql3vl)
        .expect("unreferenced poison dict entry must not fail batch");
    let exp = eval_expr_arena(&flat_batch, &arena, replace_expr, EvalDialect::Sql3vl).unwrap();
    assert_eq!(got.len(), exp.len());
    for r in 0..n {
        assert_eq!(got.slice_row_typed_scalar(r), exp.slice_row_typed_scalar(r));
    }

    // If a referenced row actually points at entry 3, OOM must still be returned.
    let mut bad_batch = dict_batch;
    if let ColumnData::Dictionary {
        keys: DictKeys::U16(ks),
        ..
    } = &mut bad_batch.columns[0].data
    {
        ks[0] = 3;
    }
    assert_eq!(
        eval_expr_arena(&bad_batch, &arena, replace_expr, EvalDialect::Sql3vl).unwrap_err(),
        EngineError::OutOfMemory
    );
}

#[test]
fn vectorized_case_pivot_numeric_stringview_and_error_short_circuit() {
    let n = if cfg!(miri) { 16 } else { 64 };
    let tags: Vec<i64> = (0..n).map(|i| (i % 4) as i64).collect();
    let vals_f64: Vec<f64> = (0..n).map(|i| i as f64 * 1.5).collect();
    let vals_i32: Vec<i32> = (0..n).map(|i| i as i32 * 10).collect();
    let mut arena_buf = Vec::new();
    let mut views = Vec::with_capacity(n);
    for i in 0..n {
        let s = alloc::format!("long_string_value_number_{i:04}");
        let off = arena_buf.len() as u32;
        arena_buf.extend_from_slice(s.as_bytes());
        views.push(StringView::new_outline(s.as_bytes(), 0, off));
    }
    let mut bm = ValidityBitmap::all_valid(n);
    bm.set_null(3);
    bm.set_null(5);
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(tags)),
            ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(vals_f64.clone())),
            ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(vals_i32)),
            ColumnVector::with_validity(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views,
                    buffers: BufferBackingList::One(BufferBacking::from_vec(arena_buf)),
                },
                Some(bm),
            ),
        ],
        n,
        0,
    );

    // 1. 2-arm PIVOT fast path: CASE WHEN c0 = 1 THEN c1 ELSE 0.0 END
    let mut arena = ExprArena::new();
    let c0 = arena.col(crate::ir::ColId(0));
    let c1 = arena.col(crate::ir::ColId(1));
    let c2 = arena.col(crate::ir::ColId(2));
    let c3 = arena.col(crate::ir::ColId(3));
    let one = arena.lit_expr(ScalarValue::Int64(1));
    let two = arena.lit_expr(ScalarValue::Int64(2));
    let zero_f = arena.lit_expr(ScalarValue::Float64(0.0));
    let cond1 = arena.binary(BinaryOp::Eq, c0, one);
    let pivot_expr = arena.case_expr(&[(cond1, c1)], Some(zero_f));
    let out = eval_expr_arena(&batch, &arena, pivot_expr, EvalDialect::Sql3vl).unwrap();
    assert!(matches!(out.data, ColumnData::FlatF64(_)));
    for (r, &v) in vals_f64.iter().enumerate() {
        let want = if r % 4 == 1 { v } else { 0.0 };
        assert_eq!(out.slice_row_typed_scalar(r), ScalarValue::Float64(want));
    }

    // 2. Multi-arm mixed Int32 + Int64 widening with implicit NULL ELSE.
    let cond2 = arena.binary(BinaryOp::Eq, c0, two);
    let widen_expr = arena.case_expr(&[(cond1, c2), (cond2, c0)], None);
    let out_w = eval_expr_arena(&batch, &arena, widen_expr, EvalDialect::Sql3vl).unwrap();
    assert_eq!(out_w.logical_type, LogicalType::Int64);
    for r in 0..n {
        let want = match r % 4 {
            1 => ScalarValue::Int64((r as i64) * 10),
            2 => ScalarValue::Int64(2),
            _ => ScalarValue::Null,
        };
        assert_eq!(out_w.slice_row_typed_scalar(r), want);
    }

    // 3. Zero-copy StringView CASE mixing outline column, inline const, and outline const.
    let inline_lit = arena.lit_expr(ScalarValue::Utf8("short".into()));
    let outline_lit = arena.lit_expr(ScalarValue::Utf8("very_long_constant_fallback_str".into()));
    let str_case = arena.case_expr(&[(cond1, c3), (cond2, inline_lit)], Some(outline_lit));
    let out_s = eval_expr_arena(&batch, &arena, str_case, EvalDialect::Sql3vl).unwrap();
    assert!(matches!(out_s.data, ColumnData::StringView { .. }));
    for r in 0..n {
        let want = match r % 4 {
            1 if r == 5 => ScalarValue::Null,
            1 => ScalarValue::Utf8(alloc::format!("long_string_value_number_{r:04}")),
            2 => ScalarValue::Utf8("short".into()),
            _ => ScalarValue::Utf8("very_long_constant_fallback_str".into()),
        };
        assert_eq!(out_s.slice_row_typed_scalar(r), want);
    }

    // 4. Error in untaken branch must NOT trigger FailFast (short-circuit).
    let zero_i = arena.lit_expr(ScalarValue::Int64(0));
    let div_zero = arena.binary(BinaryOp::Div, one, zero_i);
    let always_true = arena.lit_expr(ScalarValue::Bool(true));
    let safe_case = arena.case_expr(&[(always_true, c0)], Some(div_zero));
    let out_safe = eval_expr_arena(&batch, &arena, safe_case, EvalDialect::Sql3vl).unwrap();
    assert_eq!(out_safe.slice_row_typed_scalar(0), ScalarValue::Int64(0));

    // 5. Regression: 2-WHEN CASE without ELSE (both const and flat same-type arms) must emit
    //    NULL on unmatched rows rather than arm 1.
    let ten = arena.lit_expr(ScalarValue::Int64(10));
    let twenty = arena.lit_expr(ScalarValue::Int64(20));
    let two_when_const = arena.case_expr(&[(cond1, ten), (cond2, twenty)], None);
    let out_2c = eval_expr_arena(&batch, &arena, two_when_const, EvalDialect::Sql3vl).unwrap();
    let two_when_flat = arena.case_expr(&[(cond1, c1), (cond2, c1)], None);
    let out_2f = eval_expr_arena(&batch, &arena, two_when_flat, EvalDialect::Sql3vl).unwrap();
    for (r, &v) in vals_f64.iter().enumerate() {
        let want_c = match r % 4 {
            1 => ScalarValue::Int64(10),
            2 => ScalarValue::Int64(20),
            _ => ScalarValue::Null,
        };
        let want_f = match r % 4 {
            1 | 2 => ScalarValue::Float64(v),
            _ => ScalarValue::Null,
        };
        assert_eq!(out_2c.slice_row_typed_scalar(r), want_c);
        assert_eq!(out_2f.slice_row_typed_scalar(r), want_f);
    }

    // 6. Regression: 1-WHEN + ELSE CASE under ErrorPolicy::Capture where condition/arm errors
    //    must emit NULL (not arm 1) on the errored row.
    let div_ten_c0 = arena.binary(BinaryOp::Div, ten, c0);
    let err_cond = arena.binary(BinaryOp::Eq, div_ten_c0, one);
    let cap_case = arena.case_expr(&[(err_cond, ten)], Some(twenty));
    let (out_cap, cap_mask) =
        eval_expr_arena_capturing(&batch, &arena, cap_case, EvalDialect::Sql3vl).unwrap();
    // Row 0 has c0 == 0 -> division by zero captured -> must be NULL, not 20!
    assert_eq!(out_cap.slice_row_typed_scalar(0), ScalarValue::Null);
    assert!(cap_mask.code_at(0).is_some());
    // Row 1 has c0 == 1 -> 10/1 == 10 != 1 -> ELSE 20.
    assert_eq!(out_cap.slice_row_typed_scalar(1), ScalarValue::Int64(20));

    // 7. 1-arm CASE WHEN cond THEN expr END (implicit NULL else) for flat and const arms.
    let one_flat = arena.case_expr(&[(cond1, c1)], None);
    let out_1f = eval_expr_arena(&batch, &arena, one_flat, EvalDialect::Sql3vl).unwrap();
    let one_const = arena.case_expr(&[(cond1, ten)], None);
    let out_1c = eval_expr_arena(&batch, &arena, one_const, EvalDialect::Sql3vl).unwrap();
    for (r, &v) in vals_f64.iter().enumerate() {
        assert_eq!(
            out_1f.slice_row_typed_scalar(r),
            if r % 4 == 1 {
                ScalarValue::Float64(v)
            } else {
                ScalarValue::Null
            }
        );
        assert_eq!(
            out_1c.slice_row_typed_scalar(r),
            if r % 4 == 1 {
                ScalarValue::Int64(10)
            } else {
                ScalarValue::Null
            }
        );
    }
}
