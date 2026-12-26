//! Comprehensive IPC File & Stream round-trip and anti-DoS tests for all Arrow IPC types.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::{InlineExecutor, IoError, NeverCancel, OwnedReadAt, ReadAt};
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
    schema: ArrowSchema,
    batch: &VectorBatch<'_>,
) -> (
    (ArrowSchema, Vec<VectorBatch<'static>>),
    (ArrowSchema, Vec<VectorBatch<'static>>),
) {
    let file_bytes = write_with_schema(
        schema.clone(),
        core::slice::from_ref(batch),
        ArrowWriteOptions {
            format: ArrowFormat::File,
            ..ArrowWriteOptions::default()
        },
    );
    let stream_bytes = write_with_schema(
        schema,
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
    (f_res, s_res)
}

/// Non-slice `ReadAt` wrapper to exercise the scattered read path (`BodyView::Scat`).
struct UnsharedReadAt(Vec<u8>);

impl ReadAt for UnsharedReadAt {
    fn len(&self) -> u64 {
        self.0.len() as u64
    }
    fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), IoError> {
        let o = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
        let end = o.checked_add(dst.len()).ok_or(IoError::UnexpectedEof)?;
        let src = self.0.get(o..end).ok_or(IoError::UnexpectedEof)?;
        dst.copy_from_slice(src);
        Ok(())
    }
}

fn enc_msg(fb_bytes: &[u8], body: &[u8], out: &mut Vec<u8>) {
    let pad = (8 + fb_bytes.len()).wrapping_neg() & 7;
    out.extend_from_slice(&IPC_CONTINUATION.to_le_bytes());
    out.extend_from_slice(&((fb_bytes.len() + pad) as i32).to_le_bytes());
    out.extend_from_slice(fb_bytes);
    out.resize(out.len() + pad, 0);
    out.extend_from_slice(body);
}

fn raw_stream(schema: &ArrowSchema, length: i64, nodes: &[(i64, i64)], bufs: &[&[u8]]) -> Vec<u8> {
    let mut fb = FbBuilder::new();
    let mut out = Vec::new();
    let sm = encode_schema_message(&mut fb, schema, &[]);
    enc_msg(sm, &[], &mut out);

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
    let schema = ArrowSchema {
        fields: vec![
            field("d64", ArrowType::Date64),
            field("t32_s", ArrowType::Time32(TimeUnit::Second)),
            field("t32_ms", ArrowType::Time32(TimeUnit::Millisecond)),
            field("t64_us", ArrowType::Time64(TimeUnit::Microsecond)),
            field("t64_ns", ArrowType::Time64(TimeUnit::Nanosecond)),
            field("dur_s", ArrowType::Duration(TimeUnit::Second)),
            field("dur_ms", ArrowType::Duration(TimeUnit::Millisecond)),
            field("dur_us", ArrowType::Duration(TimeUnit::Microsecond)),
            field("dur_ns", ArrowType::Duration(TimeUnit::Nanosecond)),
        ],
        big_endian: false,
    };

    let mut bm = ValidityBitmap::all_valid(3);
    bm.set_null(1);

    let batch = VectorBatch::dense(
        vec![
            ColumnVector::with_validity(
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Millisecond,
                    tz_id: 0,
                },
                ColumnData::FlatI64(vec![-86_400_000, 0, 1_700_000_000_000]),
                Some(bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Int32,
                ColumnData::FlatI32(vec![3600, 0, 86_399]),
                Some(bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Int32,
                ColumnData::FlatI32(vec![12_345, 0, 86_399_999]),
                Some(bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1_000_000, 0, 86_399_999_999]),
                Some(bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1_000_000_000, 0, 86_399_999_999_999]),
                Some(bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![-60, 0, 3600]),
                Some(bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![-1500, 0, 2500]),
                Some(bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![-999_999, 0, 42_000_000]),
                Some(bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![i64::MIN / 2, 0, i64::MAX / 2]),
                Some(bm),
            ),
        ],
        3,
        0,
    );

    let ((fsch, fbs), (ssch, sbs)) = roundtrip_both(schema.clone(), &batch);
    for (sch, bs) in [(fsch, fbs), (ssch, sbs)] {
        assert_eq!(sch, schema);
        assert_eq!(bs.len(), 1);
        let b = &bs[0];
        assert_eq!(b.raw_len, 3);
        for c in 0..schema.fields.len() {
            assert!(b.columns[c].is_valid(0));
            assert!(!b.columns[c].is_valid(1));
            assert!(b.columns[c].is_valid(2));
            assert_eq!(
                b.columns[c].slice_row_typed_scalar(0),
                batch.columns[c].slice_row_typed_scalar(0)
            );
            assert_eq!(
                b.columns[c].slice_row_typed_scalar(2),
                batch.columns[c].slice_row_typed_scalar(2)
            );
        }
    }
}

#[test]
fn fixed_size_binary_inline_outline_zero_and_scattered_roundtrip() {
    let schema = ArrowSchema {
        fields: vec![
            field("id", ArrowType::Int64),
            field("fsb0", ArrowType::FixedSizeBinary(0)),
            field("fsb4", ArrowType::FixedSizeBinary(4)),
            field("fsb12", ArrowType::FixedSizeBinary(12)),
            field("fsb16", ArrowType::FixedSizeBinary(16)),
            field("fsb32", ArrowType::FixedSizeBinary(32)),
        ],
        big_endian: false,
    };

    let c_id = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10, 20, 30]));
    let c0 = ColumnVector::try_from_scalars(
        LogicalType::Binary,
        &[
            ScalarValue::Binary(vec![]),
            ScalarValue::Null,
            ScalarValue::Binary(vec![]),
        ],
    )
    .unwrap();
    let c4 = ColumnVector::try_from_scalars(
        LogicalType::Binary,
        &[
            ScalarValue::Binary(vec![1, 2, 3, 4]),
            ScalarValue::Null,
            ScalarValue::Binary(vec![0xDE, 0xAD, 0xBE, 0xEF]),
        ],
    )
    .unwrap();
    let c12 = ColumnVector::try_from_scalars(
        LogicalType::Binary,
        &[
            ScalarValue::Binary((0u8..12).collect()),
            ScalarValue::Null,
            ScalarValue::Binary((12u8..24).collect()),
        ],
    )
    .unwrap();
    let c16 = ColumnVector::try_from_scalars(
        LogicalType::Binary,
        &[
            ScalarValue::Binary((100u8..116).collect()),
            ScalarValue::Null,
            ScalarValue::Binary((200u8..216).collect()),
        ],
    )
    .unwrap();
    let c32 = ColumnVector::try_from_scalars(
        LogicalType::Binary,
        &[
            ScalarValue::Binary((0u8..32).collect()),
            ScalarValue::Null,
            ScalarValue::Binary((32u8..64).collect()),
        ],
    )
    .unwrap();
    let batch = VectorBatch::dense(vec![c_id, c0, c4, c12, c16, c32], 3, 0);

    let ((fsch, fbs), (ssch, sbs)) = roundtrip_both(schema.clone(), &batch);
    for (sch, bs) in [(fsch, fbs), (ssch, sbs)] {
        assert_eq!(sch, schema);
        for c in 0..6 {
            for r in 0..3 {
                assert_eq!(
                    bs[0].columns[c].slice_row_typed_scalar(r),
                    batch.columns[c].slice_row_typed_scalar(r),
                    "mismatch col {c} row {r}"
                );
            }
        }
    }

    // Exercise scattered non-shared ReadAt + predicate pushdown (`id == 30`) on FixedSizeBinary!
    let file_bytes = write_with_schema(
        schema,
        core::slice::from_ref(&batch),
        ArrowWriteOptions {
            format: ArrowFormat::File,
            compression: ArrowCompression::Lz4Frame,
            ..ArrowWriteOptions::default()
        },
    );
    let src = ArrowFileSource::new(
        Arc::new(UnsharedReadAt(file_bytes)),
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
    let i256_max: [u8; 32] = {
        let mut b = [0xFFu8; 32];
        b[31] = 0x7F;
        b
    };
    let i256_min: [u8; 32] = {
        let mut b = [0x00u8; 32];
        b[31] = 0x80;
        b
    };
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

    let schema = ArrowSchema {
        fields: vec![
            field(
                "d256_pos_scale",
                ArrowType::Decimal256 {
                    precision: 76,
                    scale: 10,
                },
            ),
            field(
                "d256_zero_scale",
                ArrowType::Decimal256 {
                    precision: 76,
                    scale: 0,
                },
            ),
            field(
                "d256_neg_scale",
                ArrowType::Decimal256 {
                    precision: 76,
                    scale: -3,
                },
            ),
            field(
                "d256_huge_scale",
                ArrowType::Decimal256 {
                    precision: 76,
                    scale: 50,
                },
            ),
        ],
        big_endian: false,
    };

    let big_pos = "123456789012345678901234567890123456789012345678901234567890123456.1234567890";
    let big_neg = "-98765432109876543210987654321098765432109876543210987654321098765.0000000001";
    let huge_scale_s = "0.00000000000000000000000000000000000000000000000042";

    let c0 = ColumnVector::try_from_scalars(
        LogicalType::Utf8,
        &[
            ScalarValue::Utf8(String::from("123.4500000000")), // fits in i128!
            ScalarValue::Null,
            ScalarValue::Utf8(String::from(big_pos)),
            ScalarValue::Utf8(String::from(big_neg)),
        ],
    )
    .unwrap();
    let c1 = ColumnVector::try_from_scalars(
        LogicalType::Utf8,
        &[
            ScalarValue::Utf8(max_str.clone()),
            ScalarValue::Null,
            ScalarValue::Utf8(min_str.clone()),
            ScalarValue::Utf8(String::from("0")),
        ],
    )
    .unwrap();
    let c2 = ColumnVector::try_from_scalars(
        LogicalType::Utf8,
        &[
            ScalarValue::Utf8(String::from("42000")),
            ScalarValue::Null,
            ScalarValue::Utf8(String::from(
                "12345678901234567890123456789012345678901234567890000",
            )),
            ScalarValue::Utf8(String::from("-9000")),
        ],
    )
    .unwrap();
    let c3 = ColumnVector::try_from_scalars(
        LogicalType::Utf8,
        &[
            ScalarValue::Utf8(String::from(huge_scale_s)),
            ScalarValue::Null,
            ScalarValue::Utf8(String::from(
                "0.00000000000000000000000000000000000000000000000000",
            )),
            ScalarValue::Utf8(String::from(
                "-12345678901234567890.12345678901234567890123456789012345678901234567890",
            )),
        ],
    )
    .unwrap();

    let batch = VectorBatch::dense(vec![c0, c1, c2, c3], 4, 0);
    let ((fsch, fbs), (ssch, sbs)) = roundtrip_both(schema.clone(), &batch);

    for (sch, bs) in [(fsch, fbs), (ssch, sbs)] {
        assert_eq!(sch, schema);
        let b = &bs[0];
        assert_eq!(b.columns[0].logical_type, LogicalType::Variant);
        // Row 0 of c0 fits in i128 -> decoded as exact Decimal128 in Variant!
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

        // Exact i256::MAX and i256::MIN!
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

        // Negative scale and huge scale (>38)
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
            schema.clone(),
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
        fields: vec![field(
            "d",
            ArrowType::Decimal256 {
                precision: 76,
                scale: 0,
            },
        )],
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
    let fsl_i32 = ArrowType::FixedSizeList(Box::new(field("item", ArrowType::Int32)), 3);
    let fsl_zero = ArrowType::FixedSizeList(Box::new(field("item", ArrowType::Utf8)), 0);
    let fsl_nested = ArrowType::FixedSizeList(
        Box::new(field(
            "inner",
            ArrowType::FixedSizeList(Box::new(field("el", ArrowType::Int64)), 2),
        )),
        2,
    );
    let schema = ArrowSchema {
        fields: vec![
            field("f3", fsl_i32),
            field("f0", fsl_zero),
            field("fnest", fsl_nested),
        ],
        big_endian: false,
    };

    let mut bm = ValidityBitmap::all_valid(3);
    bm.set_null(1);

    let c_f3 = ColumnVector::with_validity(
        LogicalType::List(Box::new(LogicalType::Int32)),
        ColumnData::List {
            offsets: vec![0, 3, 6, 9],
            values: Box::new(ColumnVector::new(
                LogicalType::Int32,
                ColumnData::FlatI32(vec![1, 2, 3, 0, 0, 0, 7, 8, 9]),
            )),
        },
        Some(bm.clone()),
    );
    let c_f0 = ColumnVector::with_validity(
        LogicalType::List(Box::new(LogicalType::Utf8)),
        ColumnData::List {
            offsets: vec![0, 0, 0, 0],
            values: Box::new(ColumnVector::try_from_scalars(LogicalType::Utf8, &[]).unwrap()),
        },
        Some(bm.clone()),
    );
    let inner_col = ColumnVector::new(
        LogicalType::List(Box::new(LogicalType::Int64)),
        ColumnData::List {
            offsets: vec![0, 2, 4, 6, 8, 10, 12],
            values: Box::new(ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![10, 20, 30, 40, 0, 0, 0, 0, 50, 60, 70, 80]),
            )),
        },
    );
    let c_fnest = ColumnVector::with_validity(
        LogicalType::List(Box::new(LogicalType::List(Box::new(LogicalType::Int64)))),
        ColumnData::List {
            offsets: vec![0, 2, 4, 6],
            values: Box::new(inner_col),
        },
        Some(bm),
    );
    let batch = VectorBatch::dense(vec![c_f3, c_f0, c_fnest], 3, 0);

    let ((fsch, fbs), (ssch, sbs)) = roundtrip_both(schema.clone(), &batch);
    for (sch, bs) in [(fsch, fbs), (ssch, sbs)] {
        assert_eq!(sch, schema);
        let b = &bs[0];
        for c in 0..3 {
            assert!(b.columns[c].is_valid(0));
            assert!(!b.columns[c].is_valid(1));
            assert!(b.columns[c].is_valid(2));
            assert_eq!(
                b.columns[c].slice_row_typed_scalar(0),
                batch.columns[c].slice_row_typed_scalar(0)
            );
            assert_eq!(
                b.columns[c].slice_row_typed_scalar(2),
                batch.columns[c].slice_row_typed_scalar(2)
            );
        }
    }
}

#[test]
fn map_sorted_and_unsorted_roundtrip() {
    let entries_kv = |k: ArrowType, v: ArrowType| ArrowField {
        name: String::from("entries"),
        data_type: ArrowType::Struct(vec![
            ArrowField {
                name: String::from("key"),
                data_type: k,
                nullable: false,
                dictionary: None,
            },
            field("value", v),
        ]),
        nullable: false,
        dictionary: None,
    };
    let schema = ArrowSchema {
        fields: vec![
            field(
                "m_unsorted",
                ArrowType::Map {
                    entries: Box::new(entries_kv(ArrowType::Utf8, ArrowType::Int64)),
                    keys_sorted: false,
                },
            ),
            field(
                "m_sorted",
                ArrowType::Map {
                    entries: Box::new(entries_kv(
                        ArrowType::Int32,
                        ArrowType::Struct(vec![
                            field("ok", ArrowType::Bool),
                            field("tag", ArrowType::Utf8),
                        ]),
                    )),
                    keys_sorted: true,
                },
            ),
        ],
        big_endian: false,
    };

    let mut m_bm = ValidityBitmap::all_valid(3);
    m_bm.set_null(2);
    let mut v_bm = ValidityBitmap::all_valid(3);
    v_bm.set_null(1);

    let keys0 = ColumnVector::try_from_scalars(
        LogicalType::Utf8,
        &[
            ScalarValue::Utf8(String::from("b")),
            ScalarValue::Utf8(String::from("a")),
            ScalarValue::Utf8(String::from("c")),
        ],
    )
    .unwrap();
    let vals0 = ColumnVector::with_validity(
        LogicalType::Int64,
        ColumnData::FlatI64(vec![10, 0, 30]),
        Some(v_bm),
    );
    let entries0 = ColumnVector::new(
        LogicalType::Struct(Arc::from([
            (Box::from("key"), LogicalType::Utf8),
            (Box::from("value"), LogicalType::Int64),
        ])),
        ColumnData::Struct {
            fields: vec![(Box::from("key"), keys0), (Box::from("value"), vals0)],
            len: 3,
        },
    );
    let col0 = ColumnVector::with_validity(
        LogicalType::List(Box::new(entries0.logical_type.clone())),
        ColumnData::List {
            offsets: vec![0, 2, 3, 3], // row0: 2 entries, row1: 1 entry, row2: null
            values: Box::new(entries0),
        },
        Some(m_bm),
    );

    let keys1 = ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(vec![1, 2]));
    let nested_val = ColumnVector::new(
        LogicalType::Struct(Arc::from([
            (Box::from("ok"), LogicalType::Bool),
            (Box::from("tag"), LogicalType::Utf8),
        ])),
        ColumnData::Struct {
            fields: vec![
                (
                    Box::from("ok"),
                    ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(vec![1, 0])),
                ),
                (
                    Box::from("tag"),
                    ColumnVector::try_from_scalars(
                        LogicalType::Utf8,
                        &[
                            ScalarValue::Utf8(String::from("alpha")),
                            ScalarValue::Utf8(String::from("beta")),
                        ],
                    )
                    .unwrap(),
                ),
            ],
            len: 2,
        },
    );
    let entries1 = ColumnVector::new(
        LogicalType::Struct(Arc::from([
            (Box::from("key"), LogicalType::Int32),
            (Box::from("value"), nested_val.logical_type.clone()),
        ])),
        ColumnData::Struct {
            fields: vec![(Box::from("key"), keys1), (Box::from("value"), nested_val)],
            len: 2,
        },
    );
    let col1 = ColumnVector::new(
        LogicalType::List(Box::new(entries1.logical_type.clone())),
        ColumnData::List {
            offsets: vec![0, 0, 2, 2], // row0: empty map, row1: 2 entries, row2: empty map
            values: Box::new(entries1),
        },
    );

    let batch = VectorBatch::dense(vec![col0, col1], 3, 0);
    let ((fsch, fbs), (ssch, sbs)) = roundtrip_both(schema.clone(), &batch);
    for (sch, bs) in [(fsch, fbs), (ssch, sbs)] {
        assert_eq!(sch, schema);
        for c in 0..2 {
            for r in 0..3 {
                assert_eq!(
                    bs[0].columns[c].slice_row_typed_scalar(r),
                    batch.columns[c].slice_row_typed_scalar(r),
                    "Map mismatch col {c} row {r}"
                );
            }
        }
    }
}

#[test]
fn union_sparse_and_dense_custom_type_ids_and_nested_roundtrip() {
    let union_fields = vec![
        field("i", ArrowType::Int32),
        field("s", ArrowType::Utf8),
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
    let schema = ArrowSchema {
        fields: vec![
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
        ],
        big_endian: false,
    };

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

    let ((fsch, fbs), (ssch, sbs)) = roundtrip_both(schema.clone(), &batch);
    for (sch, bs) in [(fsch, fbs), (ssch, sbs)] {
        assert_eq!(sch, schema);
        let b = &bs[0];
        for col_idx in [1usize, 2] {
            assert_eq!(b.columns[col_idx].logical_type, LogicalType::Variant);
            assert_eq!(
                b.columns[col_idx].slice_row_typed_scalar(0),
                ScalarValue::Int32(42)
            );
            assert_eq!(
                b.columns[col_idx].slice_row_typed_scalar(1),
                ScalarValue::Utf8(String::from("hello union world!"))
            );
            assert!(!b.columns[col_idx].is_valid(2));
            assert_eq!(
                b.columns[col_idx].slice_row_typed_scalar(3),
                ScalarValue::Float64(3.25)
            );
            let ColumnData::Variant(vc) = &b.columns[col_idx].data else {
                panic!("expected Variant column");
            };
            let Some(VariantRef::Object(obj)) = vc.value_ref(4) else {
                panic!("expected VariantRef::Object at row 4");
            };
            assert!(matches!(obj.get(b"a_first"), Some(VariantRef::Bool(true))));
            assert!(matches!(obj.get(b"z_last"), Some(VariantRef::Int64(999))));
            let Some(VariantRef::Array(arr)) = vc.value_ref(5) else {
                panic!("expected VariantRef::Array at row 5");
            };
            assert_eq!(arr.len(), 2);
            assert!(matches!(arr.get(0), Some(VariantRef::Int32(10))));
            assert!(matches!(arr.get(1), Some(VariantRef::Int32(20))));
        }

        // Second round-trip directly from decoded Variant columns back to Sparse & Dense Union!
        let re_bytes = write_with_schema(
            schema.clone(),
            core::slice::from_ref(b),
            ArrowWriteOptions {
                format: ArrowFormat::Stream,
                ..ArrowWriteOptions::default()
            },
        );
        let (re_sch, re_bs) =
            read_arrow_stream(re_bytes.as_slice(), ArrowReadOptions::default()).unwrap();
        assert_eq!(re_sch, schema);
        assert_eq!(re_bs[0].raw_len, 6);
    }

    // Predicate pushdown (`row_id == 4`) on Union columns
    let file_bytes = write_with_schema(
        schema,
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
    let ColumnData::Variant(vc) = &out[0].columns[1].data else {
        panic!("expected Variant column");
    };
    let Some(VariantRef::Object(obj)) = vc.value_ref(0) else {
        panic!("expected VariantRef::Object at pushed row");
    };
    assert!(matches!(obj.get(b"a_first"), Some(VariantRef::Bool(true))));
    assert!(matches!(obj.get(b"z_last"), Some(VariantRef::Int64(999))));
}

#[test]
fn run_end_encoded_i16_i32_i64_and_nested_roundtrip() {
    let ree = |re_ty: ArrowType, val_ty: ArrowType| ArrowType::RunEndEncoded {
        run_ends: Box::new(ArrowField {
            name: String::from("run_ends"),
            data_type: re_ty,
            nullable: false,
            dictionary: None,
        }),
        values: Box::new(field("values", val_ty)),
    };
    let schema = ArrowSchema {
        fields: vec![
            field("ree16_i64", ree(ArrowType::Int16, ArrowType::Int64)),
            field("ree32_str", ree(ArrowType::Int32, ArrowType::Utf8)),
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
                        field("v", ArrowType::Utf8),
                    ]),
                ),
            ),
        ],
        big_endian: false,
    };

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
    let c1 = ColumnVector::try_from_scalars(
        LogicalType::Utf8,
        &[
            ScalarValue::Utf8(String::from("long_repeated_run_string_value")),
            ScalarValue::Utf8(String::from("long_repeated_run_string_value")),
            ScalarValue::Utf8(String::from("x")),
            ScalarValue::Utf8(String::from("x")),
            ScalarValue::Null,
            ScalarValue::Utf8(String::from("y")),
            ScalarValue::Utf8(String::from("y")),
        ],
    )
    .unwrap();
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
    let ((fsch, fbs), (ssch, sbs)) = roundtrip_both(schema.clone(), &batch);
    for (sch, bs) in [(fsch, fbs), (ssch, sbs)] {
        assert_eq!(sch, schema);
        let b = &bs[0];
        assert_eq!(b.raw_len, 7);
        for c in 0..5 {
            for r in 0..7 {
                assert_eq!(
                    b.columns[c].slice_row_typed_scalar(r),
                    batch.columns[c].slice_row_typed_scalar(r),
                    "REE mismatch col {c} row {r}"
                );
            }
        }
        // Confirm -0.0 and +0.0 sign bits preserved!
        let ColumnData::FlatF64(fs) = &b.columns[2].data else {
            panic!("expected FlatF64");
        };
        assert_eq!(fs[0].to_bits(), (-0.0f64).to_bits());
        assert_eq!(fs[1].to_bits(), (-0.0f64).to_bits());
        assert_eq!(fs[2].to_bits(), (0.0f64).to_bits());
    }

    // Empty 0-row REE round-trip
    let empty_batch = VectorBatch::new_with_schema(&schema.logical_types(), 0);
    let ((_, e_fb), (_, e_sb)) = roundtrip_both(schema, &empty_batch);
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
        ArrowSchema {
            fields: vec![f],
            big_endian: false,
        }
    };

    // Exactly depth == MAX_NESTING_DEPTH (62) must succeed!
    let ok_schema = make_nested(usize::from(MAX_NESTING_DEPTH));
    let mut fb = FbBuilder::new();
    let sm = encode_schema_message(&mut fb, &ok_schema, &[]);
    let mut ok_stream = Vec::new();
    enc_msg(sm, &[], &mut ok_stream);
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

    let sm_deep = encode_schema_message(&mut fb, &too_deep, &[]);
    let mut bad_stream = Vec::new();
    enc_msg(sm_deep, &[], &mut bad_stream);
    let res = read_arrow_stream(bad_stream.as_slice(), ArrowReadOptions::default());
    assert!(matches!(res, Err(ArrowError::Corrupt(_))), "got {res:?}");
}

#[test]
fn anti_dos_ree_bombs_and_malformed_run_ends() {
    let ree_schema = ArrowSchema {
        fields: vec![field(
            "r",
            ArrowType::RunEndEncoded {
                run_ends: Box::new(ArrowField {
                    name: String::from("run_ends"),
                    data_type: ArrowType::Int32,
                    nullable: false,
                    dictionary: None,
                }),
                values: Box::new(field("values", ArrowType::Int64)),
            },
        )],
        big_endian: false,
    };

    // 1. Run-end explosion bomb: 1 run expanding to 100_000_000 rows (800 MB) under 64 KiB cap!
    let bomb = raw_stream(
        &ree_schema,
        100_000_000,
        &[(100_000_000, 0), (1, 0), (1, 0)],
        &[
            &[],
            &100_000_000i32.to_le_bytes(),
            &[],
            &42i64.to_le_bytes(),
        ],
    );
    let res = read_arrow_stream(
        bomb.as_slice(),
        ArrowReadOptions {
            max_buffer_bytes: 64 * 1024,
            ..ArrowReadOptions::default()
        },
    );
    assert!(matches!(res, Err(ArrowError::OutOfMemory)), "got {res:?}");

    // 2. Nested List REE bomb: 1 list of 1,000 ints repeated 5,000 times = 5M ints (20 MB) under 64 KiB cap!
    let list_ree_schema = ArrowSchema {
        fields: vec![field(
            "r",
            ArrowType::RunEndEncoded {
                run_ends: Box::new(ArrowField {
                    name: String::from("run_ends"),
                    data_type: ArrowType::Int32,
                    nullable: false,
                    dictionary: None,
                }),
                values: Box::new(field(
                    "values",
                    ArrowType::List(Box::new(field("item", ArrowType::Int32))),
                )),
            },
        )],
        big_endian: false,
    };
    let mut elems = Vec::with_capacity(4000);
    for i in 0..1000i32 {
        elems.extend_from_slice(&i.to_le_bytes());
    }
    let mut loffs = Vec::new();
    loffs.extend_from_slice(&0i32.to_le_bytes());
    loffs.extend_from_slice(&1000i32.to_le_bytes());
    let list_bomb = raw_stream(
        &list_ree_schema,
        5_000,
        &[(5_000, 0), (1, 0), (1, 0), (1000, 0)],
        &[&[], &5_000i32.to_le_bytes(), &[], &loffs, &[], &elems],
    );
    let res = read_arrow_stream(
        list_bomb.as_slice(),
        ArrowReadOptions {
            max_buffer_bytes: 64 * 1024,
            ..ArrowReadOptions::default()
        },
    );
    assert!(matches!(res, Err(ArrowError::OutOfMemory)), "got {res:?}");

    // 3. Non-monotonic, duplicate, zero, negative, short, and overlong run_ends -> Corrupt!
    let bad_cases: &[(i64, &[i32])] = &[
        (5, &[3, 2]),  // decreasing
        (5, &[3, 3]),  // duplicate (not strictly monotonic)
        (5, &[0, 5]),  // zero run_end
        (5, &[-1, 5]), // negative run_end
        (5, &[3]),     // last run_end < row_count
        (5, &[6]),     // last run_end > row_count
    ];
    for &(rows, ends) in bad_cases {
        let re_bytes: Vec<u8> = ends.iter().flat_map(|e| e.to_le_bytes()).collect();
        let val_bytes: Vec<u8> = ends.iter().flat_map(|_| 1i64.to_le_bytes()).collect();
        let n = ends.len() as i64;
        let stream = raw_stream(
            &ree_schema,
            rows,
            &[(rows, 0), (n, 0), (n, 0)],
            &[&[], &re_bytes, &[], &val_bytes],
        );
        let res = read_arrow_stream(stream.as_slice(), ArrowReadOptions::default());
        assert!(
            matches!(res, Err(ArrowError::Corrupt(_))),
            "expected Corrupt for rows={rows} ends={ends:?}, got {res:?}"
        );
    }

    // 4. Null inside run_ends -> Corrupt!
    let null_re = raw_stream(
        &ree_schema,
        3,
        &[(3, 0), (1, 1), (1, 0)],
        &[&[0u8], &3i32.to_le_bytes(), &[], &1i64.to_le_bytes()],
    );
    assert!(matches!(
        read_arrow_stream(null_re.as_slice(), ArrowReadOptions::default()),
        Err(ArrowError::Corrupt(_))
    ));
}

#[test]
fn anti_dos_union_bounds_and_aliasing_bomb() {
    let dense_schema = ArrowSchema {
        fields: vec![field(
            "u",
            ArrowType::Union {
                mode: ArrowUnionMode::Dense,
                type_ids: vec![1, 3],
                fields: vec![field("s", ArrowType::Utf8), field("i", ArrowType::Int32)],
            },
        )],
        big_endian: false,
    };

    // 1. Negative type_id -> Corrupt
    let neg_tid = raw_stream(
        &dense_schema,
        1,
        &[(1, 0), (1, 0), (0, 0)],
        &[
            &[0xFFu8],
            &0i32.to_le_bytes(),
            &[],
            &[0, 0, 0, 0, 1, 0, 0, 0],
            b"a",
            &[],
            &[],
        ],
    );
    assert!(matches!(
        read_arrow_stream(neg_tid.as_slice(), ArrowReadOptions::default()),
        Err(ArrowError::Corrupt(_))
    ));

    // 2. Unmapped type_id (2 is not in [1, 3]) -> Corrupt
    let bad_tid = raw_stream(
        &dense_schema,
        1,
        &[(1, 0), (1, 0), (0, 0)],
        &[
            &[2u8],
            &0i32.to_le_bytes(),
            &[],
            &[0, 0, 0, 0, 1, 0, 0, 0],
            b"a",
            &[],
            &[],
        ],
    );
    assert!(matches!(
        read_arrow_stream(bad_tid.as_slice(), ArrowReadOptions::default()),
        Err(ArrowError::Corrupt(_))
    ));

    // 3. Dense offset OOB (1 >= child_len 1) and negative offset (-1) -> Corrupt
    for bad_off in [-1i32, 1i32] {
        let s = raw_stream(
            &dense_schema,
            1,
            &[(1, 0), (1, 0), (0, 0)],
            &[
                &[1u8],
                &bad_off.to_le_bytes(),
                &[],
                &[0, 0, 0, 0, 1, 0, 0, 0],
                b"a",
                &[],
                &[],
            ],
        );
        assert!(matches!(
            read_arrow_stream(s.as_slice(), ArrowReadOptions::default()),
            Err(ArrowError::Corrupt(_))
        ));
    }

    // 4. Dense aliasing bomb: 200 rows all pointing to offset 0 of a 1024-byte string (200 KiB > 64 KiB cap)
    let big_str = vec![b'A'; 1024];
    let mut str_offs = Vec::new();
    str_offs.extend_from_slice(&0i32.to_le_bytes());
    str_offs.extend_from_slice(&1024i32.to_le_bytes());
    let tids = vec![1u8; 200];
    let offs = vec![0u8; 200 * 4];
    let alias_bomb = raw_stream(
        &dense_schema,
        200,
        &[(200, 0), (1, 0), (0, 0)],
        &[&tids, &offs, &[], &str_offs, &big_str, &[], &[]],
    );
    let res = read_arrow_stream(
        alias_bomb.as_slice(),
        ArrowReadOptions {
            max_buffer_bytes: 64 * 1024,
            ..ArrowReadOptions::default()
        },
    );
    assert!(matches!(res, Err(ArrowError::OutOfMemory)), "got {res:?}");

    // 5. Sparse union child length mismatch -> Corrupt
    let sparse_schema = ArrowSchema {
        fields: vec![field(
            "u",
            ArrowType::Union {
                mode: ArrowUnionMode::Sparse,
                type_ids: vec![0, 1],
                fields: vec![field("a", ArrowType::Int32), field("b", ArrowType::Int32)],
            },
        )],
        big_endian: false,
    };
    let bad_sparse = raw_stream(
        &sparse_schema,
        2,
        &[(2, 0), (2, 0), (1, 0)], // child b has length 1 != 2!
        &[
            &[0u8, 0u8],
            &[],
            &[1, 0, 0, 0, 2, 0, 0, 0],
            &[],
            &[3, 0, 0, 0],
        ],
    );
    assert!(matches!(
        read_arrow_stream(bad_sparse.as_slice(), ArrowReadOptions::default()),
        Err(ArrowError::Corrupt(_))
    ));
}

#[test]
fn anti_dos_fixed_size_and_schema_validation_rejections() {
    // 1. FixedSizeBinary multiplication overflow (rows = i64::MAX / 4, byte_width = 16)
    let fsb_schema = ArrowSchema {
        fields: vec![field("b", ArrowType::FixedSizeBinary(16))],
        big_endian: false,
    };
    let ovf_fsb = raw_stream(&fsb_schema, i64::MAX / 4, &[(i64::MAX / 4, 0)], &[&[], &[]]);
    assert!(matches!(
        read_arrow_stream(ovf_fsb.as_slice(), ArrowReadOptions::default()),
        Err(ArrowError::OutOfMemory | ArrowError::Corrupt(_))
    ));

    // 2. FixedSizeBinary truncated data buffer
    let trunc_fsb = raw_stream(&fsb_schema, 2, &[(2, 0)], &[&[], &[0u8; 31]]);
    assert!(matches!(
        read_arrow_stream(trunc_fsb.as_slice(), ArrowReadOptions::default()),
        Err(ArrowError::Corrupt(_))
    ));

    // 3. FixedSizeList multiplication overflow and child length mismatch
    let fsl_schema = ArrowSchema {
        fields: vec![field(
            "l",
            ArrowType::FixedSizeList(Box::new(field("item", ArrowType::Int32)), 1000),
        )],
        big_endian: false,
    };
    let ovf_fsl = raw_stream(
        &fsl_schema,
        i64::MAX / 2,
        &[(i64::MAX / 2, 0), (0, 0)],
        &[&[], &[], &[]],
    );
    assert!(matches!(
        read_arrow_stream(ovf_fsl.as_slice(), ArrowReadOptions::default()),
        Err(ArrowError::OutOfMemory | ArrowError::Corrupt(_))
    ));

    let fsl_small = ArrowSchema {
        fields: vec![field(
            "l",
            ArrowType::FixedSizeList(Box::new(field("item", ArrowType::Int32)), 3),
        )],
        big_endian: false,
    };
    let bad_fsl_len = raw_stream(
        &fsl_small,
        2,
        &[(2, 0), (5, 0)], // expected 2 * 3 = 6, got 5
        &[&[], &[], &[0u8; 20]],
    );
    assert!(matches!(
        read_arrow_stream(bad_fsl_len.as_slice(), ArrowReadOptions::default()),
        Err(ArrowError::Corrupt(_))
    ));

    // 4. Schema validation rejections (negative widths, invalid Time unit/bitWidth, bad Decimal256,
    //    bad Map entries, duplicate/OOB Union type_ids, bad REE run_ends)
    let invalid_schemas = vec![
        ArrowSchema {
            fields: vec![field("x", ArrowType::FixedSizeBinary(-1))],
            big_endian: false,
        },
        ArrowSchema {
            fields: vec![field(
                "x",
                ArrowType::FixedSizeList(Box::new(field("item", ArrowType::Int32)), -2),
            )],
            big_endian: false,
        },
        ArrowSchema {
            fields: vec![field("x", ArrowType::Time32(TimeUnit::Microsecond))],
            big_endian: false,
        },
        ArrowSchema {
            fields: vec![field("x", ArrowType::Time64(TimeUnit::Second))],
            big_endian: false,
        },
        ArrowSchema {
            fields: vec![field(
                "x",
                ArrowType::Decimal256 {
                    precision: 0,
                    scale: 0,
                },
            )],
            big_endian: false,
        },
        ArrowSchema {
            fields: vec![field(
                "x",
                ArrowType::Decimal256 {
                    precision: 77,
                    scale: 0,
                },
            )],
            big_endian: false,
        },
        ArrowSchema {
            fields: vec![field(
                "x",
                ArrowType::Map {
                    entries: Box::new(field("entries", ArrowType::Int32)),
                    keys_sorted: false,
                },
            )],
            big_endian: false,
        },
        ArrowSchema {
            fields: vec![field(
                "x",
                ArrowType::Union {
                    mode: ArrowUnionMode::Sparse,
                    type_ids: vec![1, 1],
                    fields: vec![field("a", ArrowType::Int32), field("b", ArrowType::Int64)],
                },
            )],
            big_endian: false,
        },
        ArrowSchema {
            fields: vec![field(
                "x",
                ArrowType::Union {
                    mode: ArrowUnionMode::Dense,
                    type_ids: vec![128],
                    fields: vec![field("a", ArrowType::Int32)],
                },
            )],
            big_endian: false,
        },
        ArrowSchema {
            fields: vec![field(
                "x",
                ArrowType::RunEndEncoded {
                    run_ends: Box::new(field("run_ends", ArrowType::UInt32)),
                    values: Box::new(field("values", ArrowType::Int64)),
                },
            )],
            big_endian: false,
        },
    ];

    let mut fb = FbBuilder::new();
    for bad_sch in invalid_schemas {
        // Writer rejects at begin_arrow_schema
        let mut w = ArrowBatchWriter::new(ArrowWriteOptions::default());
        assert!(
            w.begin_arrow_schema(bad_sch.clone(), &mut Vec::new())
                .is_err(),
            "writer should reject {bad_sch:?}"
        );
        // Reader rejects raw FlatBuffers schema message
        let sm = encode_schema_message(&mut fb, &bad_sch, &[]);
        let mut s = Vec::new();
        enc_msg(sm, &[], &mut s);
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
