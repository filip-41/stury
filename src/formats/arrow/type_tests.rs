//! Comprehensive IPC File & Stream round-trip and anti-DoS tests for all Arrow IPC types.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::{CountingReadAt, InlineExecutor, NeverCancel, OwnedReadAt};
use crate::model::columnar::{
    CmpOp, ColumnData, ColumnVector, LogicalType, PredicateOp, ScalarValue, ScanPredicate,
    TimeUnit, ValidityBitmap, VariantColumn, VariantRef, VectorBatch, variant_enc,
};
use crate::model::write::FormatBatchWriter;

use super::complex::{i256_format_decimal, i256_to_i128, parse_decimal_to_i256};
use super::flatbuf::FbBuilder;
use super::schema::{encode_batch_message, encode_schema_message};
use super::{
    ArrowBatchWriter, ArrowCompression, ArrowError, ArrowField, ArrowFileSource, ArrowFormat,
    ArrowReadOptions, ArrowSchema, ArrowType, ArrowUnionMode, ArrowWriteOptions, IPC_CONTINUATION,
    MAX_NESTING_DEPTH, read_arrow_file, read_arrow_stream,
};

fn field(name: &str, data_type: ArrowType) -> ArrowField {
    ArrowField {
        name: String::from(name),
        data_type,
        nullable: true,
        dictionary: None,
    }
}

fn req_field(name: &str, data_type: ArrowType) -> ArrowField {
    ArrowField {
        nullable: false,
        ..field(name, data_type)
    }
}

fn schema(fields: Vec<ArrowField>) -> ArrowSchema {
    ArrowSchema {
        fields,
        big_endian: false,
    }
}

fn utf8_col(vals: &[Option<&str>]) -> ColumnVector<'static> {
    let scalars: Vec<_> = vals
        .iter()
        .map(|v| match v {
            Some(s) => ScalarValue::Utf8(String::from(*s)),
            None => ScalarValue::Null,
        })
        .collect();
    ColumnVector::try_from_scalars(LogicalType::Utf8, &scalars).unwrap()
}

fn bin_col(vals: &[Option<Vec<u8>>]) -> ColumnVector<'static> {
    let scalars: Vec<_> = vals
        .iter()
        .map(|v| match v {
            Some(b) => ScalarValue::Binary(b.clone()),
            None => ScalarValue::Null,
        })
        .collect();
    ColumnVector::try_from_scalars(LogicalType::Binary, &scalars).unwrap()
}

fn write_with_schema(
    schema: ArrowSchema,
    batches: &[VectorBatch<'_>],
    opts: ArrowWriteOptions,
) -> Vec<u8> {
    let mut out = Vec::new();
    let mut w = ArrowBatchWriter::new(opts);
    w.begin_arrow_schema(schema, &mut out).unwrap();
    for b in batches {
        w.write_batch(b, &mut out).unwrap();
    }
    w.finish(&mut out).unwrap();
    out
}

fn roundtrip_both(
    sch: ArrowSchema,
    batch: &VectorBatch<'_>,
) -> [(ArrowSchema, Vec<VectorBatch<'static>>); 2] {
    let file_bytes = write_with_schema(
        sch.clone(),
        core::slice::from_ref(batch),
        ArrowWriteOptions {
            format: ArrowFormat::File,
            ..ArrowWriteOptions::default()
        },
    );
    let stream_bytes = write_with_schema(
        sch,
        core::slice::from_ref(batch),
        ArrowWriteOptions {
            format: ArrowFormat::Stream,
            ..ArrowWriteOptions::default()
        },
    );
    let rd = Arc::new(OwnedReadAt::new(Arc::from(file_bytes)));
    let f_res = read_arrow_file(
        rd,
        ArrowReadOptions::default(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let s_res = read_arrow_stream(stream_bytes.as_slice(), ArrowReadOptions::default()).unwrap();
    [f_res, s_res]
}

fn assert_roundtrip_eq(
    sch: &ArrowSchema,
    batch: &VectorBatch<'_>,
) -> [(ArrowSchema, Vec<VectorBatch<'static>>); 2] {
    let res = roundtrip_both(sch.clone(), batch);
    for (got_sch, bs) in &res {
        assert_eq!(got_sch, sch);
        assert_eq!(bs.len(), 1);
        let b = &bs[0];
        assert_eq!(b.raw_len, batch.raw_len);
        for c in 0..sch.fields.len() {
            for r in 0..batch.raw_len {
                assert_eq!(
                    b.columns[c].is_valid(r),
                    batch.columns[c].is_valid(r),
                    "validity mismatch col {c} row {r}"
                );
                assert_eq!(
                    b.columns[c].slice_row_typed_scalar(r),
                    batch.columns[c].slice_row_typed_scalar(r),
                    "mismatch col {c} row {r}"
                );
            }
        }
    }
    res
}

fn assert_corrupt(stream: &[u8]) {
    let res = read_arrow_stream(stream, ArrowReadOptions::default());
    assert!(matches!(res, Err(ArrowError::Corrupt(_))), "got {res:?}");
}

fn assert_oom_64k(stream: &[u8]) {
    let res = read_arrow_stream(
        stream,
        ArrowReadOptions {
            max_buffer_bytes: 64 * 1024,
            ..ArrowReadOptions::default()
        },
    );
    assert!(matches!(res, Err(ArrowError::OutOfMemory)), "got {res:?}");
}

fn enc_msg(fb_bytes: &[u8], body: &[u8], out: &mut Vec<u8>) {
    let pad = (8 + fb_bytes.len()).wrapping_neg() & 7;
    out.extend_from_slice(&IPC_CONTINUATION.to_le_bytes());
    out.extend_from_slice(&((fb_bytes.len() + pad) as i32).to_le_bytes());
    out.extend_from_slice(fb_bytes);
    out.resize(out.len() + pad, 0);
    out.extend_from_slice(body);
}

fn raw_stream(sch: &ArrowSchema, length: i64, nodes: &[(i64, i64)], bufs: &[&[u8]]) -> Vec<u8> {
    let mut fb = FbBuilder::new();
    let mut out = Vec::new();
    enc_msg(encode_schema_message(&mut fb, sch, &[]), &[], &mut out);

    let mut nraw = Vec::new();
    for &(l, nc) in nodes {
        nraw.extend_from_slice(&l.to_le_bytes());
        nraw.extend_from_slice(&nc.to_le_bytes());
    }
    let mut braw = Vec::new();
    let mut body = Vec::new();
    for b in bufs {
        let off = body.len() as i64;
        braw.extend_from_slice(&off.to_le_bytes());
        braw.extend_from_slice(&(b.len() as i64).to_le_bytes());
        body.extend_from_slice(b);
        let pad = body.len().wrapping_neg() & 7;
        body.resize(body.len() + pad, 0);
    }
    let bm = encode_batch_message(
        &mut fb,
        None,
        length,
        &nraw,
        &braw,
        ArrowCompression::None,
        &[],
        body.len() as i64,
    );
    enc_msg(bm, &body, &mut out);
    out.extend_from_slice(&[0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0]);
    out
}

#[test]
fn temporal_date64_time32_time64_duration_roundtrip() {
    let sch = schema(vec![
        field("d64", ArrowType::Date64),
        field("t32_s", ArrowType::Time32(TimeUnit::Second)),
        field("t32_ms", ArrowType::Time32(TimeUnit::Millisecond)),
        field("t64_us", ArrowType::Time64(TimeUnit::Microsecond)),
        field("t64_ns", ArrowType::Time64(TimeUnit::Nanosecond)),
        field("dur_s", ArrowType::Duration(TimeUnit::Second)),
        field("dur_ms", ArrowType::Duration(TimeUnit::Millisecond)),
        field("dur_us", ArrowType::Duration(TimeUnit::Microsecond)),
        field("dur_ns", ArrowType::Duration(TimeUnit::Nanosecond)),
    ]);

    let mut bm = ValidityBitmap::all_valid(3);
    bm.set_null(1);
    let i32c = |v: Vec<i32>| {
        ColumnVector::with_validity(LogicalType::Int32, ColumnData::FlatI32(v), Some(bm.clone()))
    };
    let i64c = |ty: LogicalType, v: Vec<i64>| {
        ColumnVector::with_validity(ty, ColumnData::FlatI64(v), Some(bm.clone()))
    };

    let batch = VectorBatch::dense(
        vec![
            i64c(
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Millisecond,
                    tz_id: 0,
                },
                vec![-86_400_000, 0, 1_700_000_000_000],
            ),
            i32c(vec![3600, 0, 86_399]),
            i32c(vec![12_345, 0, 86_399_999]),
            i64c(LogicalType::Int64, vec![1_000_000, 0, 86_399_999_999]),
            i64c(
                LogicalType::Int64,
                vec![1_000_000_000, 0, 86_399_999_999_999],
            ),
            i64c(LogicalType::Int64, vec![-60, 0, 3600]),
            i64c(LogicalType::Int64, vec![-1500, 0, 2500]),
            i64c(LogicalType::Int64, vec![-999_999, 0, 42_000_000]),
            i64c(LogicalType::Int64, vec![i64::MIN / 2, 0, i64::MAX / 2]),
        ],
        3,
        0,
    );

    assert_roundtrip_eq(&sch, &batch);
}

#[test]
fn fixed_size_binary_inline_outline_zero_and_scattered_roundtrip() {
    let sch = schema(vec![
        field("id", ArrowType::Int64),
        field("fsb0", ArrowType::FixedSizeBinary(0)),
        field("fsb4", ArrowType::FixedSizeBinary(4)),
        field("fsb12", ArrowType::FixedSizeBinary(12)),
        field("fsb16", ArrowType::FixedSizeBinary(16)),
        field("fsb32", ArrowType::FixedSizeBinary(32)),
    ]);

    let batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10, 20, 30])),
            bin_col(&[Some(vec![]), None, Some(vec![])]),
            bin_col(&[
                Some(vec![1, 2, 3, 4]),
                None,
                Some(vec![0xDE, 0xAD, 0xBE, 0xEF]),
            ]),
            bin_col(&[Some((0u8..12).collect()), None, Some((12u8..24).collect())]),
            bin_col(&[
                Some((100u8..116).collect()),
                None,
                Some((200u8..216).collect()),
            ]),
            bin_col(&[Some((0u8..32).collect()), None, Some((32u8..64).collect())]),
        ],
        3,
        0,
    );

    assert_roundtrip_eq(&sch, &batch);

    // Exercise scattered non-shared ReadAt + predicate pushdown (`id == 30`) on FixedSizeBinary!
    let file_bytes = write_with_schema(
        sch,
        core::slice::from_ref(&batch),
        ArrowWriteOptions {
            format: ArrowFormat::File,
            compression: ArrowCompression::Lz4Frame,
            ..ArrowWriteOptions::default()
        },
    );
    let src = ArrowFileSource::new(
        Arc::new(CountingReadAt::new(file_bytes)),
        ArrowReadOptions::default(),
    )
    .unwrap()
    .with_predicates(vec![ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(30)),
    }]);
    let mut got = Vec::new();
    src.for_each_batch::<core::convert::Infallible>(&NeverCancel, |vb| {
        got.push(vb.clone());
        Ok(())
    })
    .unwrap()
    .unwrap();
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].len(), 1);
    assert_eq!(
        got[0].columns[4].slice_row_typed_scalar(0),
        ScalarValue::Binary((200u8..216).collect())
    );
    assert_eq!(
        got[0].columns[5].slice_row_typed_scalar(0),
        ScalarValue::Binary((32u8..64).collect())
    );
}

#[test]
fn decimal256_exact_roundtrip_and_overflow_values() {
    // 2^255 - 1 and -2^255 exact representations!
    let mut i256_max = [0xFFu8; 32];
    i256_max[31] = 0x7F;
    let mut i256_min = [0x00u8; 32];
    i256_min[31] = 0x80;
    let max_str = i256_format_decimal(&i256_max, 0);
    let min_str = i256_format_decimal(&i256_min, 0);
    assert_eq!(
        max_str,
        "57896044618658097711785492504343953926634992332820282019728792003956564819967"
    );
    assert_eq!(
        min_str,
        "-57896044618658097711785492504343953926634992332820282019728792003956564819968"
    );
    assert_eq!(parse_decimal_to_i256(&max_str, 0).unwrap(), i256_max);
    assert_eq!(parse_decimal_to_i256(&min_str, 0).unwrap(), i256_min);
    assert!(i256_to_i128(&i256_max).is_none());
    assert!(i256_to_i128(&i256_min).is_none());

    let d256 = |name, scale| {
        field(
            name,
            ArrowType::Decimal256 {
                precision: 76,
                scale,
            },
        )
    };
    let sch = schema(vec![
        d256("d256_pos_scale", 10),
        d256("d256_zero_scale", 0),
        d256("d256_neg_scale", -3),
        d256("d256_huge_scale", 50),
    ]);

    let big_pos = "123456789012345678901234567890123456789012345678901234567890123456.1234567890";
    let big_neg = "-98765432109876543210987654321098765432109876543210987654321098765.0000000001";
    let huge_scale_s = "0.00000000000000000000000000000000000000000000000042";

    let batch = VectorBatch::dense(
        vec![
            utf8_col(&[Some("123.4500000000"), None, Some(big_pos), Some(big_neg)]),
            utf8_col(&[Some(&max_str), None, Some(&min_str), Some("0")]),
            utf8_col(&[
                Some("42000"),
                None,
                Some("12345678901234567890123456789012345678901234567890000"),
                Some("-9000"),
            ]),
            utf8_col(&[
                Some(huge_scale_s),
                None,
                Some("0.00000000000000000000000000000000000000000000000000"),
                Some("-12345678901234567890.12345678901234567890123456789012345678901234567890"),
            ]),
        ],
        4,
        0,
    );

    for (got_sch, bs) in roundtrip_both(sch.clone(), &batch) {
        assert_eq!(got_sch, sch);
        let b = &bs[0];
        assert_eq!(b.columns[0].logical_type, LogicalType::Variant);
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Decimal128 {
                value: 1_234_500_000_000,
                precision: 38,
                scale: 10,
            }
        );
        assert!(!b.columns[0].is_valid(1));
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(2),
            ScalarValue::Utf8(String::from(big_pos))
        );
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(3),
            ScalarValue::Utf8(String::from(big_neg))
        );
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Utf8(max_str.clone())
        );
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(2),
            ScalarValue::Utf8(min_str.clone())
        );
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(3),
            ScalarValue::Decimal128 {
                value: 0,
                precision: 38,
                scale: 0,
            }
        );
        assert_eq!(
            b.columns[2].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("42000"))
        );
        assert_eq!(
            b.columns[2].slice_row_typed_scalar(2),
            ScalarValue::Utf8(String::from(
                "12345678901234567890123456789012345678901234567890000"
            ))
        );
        assert_eq!(
            b.columns[3].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from(huge_scale_s))
        );

        // Second round-trip from decoded Variant columns directly back to Arrow IPC Decimal256!
        let re_bytes = write_with_schema(
            sch.clone(),
            core::slice::from_ref(b),
            ArrowWriteOptions {
                format: ArrowFormat::Stream,
                ..ArrowWriteOptions::default()
            },
        );
        let (_, re_bs) =
            read_arrow_stream(re_bytes.as_slice(), ArrowReadOptions::default()).unwrap();
        for c in 0..4 {
            for r in 0..4 {
                assert_eq!(
                    re_bs[0].columns[c].slice_row_typed_scalar(r),
                    b.columns[c].slice_row_typed_scalar(r),
                    "2nd roundtrip mismatch col {c} row {r}"
                );
            }
        }
    }

    // Verify big-endian Decimal256 decoding too!
    let be_schema = ArrowSchema {
        fields: vec![d256("d", 0)],
        big_endian: true,
    };
    let mut be_val = i256_max;
    be_val.reverse();
    let raw = raw_stream(&be_schema, 1, &[(1, 0)], &[&[], &be_val]);
    let (_, be_bs) = read_arrow_stream(raw.as_slice(), ArrowReadOptions::default()).unwrap();
    assert_eq!(
        be_bs[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Utf8(max_str)
    );
}

#[test]
fn fixed_size_list_and_nested_roundtrip() {
    let fsl = |name, ty, n| ArrowType::FixedSizeList(Box::new(field(name, ty)), n);
    let sch = schema(vec![
        field("f3", fsl("item", ArrowType::Int32, 3)),
        field("f0", fsl("item", ArrowType::Utf8View, 0)),
        field("fnest", fsl("inner", fsl("el", ArrowType::Int64, 2), 2)),
    ]);

    let mut bm = ValidityBitmap::all_valid(3);
    bm.set_null(1);
    let list_col = |offsets: Vec<u32>, values: ColumnVector<'static>, val| {
        ColumnVector::with_validity(
            LogicalType::List(Box::new(values.logical_type.clone())),
            ColumnData::List {
                offsets,
                values: Box::new(values),
            },
            val,
        )
    };
    let c_f3 = list_col(
        vec![0, 3, 6, 9],
        ColumnVector::new(
            LogicalType::Int32,
            ColumnData::FlatI32(vec![1, 2, 3, 0, 0, 0, 7, 8, 9]),
        ),
        Some(bm.clone()),
    );
    let c_f0 = list_col(vec![0, 0, 0, 0], utf8_col(&[]), Some(bm.clone()));
    let inner_col = list_col(
        vec![0, 2, 4, 6, 8, 10, 12],
        ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![10, 20, 30, 40, 0, 0, 0, 0, 50, 60, 70, 80]),
        ),
        None,
    );
    let c_fnest = list_col(vec![0, 2, 4, 6], inner_col, Some(bm));
    let batch = VectorBatch::dense(vec![c_f3, c_f0, c_fnest], 3, 0);

    assert_roundtrip_eq(&sch, &batch);
}

#[test]
fn map_sorted_and_unsorted_roundtrip() {
    let map_ty = |k: ArrowType, v: ArrowType, keys_sorted| ArrowType::Map {
        entries: Box::new(req_field(
            "entries",
            ArrowType::Struct(vec![req_field("key", k), field("value", v)]),
        )),
        keys_sorted,
    };
    let sch = schema(vec![
        field(
            "m_unsorted",
            map_ty(ArrowType::Utf8View, ArrowType::Int64, false),
        ),
        field(
            "m_sorted",
            map_ty(
                ArrowType::Int32,
                ArrowType::Struct(vec![
                    field("ok", ArrowType::Bool),
                    field("tag", ArrowType::Utf8View),
                ]),
                true,
            ),
        ),
    ]);

    let mut m_bm = ValidityBitmap::all_valid(3);
    m_bm.set_null(2);
    let mut v_bm = ValidityBitmap::all_valid(3);
    v_bm.set_null(1);

    let struct_col = |fields: Vec<(Box<str>, ColumnVector<'static>)>, len| {
        let ty = LogicalType::Struct(
            fields
                .iter()
                .map(|(k, c)| (k.clone(), c.logical_type.clone()))
                .collect(),
        );
        ColumnVector::new(ty, ColumnData::Struct { fields, len })
    };
    let entries0 = struct_col(
        vec![
            (
                Box::from("key"),
                utf8_col(&[Some("b"), Some("a"), Some("c")]),
            ),
            (
                Box::from("value"),
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![10, 0, 30]),
                    Some(v_bm),
                ),
            ),
        ],
        3,
    );
    let col0 = ColumnVector::with_validity(
        LogicalType::List(Box::new(entries0.logical_type.clone())),
        ColumnData::List {
            offsets: vec![0, 2, 3, 3],
            values: Box::new(entries0),
        },
        Some(m_bm),
    );

    let nested_val = struct_col(
        vec![
            (
                Box::from("ok"),
                ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(vec![1, 0])),
            ),
            (Box::from("tag"), utf8_col(&[Some("alpha"), Some("beta")])),
        ],
        2,
    );
    let entries1 = struct_col(
        vec![
            (
                Box::from("key"),
                ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(vec![1, 2])),
            ),
            (Box::from("value"), nested_val),
        ],
        2,
    );
    let col1 = ColumnVector::new(
        LogicalType::List(Box::new(entries1.logical_type.clone())),
        ColumnData::List {
            offsets: vec![0, 0, 2, 2],
            values: Box::new(entries1),
        },
    );

    let batch = VectorBatch::dense(vec![col0, col1], 3, 0);
    assert_roundtrip_eq(&sch, &batch);
}

#[test]
fn union_sparse_and_dense_custom_type_ids_and_nested_roundtrip() {
    let union_fields = vec![
        field("i", ArrowType::Int32),
        field("s", ArrowType::Utf8View),
        field("f", ArrowType::Float64),
        field(
            "st",
            ArrowType::Struct(vec![
                field("z_last", ArrowType::Int64),
                field("a_first", ArrowType::Bool),
            ]),
        ),
        field(
            "xs",
            ArrowType::List(Box::new(field("item", ArrowType::Int32))),
        ),
    ];
    let sch = schema(vec![
        field("row_id", ArrowType::Int64),
        field(
            "u_sparse",
            ArrowType::Union {
                mode: ArrowUnionMode::Sparse,
                type_ids: vec![2, 5, 11, 42, 127],
                fields: union_fields.clone(),
            },
        ),
        field(
            "u_dense",
            ArrowType::Union {
                mode: ArrowUnionMode::Dense,
                type_ids: vec![0, 1, 2, 3, 4],
                fields: union_fields,
            },
        ),
    ]);

    let row_scalars = vec![
        ScalarValue::Int32(42),
        ScalarValue::Utf8(String::from("hello union world!")),
        ScalarValue::Null,
        ScalarValue::Float64(3.25),
        ScalarValue::Struct(vec![
            (Box::from("a_first"), ScalarValue::Bool(true)),
            (Box::from("z_last"), ScalarValue::Int64(999)),
        ]),
        ScalarValue::List(vec![ScalarValue::Int32(10), ScalarValue::Int32(20)]),
    ];
    let vcol = ColumnVector::try_from_scalars(LogicalType::Variant, &row_scalars).unwrap();
    let id_col = ColumnVector::new(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![0, 1, 2, 3, 4, 5]),
    );
    let batch = VectorBatch::dense(vec![id_col, vcol.clone(), vcol], 6, 0);

    let assert_obj_row = |col: &ColumnVector<'_>, row: usize| {
        let ColumnData::Variant(vc) = &col.data else {
            panic!("expected Variant column");
        };
        let Some(VariantRef::Object(obj)) = vc.value_ref(row) else {
            panic!("expected VariantRef::Object at row {row}");
        };
        assert!(matches!(obj.get(b"a_first"), Some(VariantRef::Bool(true))));
        assert!(matches!(obj.get(b"z_last"), Some(VariantRef::Int64(999))));
    };

    for (got_sch, bs) in roundtrip_both(sch.clone(), &batch) {
        assert_eq!(got_sch, sch);
        let b = &bs[0];
        for col_idx in [1usize, 2] {
            let c = &b.columns[col_idx];
            assert_eq!(c.logical_type, LogicalType::Variant);
            assert_eq!(c.slice_row_typed_scalar(0), ScalarValue::Int32(42));
            assert_eq!(
                c.slice_row_typed_scalar(1),
                ScalarValue::Utf8(String::from("hello union world!"))
            );
            assert!(!c.is_valid(2));
            assert_eq!(c.slice_row_typed_scalar(3), ScalarValue::Float64(3.25));
            assert_obj_row(c, 4);
            let ColumnData::Variant(vc) = &c.data else {
                panic!("expected Variant column");
            };
            let Some(VariantRef::Array(arr)) = vc.value_ref(5) else {
                panic!("expected VariantRef::Array at row 5");
            };
            assert_eq!(arr.len(), 2);
            assert!(matches!(arr.get(0), Some(VariantRef::Int32(10))));
            assert!(matches!(arr.get(1), Some(VariantRef::Int32(20))));
        }

        // Second round-trip directly from decoded Variant columns back to Sparse & Dense Union!
        let re_bytes = write_with_schema(
            sch.clone(),
            core::slice::from_ref(b),
            ArrowWriteOptions {
                format: ArrowFormat::Stream,
                ..ArrowWriteOptions::default()
            },
        );
        let (re_sch, re_bs) =
            read_arrow_stream(re_bytes.as_slice(), ArrowReadOptions::default()).unwrap();
        assert_eq!(re_sch, sch);
        assert_eq!(re_bs[0].raw_len, 6);
    }

    // Predicate pushdown (`row_id == 4`) on Union columns
    let file_bytes = write_with_schema(
        sch,
        core::slice::from_ref(&batch),
        ArrowWriteOptions {
            format: ArrowFormat::File,
            ..ArrowWriteOptions::default()
        },
    );
    let src = ArrowFileSource::from_shared(Arc::from(file_bytes), ArrowReadOptions::default())
        .unwrap()
        .with_predicates(vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(4)),
        }]);
    let mut out = Vec::new();
    src.for_each_batch::<core::convert::Infallible>(&NeverCancel, |vb| {
        out.push(vb.clone());
        Ok(())
    })
    .unwrap()
    .unwrap();
    assert_eq!(out.len(), 1);
    assert_eq!(out[0].len(), 1);
    assert_obj_row(&out[0].columns[1], 0);
}

#[test]
fn run_end_encoded_i16_i32_i64_and_nested_roundtrip() {
    let ree = |re_ty: ArrowType, val_ty: ArrowType| ArrowType::RunEndEncoded {
        run_ends: Box::new(req_field("run_ends", re_ty)),
        values: Box::new(field("values", val_ty)),
    };
    let sch = schema(vec![
        field("ree16_i64", ree(ArrowType::Int16, ArrowType::Int64)),
        field("ree32_str", ree(ArrowType::Int32, ArrowType::Utf8View)),
        field("ree64_f64", ree(ArrowType::Int64, ArrowType::Float64)),
        field(
            "ree32_list",
            ree(
                ArrowType::Int32,
                ArrowType::List(Box::new(field("item", ArrowType::Int32))),
            ),
        ),
        field(
            "ree32_struct",
            ree(
                ArrowType::Int32,
                ArrowType::Struct(vec![
                    field("k", ArrowType::Int32),
                    field("v", ArrowType::Utf8View),
                ]),
            ),
        ),
    ]);

    let c0 = ColumnVector::try_from_scalars(
        LogicalType::Int64,
        &[
            ScalarValue::Int64(7),
            ScalarValue::Int64(7),
            ScalarValue::Int64(7),
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Int64(99),
            ScalarValue::Int64(7),
        ],
    )
    .unwrap();
    let c1 = utf8_col(&[
        Some("long_repeated_run_string_value"),
        Some("long_repeated_run_string_value"),
        Some("x"),
        Some("x"),
        None,
        Some("y"),
        Some("y"),
    ]);
    // Test -0.0 vs +0.0 bitwise distinction in RLE!
    let c2 = ColumnVector::new(
        LogicalType::Float64,
        ColumnData::FlatF64(vec![-0.0, -0.0, 0.0, 1.5, 1.5, 1.5, -2.5]),
    );
    let c3 = ColumnVector::try_from_scalars(
        LogicalType::List(Box::new(LogicalType::Int32)),
        &[
            ScalarValue::List(vec![ScalarValue::Int32(1), ScalarValue::Int32(2)]),
            ScalarValue::List(vec![ScalarValue::Int32(1), ScalarValue::Int32(2)]),
            ScalarValue::List(vec![]),
            ScalarValue::Null,
            ScalarValue::List(vec![ScalarValue::Int32(9)]),
            ScalarValue::List(vec![ScalarValue::Int32(9)]),
            ScalarValue::List(vec![ScalarValue::Int32(9)]),
        ],
    )
    .unwrap();
    let st_ty = LogicalType::Struct(Arc::from([
        (Box::from("k"), LogicalType::Int32),
        (Box::from("v"), LogicalType::Utf8),
    ]));
    let mk_st = |k: i32, v: &str| {
        ScalarValue::Struct(vec![
            (Box::from("k"), ScalarValue::Int32(k)),
            (Box::from("v"), ScalarValue::Utf8(String::from(v))),
        ])
    };
    let c4 = ColumnVector::try_from_scalars(
        st_ty,
        &[
            mk_st(1, "a"),
            mk_st(1, "a"),
            mk_st(2, "b"),
            mk_st(2, "b"),
            mk_st(2, "b"),
            ScalarValue::Null,
            mk_st(1, "a"),
        ],
    )
    .unwrap();

    let batch = VectorBatch::dense(vec![c0, c1, c2, c3, c4], 7, 0);
    for (_, bs) in assert_roundtrip_eq(&sch, &batch) {
        let ColumnData::FlatF64(fs) = &bs[0].columns[2].data else {
            panic!("expected FlatF64");
        };
        assert_eq!(fs[0].to_bits(), (-0.0f64).to_bits());
        assert_eq!(fs[1].to_bits(), (-0.0f64).to_bits());
        assert_eq!(fs[2].to_bits(), (0.0f64).to_bits());
    }

    // Empty 0-row REE round-trip
    let empty_batch = VectorBatch::new_with_schema(&sch.logical_types(), 0);
    let [(_, e_fb), (_, e_sb)] = roundtrip_both(sch, &empty_batch);
    assert_eq!(e_fb[0].raw_len, 0);
    assert_eq!(e_sb[0].raw_len, 0);
}

#[test]
fn anti_dos_nesting_depth_62_ok_63_rejected() {
    let make_nested = |depth: usize| {
        let mut f = field("leaf", ArrowType::Int32);
        for _ in 0..depth {
            f = field("item", ArrowType::FixedSizeList(Box::new(f), 1));
        }
        schema(vec![f])
    };

    // Exactly depth == MAX_NESTING_DEPTH (62) must succeed!
    let ok_schema = make_nested(usize::from(MAX_NESTING_DEPTH));
    let mut fb = FbBuilder::new();
    let mut ok_stream = Vec::new();
    enc_msg(
        encode_schema_message(&mut fb, &ok_schema, &[]),
        &[],
        &mut ok_stream,
    );
    ok_stream.extend_from_slice(&[0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0]);
    let (decoded, batches) =
        read_arrow_stream(ok_stream.as_slice(), ArrowReadOptions::default()).unwrap();
    assert_eq!(decoded, ok_schema);
    assert!(batches.is_empty());

    // Depth == MAX_NESTING_DEPTH + 1 (63) must be rejected on both write and read!
    let too_deep = make_nested(usize::from(MAX_NESTING_DEPTH) + 1);
    let mut w = ArrowBatchWriter::new(ArrowWriteOptions::default());
    assert!(
        w.begin_arrow_schema(too_deep.clone(), &mut Vec::new())
            .is_err()
    );
    let mut bad_stream = Vec::new();
    enc_msg(
        encode_schema_message(&mut fb, &too_deep, &[]),
        &[],
        &mut bad_stream,
    );
    assert_corrupt(&bad_stream);
}

#[test]
fn anti_dos_ree_bombs_and_malformed_run_ends() {
    let ree_schema = |val_ty| {
        schema(vec![field(
            "r",
            ArrowType::RunEndEncoded {
                run_ends: Box::new(req_field("run_ends", ArrowType::Int32)),
                values: Box::new(field("values", val_ty)),
            },
        )])
    };
    let i64_ree = ree_schema(ArrowType::Int64);

    // 1. Run-end explosion bomb: 1 run expanding to 100_000_000 rows (800 MB) under 64 KiB cap!
    assert_oom_64k(&raw_stream(
        &i64_ree,
        100_000_000,
        &[(100_000_000, 0), (1, 0), (1, 0)],
        &[
            &[],
            &100_000_000i32.to_le_bytes(),
            &[],
            &42i64.to_le_bytes(),
        ],
    ));

    // 2. Nested List REE bomb: 1 list of 1,000 ints repeated 5,000 times = 5M ints (20 MB) under 64 KiB cap!
    let list_ree = ree_schema(ArrowType::List(Box::new(field("item", ArrowType::Int32))));
    let elems: Vec<u8> = (0..1000i32).flat_map(i32::to_le_bytes).collect();
    let loffs: Vec<u8> = [0i32, 1000]
        .into_iter()
        .flat_map(i32::to_le_bytes)
        .collect();
    assert_oom_64k(&raw_stream(
        &list_ree,
        5_000,
        &[(5_000, 0), (1, 0), (1, 0), (1000, 0)],
        &[&[], &5_000i32.to_le_bytes(), &[], &loffs, &[], &elems],
    ));

    // 3. Non-monotonic, duplicate, zero, negative, short, and overlong run_ends -> Corrupt!
    for &(rows, ends) in &[
        (5i64, &[3i32, 2][..]),
        (5, &[3, 3]),
        (5, &[0, 5]),
        (5, &[-1, 5]),
        (5, &[3]),
        (5, &[6]),
    ] {
        let re_bytes: Vec<u8> = ends.iter().flat_map(|e| e.to_le_bytes()).collect();
        let val_bytes: Vec<u8> = ends.iter().flat_map(|_| 1i64.to_le_bytes()).collect();
        let n = ends.len() as i64;
        assert_corrupt(&raw_stream(
            &i64_ree,
            rows,
            &[(rows, 0), (n, 0), (n, 0)],
            &[&[], &re_bytes, &[], &val_bytes],
        ));
    }

    // 4. Null inside run_ends -> Corrupt!
    assert_corrupt(&raw_stream(
        &i64_ree,
        3,
        &[(3, 0), (1, 1), (1, 0)],
        &[&[0u8], &3i32.to_le_bytes(), &[], &1i64.to_le_bytes()],
    ));
}

#[test]
fn anti_dos_union_bounds_and_aliasing_bomb() {
    let dense_schema = schema(vec![field(
        "u",
        ArrowType::Union {
            mode: ArrowUnionMode::Dense,
            type_ids: vec![1, 3],
            fields: vec![field("s", ArrowType::Utf8), field("i", ArrowType::Int32)],
        },
    )]);

    // 1-3. Negative type_id, unmapped type_id, dense offset -1 and OOB 1 -> Corrupt
    for (tid, off) in [(0xFFu8, 0i32), (2, 0), (1, -1), (1, 1)] {
        assert_corrupt(&raw_stream(
            &dense_schema,
            1,
            &[(1, 0), (1, 0), (0, 0)],
            &[
                &[tid],
                &off.to_le_bytes(),
                &[],
                &[0, 0, 0, 0, 1, 0, 0, 0],
                b"a",
                &[],
                &[],
            ],
        ));
    }

    // 4. Dense aliasing bomb: 200 rows all pointing to offset 0 of a 1024-byte string (200 KiB > 64 KiB cap)
    let big_str = vec![b'A'; 1024];
    let str_offs: Vec<u8> = [0i32, 1024]
        .into_iter()
        .flat_map(i32::to_le_bytes)
        .collect();
    assert_oom_64k(&raw_stream(
        &dense_schema,
        200,
        &[(200, 0), (1, 0), (0, 0)],
        &[&[1u8; 200], &[0u8; 800], &[], &str_offs, &big_str, &[], &[]],
    ));

    // 5. Sparse union child length mismatch -> Corrupt
    let sparse_schema = schema(vec![field(
        "u",
        ArrowType::Union {
            mode: ArrowUnionMode::Sparse,
            type_ids: vec![0, 1],
            fields: vec![field("a", ArrowType::Int32), field("b", ArrowType::Int32)],
        },
    )]);
    assert_corrupt(&raw_stream(
        &sparse_schema,
        2,
        &[(2, 0), (2, 0), (1, 0)],
        &[
            &[0u8, 0u8],
            &[],
            &[1, 0, 0, 0, 2, 0, 0, 0],
            &[],
            &[3, 0, 0, 0],
        ],
    ));
}

#[test]
fn anti_dos_fixed_size_and_schema_validation_rejections() {
    // 1-3. FixedSizeBinary/FixedSizeList multiplication overflows & truncation/child-len mismatches
    let fsb_schema = schema(vec![field("b", ArrowType::FixedSizeBinary(16))]);
    let fsl_schema = |n| {
        schema(vec![field(
            "l",
            ArrowType::FixedSizeList(Box::new(field("item", ArrowType::Int32)), n),
        )])
    };
    for ovf in [
        raw_stream(&fsb_schema, i64::MAX / 4, &[(i64::MAX / 4, 0)], &[&[], &[]]),
        raw_stream(
            &fsl_schema(1000),
            i64::MAX / 2,
            &[(i64::MAX / 2, 0), (0, 0)],
            &[&[], &[], &[]],
        ),
    ] {
        assert!(matches!(
            read_arrow_stream(ovf.as_slice(), ArrowReadOptions::default()),
            Err(ArrowError::OutOfMemory | ArrowError::Corrupt(_))
        ));
    }
    assert_corrupt(&raw_stream(&fsb_schema, 2, &[(2, 0)], &[&[], &[0u8; 31]]));
    assert_corrupt(&raw_stream(
        &fsl_schema(3),
        2,
        &[(2, 0), (5, 0)],
        &[&[], &[], &[0u8; 20]],
    ));

    // 4. Schema validation rejections
    let invalid_types = [
        ArrowType::FixedSizeBinary(-1),
        ArrowType::FixedSizeList(Box::new(field("item", ArrowType::Int32)), -2),
        ArrowType::Time32(TimeUnit::Microsecond),
        ArrowType::Time64(TimeUnit::Second),
        ArrowType::Decimal256 {
            precision: 0,
            scale: 0,
        },
        ArrowType::Decimal256 {
            precision: 77,
            scale: 0,
        },
        ArrowType::Map {
            entries: Box::new(field("entries", ArrowType::Int32)),
            keys_sorted: false,
        },
        ArrowType::Union {
            mode: ArrowUnionMode::Sparse,
            type_ids: vec![1, 1],
            fields: vec![field("a", ArrowType::Int32), field("b", ArrowType::Int64)],
        },
        ArrowType::Union {
            mode: ArrowUnionMode::Dense,
            type_ids: vec![128],
            fields: vec![field("a", ArrowType::Int32)],
        },
        ArrowType::RunEndEncoded {
            run_ends: Box::new(field("run_ends", ArrowType::UInt32)),
            values: Box::new(field("values", ArrowType::Int64)),
        },
    ];

    let mut fb = FbBuilder::new();
    for bad_ty in invalid_types {
        let bad_sch = schema(vec![field("x", bad_ty)]);
        let mut w = ArrowBatchWriter::new(ArrowWriteOptions::default());
        assert!(
            w.begin_arrow_schema(bad_sch.clone(), &mut Vec::new())
                .is_err(),
            "writer should reject {bad_sch:?}"
        );
        let mut s = Vec::new();
        enc_msg(encode_schema_message(&mut fb, &bad_sch, &[]), &[], &mut s);
        let res = read_arrow_stream(s.as_slice(), ArrowReadOptions::default());
        assert!(
            matches!(
                res,
                Err(ArrowError::Corrupt(_) | ArrowError::Unsupported(_))
            ),
            "reader should reject {bad_sch:?}, got {res:?}"
        );
    }

    // 5. Decimal256 VariantRef exact check on value fitting in i128
    let mut raw = Vec::new();
    variant_enc::encode_decimal16(&mut raw, 12345, 2);
    assert!(matches!(
        VariantRef::decode(&[0x01, 0x00, 0x00], &raw),
        Some(VariantRef::Decimal16 {
            value: 12345,
            scale: 2
        })
    ));
    let _ = VariantColumn::new();
}
