//! Comprehensive Apache Avro 1.11.1 OCF conformance and adversarial tests.

use alloc::boxed::Box;
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::{AtomicCancelToken, NeverCancel, OwnedReadAt};
use crate::model::columnar::{
    ColumnVector, LogicalType, ScalarValue, TestBudget, TimeUnit, VARIANT_EMPTY_METADATA,
    VariantSubtreeEncoder, VectorBatch, variant_enc,
};
use crate::model::format::FormatId;
use crate::model::write::FormatBatchWriter;

use super::codec::{encode_decimal_be_minimal, write_bytes, write_zigzag_i32, write_zigzag_i64};
use super::container::{write_avro_block, write_avro_header};
use super::{
    AVRO_MAGIC, AvroBatchWriter, AvroCodec, AvroError, AvroReadOptions, AvroSchema,
    AvroStreamReader, AvroWriteOptions, read_avro_file, read_avro_header, write_avro_file,
};

fn build_raw_ocf(
    schema_json: &str,
    codec: AvroCodec,
    sync: [u8; 16],
    blocks: &[(usize, Vec<u8>)],
    extra_meta: &[(&str, &[u8])],
) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(AVRO_MAGIC);
    write_zigzag_i64((2 + extra_meta.len()) as i64, &mut out);
    write_bytes(b"avro.schema", &mut out);
    write_bytes(schema_json.as_bytes(), &mut out);
    write_bytes(b"avro.codec", &mut out);
    write_bytes(codec.as_str().as_bytes(), &mut out);
    for (k, v) in extra_meta {
        write_bytes(k.as_bytes(), &mut out);
        write_bytes(v, &mut out);
    }
    out.push(0);
    out.extend_from_slice(&sync);
    let mut comp_buf = Vec::new();
    for (count, raw) in blocks {
        write_avro_block(codec, *count, raw, &sync, &mut comp_buf, &mut out).unwrap();
    }
    out
}

fn read_ocf(
    bytes: Vec<u8>,
    opts: AvroReadOptions,
) -> Result<(super::AvroFileMeta, Vec<VectorBatch<'static>>), AvroError> {
    read_avro_file(Arc::new(OwnedReadAt::from_vec(bytes)), opts, &NeverCancel)
}

fn assert_ocf_err(bytes: Vec<u8>, opts: AvroReadOptions) -> AvroError {
    read_ocf(bytes, opts).unwrap_err()
}

fn single_col_ocf(name: &str, ty: LogicalType, vals: &[ScalarValue]) -> Vec<u8> {
    let batch = VectorBatch::dense(
        vec![ColumnVector::try_from_scalars(ty.clone(), vals).unwrap()],
        vals.len(),
        0,
    );
    write_avro_file(&[name], &[ty], &[batch], AvroWriteOptions::default()).unwrap()
}

fn variant_batch(vals: &[ScalarValue]) -> VectorBatch<'static> {
    VectorBatch::dense(
        vec![ColumnVector::try_from_scalars(LogicalType::Variant, vals).unwrap()],
        vals.len(),
        0,
    )
}

fn assert_zero_byte_array_bomb_rejected(sync: [u8; 16], block_counts: &[i64]) {
    let schema = r#"{"type":"record","name":"R","fields":[{"name":"arr","type":{"type":"array","items":"null"}},{"name":"id","type":"int"}]}"#;
    let mut raw = Vec::new();
    for &c in block_counts {
        write_zigzag_i64(c, &mut raw);
    }
    raw.push(0);
    write_zigzag_i32(1, &mut raw);
    let ocf = build_raw_ocf(schema, AvroCodec::Null, sync, &[(1, raw)], &[]);
    let ra: Arc<dyn crate::host::ReadAt> = Arc::new(OwnedReadAt::from_vec(ocf));
    assert!(read_avro_file(Arc::clone(&ra), Default::default(), &NeverCancel).is_err());
    assert!(
        read_avro_file(
            ra,
            AvroReadOptions {
                projection: Some(vec![1]),
                ..Default::default()
            },
            &NeverCancel
        )
        .is_err()
    );
}

fn read_all_rows(bytes: &[u8]) -> (super::AvroFileMeta, Vec<Vec<ScalarValue>>) {
    let (meta, batches) = read_ocf(bytes.to_vec(), AvroReadOptions::default()).unwrap();
    let expected = meta.schema.logical_types();
    let mut rows = Vec::new();
    for b in batches {
        let actual: Vec<_> = b.columns.iter().map(|c| c.logical_type.clone()).collect();
        assert_eq!(actual, expected, "batch schema drifted from header schema");
        for r in 0..b.len() {
            rows.push(
                b.columns
                    .iter()
                    .map(|c| c.slice_row_typed_scalar(r))
                    .collect(),
            );
        }
    }
    (meta, rows)
}

#[test]
fn roundtrip_all_codecs_and_primitive_types() {
    let names = ["n", "b", "i32", "i64", "f64", "s", "bin"];
    let schema = [
        LogicalType::Null,
        LogicalType::Bool,
        LogicalType::Int32,
        LogicalType::Int64,
        LogicalType::Float64,
        LogicalType::Utf8,
        LogicalType::Binary,
    ];
    let col = |ty, vals: &[ScalarValue]| ColumnVector::try_from_scalars(ty, vals).unwrap();
    let batch = VectorBatch::dense(
        vec![
            col(
                LogicalType::Null,
                &[ScalarValue::Null, ScalarValue::Null, ScalarValue::Null],
            ),
            col(
                LogicalType::Bool,
                &[
                    ScalarValue::Bool(true),
                    ScalarValue::Null,
                    ScalarValue::Bool(false),
                ],
            ),
            col(
                LogicalType::Int32,
                &[
                    ScalarValue::Int32(i32::MIN),
                    ScalarValue::Int32(0),
                    ScalarValue::Int32(i32::MAX),
                ],
            ),
            col(
                LogicalType::Int64,
                &[
                    ScalarValue::Int64(i64::MIN),
                    ScalarValue::Null,
                    ScalarValue::Int64(i64::MAX),
                ],
            ),
            col(
                LogicalType::Float64,
                &[
                    ScalarValue::Float64(-0.0),
                    ScalarValue::Float64(f64::INFINITY),
                    ScalarValue::Float64(f64::NAN),
                ],
            ),
            col(
                LogicalType::Utf8,
                &[
                    ScalarValue::Utf8("hello".into()),
                    ScalarValue::Null,
                    ScalarValue::Utf8("über-🚀".into()),
                ],
            ),
            col(
                LogicalType::Binary,
                &[
                    ScalarValue::Binary(vec![0, 1, 255]),
                    ScalarValue::Binary(vec![]),
                    ScalarValue::Null,
                ],
            ),
        ],
        3,
        0,
    );

    let mut codecs = vec![AvroCodec::Null, AvroCodec::Snappy];
    #[cfg(feature = "io-gzip")]
    codecs.push(AvroCodec::Deflate);
    #[cfg(feature = "io-zstd")]
    codecs.push(AvroCodec::Zstandard);

    for codec in codecs {
        let bytes = write_avro_file(
            &names,
            &schema,
            core::slice::from_ref(&batch),
            AvroWriteOptions {
                codec,
                rows_per_block: 2,
                ..AvroWriteOptions::default()
            },
        )
        .unwrap_or_else(|e| panic!("write failed for codec {codec}: {e}"));

        assert!(bytes.starts_with(AVRO_MAGIC));

        let (meta, rows) = read_all_rows(&bytes);
        assert_eq!(meta.codec, codec);
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0][0], ScalarValue::Null);
        assert_eq!(rows[0][1], ScalarValue::Bool(true));
        assert_eq!(rows[1][1], ScalarValue::Null);
        assert_eq!(rows[2][1], ScalarValue::Bool(false));
        assert_eq!(rows[0][2], ScalarValue::Int32(i32::MIN));
        assert_eq!(rows[2][2], ScalarValue::Int32(i32::MAX));
        assert_eq!(rows[0][3], ScalarValue::Int64(i64::MIN));
        assert_eq!(rows[2][3], ScalarValue::Int64(i64::MAX));
        assert!(matches!(rows[0][4], ScalarValue::Float64(v) if v == 0.0 && v.is_sign_negative()));
        assert_eq!(rows[1][4], ScalarValue::Float64(f64::INFINITY));
        assert!(matches!(rows[2][4], ScalarValue::Float64(v) if v.is_nan()));
        assert_eq!(rows[0][5], ScalarValue::Utf8("hello".into()));
        assert_eq!(rows[2][5], ScalarValue::Utf8("über-🚀".into()));
        assert_eq!(rows[0][6], ScalarValue::Binary(vec![0, 1, 255]));
        assert_eq!(rows[2][6], ScalarValue::Null);
    }
}

#[test]
fn complex_types_negative_blocks_and_logical_types() {
    let schema_json = r#"{
        "type": "record",
        "name": "Event",
        "namespace": "com.example",
        "aliases": ["OldEvent"],
        "fields": [
            {"name": "id", "type": "int", "default": 0},
            {"name": "dt", "type": {"type": "int", "logicalType": "date"}},
            {"name": "ts_ms", "type": {"type": "long", "logicalType": "timestamp-millis"}},
            {"name": "ts_us", "type": {"type": "long", "logicalType": "timestamp-micros"}},
            {"name": "lts_ms", "type": {"type": "long", "logicalType": "local-timestamp-millis"}},
            {"name": "dec_b", "type": {"type": "bytes", "logicalType": "decimal", "precision": 10, "scale": 2}},
            {"name": "dec_f", "type": {"type": "fixed", "name": "Dec8", "size": 8, "logicalType": "decimal", "precision": 12, "scale": 3}},
            {"name": "uid", "type": {"type": "string", "logicalType": "uuid"}},
            {"name": "kind", "type": {"type": "enum", "name": "Kind", "symbols": ["A", "B", "C"], "default": "A"}},
            {"name": "tags", "type": {"type": "array", "items": "string"}},
            {"name": "props", "type": {"type": "map", "values": "int"}},
            {"name": "sub", "type": {"type": "record", "name": "Sub", "fields": [
                {"name": "flag", "type": ["boolean", "null"]}
            ]}},
            {"name": "payload", "type": ["null", "int", "string"]},
            {"name": "raw4", "type": {"type": "fixed", "name": "Raw4", "size": 4}},
            {"name": "f32v", "type": "float"}
        ]
    }"#;

    let mut blk = Vec::new();
    write_zigzag_i32(7, &mut blk);
    write_zigzag_i32(19723, &mut blk); // 2024-01-01
    write_zigzag_i64(1_700_000_000_123, &mut blk);
    write_zigzag_i64(1_700_000_000_123_456, &mut blk);
    write_zigzag_i64(1_700_000_000_000, &mut blk);
    encode_decimal_be_minimal(-12345, &mut blk);
    blk.extend_from_slice(&(-987_654i64).to_be_bytes());
    write_bytes(b"550e8400-e29b-41d4-a716-446655440000", &mut blk);
    write_zigzag_i32(1, &mut blk); // enum "B"
    // Negative-count array & map blocks with explicit byte size!
    let mut arr_payload = Vec::new();
    write_bytes(b"alpha", &mut arr_payload);
    write_bytes(b"beta", &mut arr_payload);
    write_zigzag_i64(-2, &mut blk);
    write_zigzag_i64(arr_payload.len() as i64, &mut blk);
    blk.extend_from_slice(&arr_payload);
    blk.push(0);
    let mut map_payload = Vec::new();
    write_bytes(b"k1", &mut map_payload);
    write_zigzag_i32(42, &mut map_payload);
    write_zigzag_i64(-1, &mut blk);
    write_zigzag_i64(map_payload.len() as i64, &mut blk);
    blk.extend_from_slice(&map_payload);
    blk.push(0);
    write_zigzag_i32(0, &mut blk); // sub.flag = true
    blk.push(1);
    write_zigzag_i32(2, &mut blk); // payload = "hello"
    write_bytes(b"hello", &mut blk);
    blk.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF]);
    blk.extend_from_slice(&1.5f32.to_le_bytes());

    let ocf = build_raw_ocf(
        schema_json,
        AvroCodec::Null,
        [0x11u8; 16],
        &[(1, blk)],
        &[("custom.owner", b"team-a")],
    );

    let (meta, rows) = read_all_rows(&ocf);
    assert!(
        meta.metadata
            .iter()
            .any(|(k, v)| k == "custom.owner" && v == b"team-a")
    );
    assert_eq!(rows.len(), 1);
    let r = &rows[0];
    assert_eq!(r[0], ScalarValue::Int32(7));
    assert_eq!(r[1], ScalarValue::Date32(19723));
    assert_eq!(
        r[2],
        ScalarValue::Timestamp64 {
            ticks: 1_700_000_000_123,
            unit: TimeUnit::Millisecond,
            tz_id: 1
        }
    );
    assert_eq!(
        r[3],
        ScalarValue::Timestamp64 {
            ticks: 1_700_000_000_123_456,
            unit: TimeUnit::Microsecond,
            tz_id: 1
        }
    );
    assert_eq!(
        r[4],
        ScalarValue::Timestamp64 {
            ticks: 1_700_000_000_000,
            unit: TimeUnit::Millisecond,
            tz_id: 0
        }
    );
    assert_eq!(
        r[5],
        ScalarValue::Decimal128 {
            value: -12345,
            precision: 10,
            scale: 2
        }
    );
    assert_eq!(
        r[6],
        ScalarValue::Decimal128 {
            value: -987_654,
            precision: 12,
            scale: 3
        }
    );
    assert_eq!(
        r[7],
        ScalarValue::Utf8("550e8400-e29b-41d4-a716-446655440000".into())
    );
    assert_eq!(r[8], ScalarValue::Utf8("B".into()));
    assert_eq!(
        r[9],
        ScalarValue::List(vec![
            ScalarValue::Utf8("alpha".into()),
            ScalarValue::Utf8("beta".into())
        ])
    );
    assert_eq!(
        r[10],
        ScalarValue::List(vec![ScalarValue::Struct(vec![
            (Box::from("key"), ScalarValue::Utf8("k1".into())),
            (Box::from("value"), ScalarValue::Int32(42)),
        ])])
    );
    assert_eq!(
        r[11],
        ScalarValue::Struct(vec![(Box::from("flag"), ScalarValue::Bool(true))])
    );
    assert_eq!(meta.schema.logical_types()[12], LogicalType::Variant);
    assert_eq!(r[12], ScalarValue::Utf8("hello".into()));
    assert_eq!(r[13], ScalarValue::Binary(vec![0xDE, 0xAD, 0xBE, 0xEF]));
    assert_eq!(r[14], ScalarValue::Float64(1.5));

    // Also test projection skipping nested arrays/maps/records!
    let (_, proj_batches) = read_ocf(
        ocf,
        AvroReadOptions {
            projection: Some(vec![0, 14]),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(proj_batches[0].columns.len(), 2);
    assert_eq!(
        proj_batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int32(7)
    );
    assert_eq!(
        proj_batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Float64(1.5)
    );
}

#[test]
fn multi_batch_streaming_over_2048_rows_and_projection() {
    let total = 2500usize;
    let ids: Vec<ScalarValue> = (0..total).map(|i| ScalarValue::Int64(i as i64)).collect();
    let tags: Vec<ScalarValue> = (0..total)
        .map(|i| ScalarValue::Utf8(format!("row-{i:04}")))
        .collect();
    let schema = [LogicalType::Int64, LogicalType::Utf8];
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::try_from_scalars(LogicalType::Int64, &ids).unwrap(),
            ColumnVector::try_from_scalars(LogicalType::Utf8, &tags).unwrap(),
        ],
        total,
        0,
    );
    let ocf = write_avro_file(
        &["id", "tag"],
        &schema,
        &[batch],
        AvroWriteOptions {
            codec: AvroCodec::Snappy,
            rows_per_block: 1000,
            ..Default::default()
        },
    )
    .unwrap();

    let mut sr = AvroStreamReader::try_new(ocf.as_slice(), AvroReadOptions::default()).unwrap();
    let mut got = 0usize;
    let mut batches = 0usize;
    while let Some(b) = sr.next_batch(&crate::host::NeverCancel).unwrap() {
        assert_eq!(b.columns[0].logical_type, LogicalType::Int64);
        assert_eq!(b.columns[1].logical_type, LogicalType::Utf8);
        for r in 0..b.len() {
            assert_eq!(
                b.columns[0].slice_row_typed_scalar(r),
                ScalarValue::Int64((got + r) as i64)
            );
        }
        got += b.len();
        batches += 1;
    }
    assert_eq!(got, total);
    assert!(batches >= 3);
}

#[test]
fn uint64_max_roundtrips_losslessly() {
    let ocf = single_col_ocf(
        "a",
        LogicalType::UInt64,
        &[ScalarValue::UInt64(u64::MAX), ScalarValue::UInt64(1)],
    );
    let (_, rows) = read_all_rows(&ocf);
    assert_eq!(
        rows[0][0],
        ScalarValue::Decimal128 {
            value: i128::from(u64::MAX),
            precision: 20,
            scale: 0
        }
    );
    assert_eq!(
        rows[1][0],
        ScalarValue::Decimal128 {
            value: 1,
            precision: 20,
            scale: 0
        }
    );
}

#[test]
fn adversarial_sync_crc_bomb_and_corrupt_inputs() {
    let sync = [0xAAu8; 16];
    let schema_int = r#""int""#;

    // 1. Bad magic
    let mut bad_magic = b"Obj\x02\x00".to_vec();
    bad_magic.extend_from_slice(&sync);
    assert!(read_avro_header(&OwnedReadAt::from_vec(bad_magic), &Default::default()).is_err());

    // 2. Sync marker mismatch
    let mut raw = Vec::new();
    write_zigzag_i32(42, &mut raw);
    let mut ocf = build_raw_ocf(schema_int, AvroCodec::Null, sync, &[(1, raw)], &[]);
    *ocf.last_mut().unwrap() ^= 0x01;
    assert!(matches!(
        assert_ocf_err(ocf, Default::default()),
        AvroError::Corrupt(_)
    ));

    // 3. Snappy CRC-32 mismatch
    let mut raw2 = Vec::new();
    write_zigzag_i32(123, &mut raw2);
    let mut snappy_ocf = build_raw_ocf(schema_int, AvroCodec::Snappy, sync, &[(1, raw2)], &[]);
    let crc_byte = snappy_ocf.len() - 17;
    snappy_ocf[crc_byte] ^= 0xFF;
    assert!(matches!(
        assert_ocf_err(snappy_ocf, Default::default()),
        AvroError::Corrupt(_)
    ));

    // 4. Decompression bomb cap (block & cumulative)
    let mut big = Vec::new();
    for i in 0..5000 {
        write_zigzag_i32(i, &mut big);
    }
    let big_ocf = build_raw_ocf(schema_int, AvroCodec::Snappy, sync, &[(5000, big)], &[]);
    assert!(matches!(
        assert_ocf_err(
            big_ocf.clone(),
            AvroReadOptions {
                max_block_bytes: 128,
                ..Default::default()
            }
        ),
        AvroError::OutOfMemory
    ));
    assert!(matches!(
        assert_ocf_err(
            big_ocf,
            AvroReadOptions {
                max_cumulative_bytes: 128,
                ..Default::default()
            }
        ),
        AvroError::OutOfMemory
    ));

    // 5-6. Bogus huge object count on tiny block & negative block object count
    for (cnt, comp) in [(1_000_000i64, Some(1i64)), (-5, None)] {
        let mut hdr = Vec::new();
        write_avro_header(schema_int, AvroCodec::Null, &sync, &mut hdr).unwrap();
        write_zigzag_i64(cnt, &mut hdr);
        if let Some(cl) = comp {
            write_zigzag_i64(cl, &mut hdr);
            hdr.push(0);
        }
        hdr.extend_from_slice(&sync);
        assert_ocf_err(hdr, Default::default());
    }

    // 7-11. Truncated/overflowing varint, bad bool, OOB enum, OOB union, bad UTF-8
    let mut bad_utf8 = Vec::new();
    write_bytes(&[0xFF, 0xFE], &mut bad_utf8);
    let corrupt_cases: &[(&str, Vec<u8>)] = &[
        (schema_int, vec![0x80]),
        (schema_int, vec![0x80, 0x80, 0x80, 0x80, 0x10]),
        (r#""boolean""#, vec![0x02]),
        (r#"{"type":"enum","name":"E","symbols":["A","B"]}"#, vec![4]),
        (r#"["null","int"]"#, vec![4]),
        (r#""string""#, bad_utf8),
    ];
    for (sch, payload) in corrupt_cases {
        let bad = build_raw_ocf(sch, AvroCodec::Null, sync, &[(1, payload.clone())], &[]);
        assert_ocf_err(bad, Default::default());
    }

    // 12. CancelToken honored
    let tok = AtomicCancelToken::new();
    tok.cancel();
    let ok_ocf = build_raw_ocf(schema_int, AvroCodec::Null, sync, &[(1, vec![0])], &[]);
    let err = read_avro_file(
        Arc::new(OwnedReadAt::from_vec(ok_ocf)),
        Default::default(),
        &tok,
    )
    .unwrap_err();
    assert_eq!(err, AvroError::Cancelled);
}

#[test]
fn schema_validation_rejects_cycles_duplicates_and_bad_decimals() {
    let parse = |s: &str| AvroSchema::parse(s, 64, 4096);
    for bad in [
        r#"{"type":"record","name":"Node","fields":[{"name":"next","type":["null","Node"]}]}"#,
        r#"["int","int"]"#,
        r#"[["null","int"],"string"]"#,
        r#"[]"#,
        r#""\uD800""#,
        r#""int" extra"#,
    ] {
        assert!(parse(bad).is_err(), "expected error for {bad}");
    }
    // Invalid decimal logical types fall back to the underlying Avro type (Avro 1.11.1 §Logical Types).
    use super::AvroType;
    for fallback in [
        r#"{"type":"bytes","logicalType":"decimal","precision":0,"scale":0}"#,
        r#"{"type":"bytes","logicalType":"decimal","precision":39,"scale":0}"#,
        r#"{"type":"bytes","logicalType":"decimal","precision":4,"scale":5}"#,
    ] {
        assert_eq!(parse(fallback).unwrap().root, AvroType::Bytes(None));
    }
    match parse(
        r#"{"type":"fixed","name":"F","size":2,"logicalType":"decimal","precision":10,"scale":2}"#,
    )
    .unwrap()
    .root
    {
        AvroType::Fixed(f) => assert_eq!(f.logical, None),
        other => panic!("expected fixed fallback, got {other:?}"),
    }
    assert!(parse(r#"{"type":"record","name":"R","doc":"\uD83D\uDE00","fields":[{"name":"x","type":"int"}]}"#).is_ok());
    assert!(parse(r#"{"type":"record","name":"Pair","fields":[{"name":"a","type":{"type":"enum","name":"E","symbols":["X","Y"]}},{"name":"b","type":"E"}]}"#).is_ok());
}

#[test]
fn batch_writer_reports_format_and_empty_file_roundtrips() {
    let mut w = AvroBatchWriter::new(AvroWriteOptions::default());
    assert_eq!(w.format(), FormatId::Avro);
    let mut out = Vec::new();
    w.begin(&["x"], &[LogicalType::Int64], &mut out).unwrap();
    w.finish(&mut out).unwrap();
    let (meta, rows) = read_all_rows(&out);
    assert_eq!(meta.schema.column_names(), vec!["x"]);
    assert!(rows.is_empty());
}

#[test]
fn bytes_builder_flush_before_oversized_preserves_prior_rows() {
    let small = "a".repeat(200);
    let huge = "b".repeat((1 << 20) + 128);
    let ocf = single_col_ocf(
        "s",
        LogicalType::Utf8,
        &[
            ScalarValue::Utf8(small.clone()),
            ScalarValue::Utf8(huge.clone()),
            ScalarValue::Utf8("tail-value-12345".into()),
        ],
    );
    let (_, rows) = read_all_rows(&ocf);
    assert_eq!(rows.len(), 3);
    assert_eq!(rows[0][0], ScalarValue::Utf8(small));
    assert_eq!(rows[1][0], ScalarValue::Utf8(huge));
    assert_eq!(rows[2][0], ScalarValue::Utf8("tail-value-12345".into()));
}

#[test]
fn projection_duplicate_empty_and_oob() {
    let schema = [LogicalType::Int32, LogicalType::Utf8];
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::try_from_scalars(
                LogicalType::Int32,
                &[ScalarValue::Int32(10), ScalarValue::Int32(20)],
            )
            .unwrap(),
            ColumnVector::try_from_scalars(
                LogicalType::Utf8,
                &[ScalarValue::Utf8("x".into()), ScalarValue::Utf8("y".into())],
            )
            .unwrap(),
        ],
        2,
        0,
    );
    let ocf = write_avro_file(&["a", "b"], &schema, &[batch], AvroWriteOptions::default()).unwrap();
    let ra: Arc<dyn crate::host::ReadAt> = Arc::new(OwnedReadAt::from_vec(ocf));

    for proj in [vec![0, 0], vec![0, 1, 0]] {
        let (_, bs) = read_avro_file(
            Arc::clone(&ra),
            AvroReadOptions {
                projection: Some(proj.clone()),
                ..Default::default()
            },
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(bs[0].columns.len(), proj.len());
        assert_eq!(bs[0].len(), 2);
        assert_eq!(
            bs[0].columns[0].slice_row_typed_scalar(1),
            ScalarValue::Int32(20)
        );
        assert_eq!(
            bs[0].columns[proj.len() - 1].slice_row_typed_scalar(1),
            ScalarValue::Int32(20)
        );
    }

    let (_, bs) = read_avro_file(
        Arc::clone(&ra),
        AvroReadOptions {
            projection: Some(vec![]),
            ..Default::default()
        },
        &NeverCancel,
    )
    .unwrap();
    assert!(bs[0].columns.is_empty());
    assert_eq!(bs[0].len(), 2);

    let err = read_avro_file(
        ra,
        AvroReadOptions {
            projection: Some(vec![2]),
            ..Default::default()
        },
        &NeverCancel,
    )
    .unwrap_err();
    assert!(matches!(err, AvroError::InvalidArgument(_)));
}

#[test]
fn dag_expansion_bomb_and_zero_byte_array_bomb_rejected() {
    let mut defs = String::from(
        r#"{"name":"f0","type":{"type":"record","name":"L0","fields":[{"name":"x","type":"int"}]}}"#,
    );
    for i in 1..=25 {
        let prev = format!("L{}", i - 1);
        defs.push_str(&format!(
            r#",{{"name":"f{i}","type":{{"type":"record","name":"L{i}","fields":[{{"name":"a","type":"{prev}"}},{{"name":"b","type":"{prev}"}}]}}}}"#
        ));
    }
    let bomb_schema = format!(r#"{{"type":"record","name":"Root","fields":[{defs}]}}"#);
    assert!(AvroSchema::parse(&bomb_schema, 64, 4096).is_err());

    assert_zero_byte_array_bomb_rejected([0x33u8; 16], &[5_000_000]);
}

#[test]
fn single_branch_null_union_and_decimal38_and_namespace_rules() {
    let sync = [0x55u8; 16];

    // 1. Single-branch ["null"] union consumes its tag byte before following field.
    let schema = r#"{"type":"record","name":"R","fields":[{"name":"u","type":["null"]},{"name":"n","type":"int"}]}"#;
    let mut raw = Vec::new();
    write_zigzag_i32(0, &mut raw);
    write_zigzag_i32(99, &mut raw);
    let ocf = build_raw_ocf(schema, AvroCodec::Null, sync, &[(1, raw)], &[]);
    let (_, rows) = read_all_rows(&ocf);
    assert_eq!(rows[0][0], ScalarValue::Null);
    assert_eq!(rows[0][1], ScalarValue::Int32(99));

    // 2. decimal(38, 0) rejects i128::MAX.
    let dec_schema = r#"{"type":"bytes","logicalType":"decimal","precision":38,"scale":0}"#;
    let mut raw_dec = Vec::new();
    encode_decimal_be_minimal(i128::MAX, &mut raw_dec);
    let dec_ocf = build_raw_ocf(dec_schema, AvroCodec::Null, sync, &[(1, raw_dec)], &[]);
    assert_ocf_err(dec_ocf, Default::default());

    // 3-4. Cross-namespace unqualified ref & scientific notation float for int default.
    for bad in [
        r#"{"type":"record","name":"Outer","fields":[{"name":"a","type":{"type":"record","name":"Shared","fields":[{"name":"x","type":"int"}]}},{"name":"b","type":{"type":"record","name":"Inner","namespace":"sub","fields":[{"name":"y","type":"Shared"}]}}]}"#,
        r#"{"type":"record","name":"R","fields":[{"name":"x","type":"int","default":1e-2}]}"#,
    ] {
        assert!(AvroSchema::parse(bad, 64, 4096).is_err());
    }
}

#[test]
fn empty_deflate_payload_header_neg_count_and_fast_inspect() {
    let sync = [0x77u8; 16];

    #[cfg(feature = "io-gzip")]
    {
        let mut bad = Vec::new();
        write_avro_header(r#""null""#, AvroCodec::Deflate, &sync, &mut bad).unwrap();
        write_zigzag_i64(1, &mut bad);
        write_zigzag_i64(0, &mut bad);
        bad.extend_from_slice(&sync);
        assert_ocf_err(bad, Default::default());

        let mut comp = Vec::new();
        super::container::compress_avro_block(
            AvroCodec::Deflate,
            b"hello avro hello avro",
            &mut comp,
        )
        .unwrap();
        assert_ne!(comp.first().copied(), Some(0x78));
    }

    // Negative-count header map with verified byte size.
    let mut entries = Vec::new();
    write_bytes(b"avro.schema", &mut entries);
    write_bytes(br#""int""#, &mut entries);
    write_bytes(b"avro.codec", &mut entries);
    write_bytes(b"null", &mut entries);
    let make_neg_hdr = |len: i64| {
        let mut out = Vec::new();
        out.extend_from_slice(AVRO_MAGIC);
        write_zigzag_i64(-2, &mut out);
        write_zigzag_i64(len, &mut out);
        out.extend_from_slice(&entries);
        out.push(0);
        out.extend_from_slice(&sync);
        out
    };
    let mut hdr_ocf = make_neg_hdr(entries.len() as i64);
    let mut blk = Vec::new();
    write_zigzag_i32(7, &mut blk);
    let mut comp = Vec::new();
    write_avro_block(AvroCodec::Null, 1, &blk, &sync, &mut comp, &mut hdr_ocf).unwrap();
    let (_, rows) = read_all_rows(&hdr_ocf);
    assert_eq!(rows[0][0], ScalarValue::Int32(7));
    assert!(
        read_avro_header(
            &OwnedReadAt::from_vec(make_neg_hdr((entries.len() + 1) as i64)),
            &Default::default()
        )
        .is_err()
    );

    let mut sr = AvroStreamReader::try_new(hdr_ocf.as_slice(), Default::default()).unwrap();
    assert_eq!(sr.count_blocks_and_rows(&NeverCancel).unwrap(), (1, 1));
}

#[test]
fn writer_sel_cumulative_bytes_variant_and_unsupported_variant() {
    let mut batch = VectorBatch::dense(
        vec![
            ColumnVector::try_from_scalars(
                LogicalType::Int64,
                &[
                    ScalarValue::Int64(100),
                    ScalarValue::Int64(200),
                    ScalarValue::Int64(300),
                ],
            )
            .unwrap(),
        ],
        3,
        0,
    );
    batch.sel = Some(vec![2, 0]);
    let mut out = Vec::new();
    let mut w = AvroBatchWriter::new(AvroWriteOptions::default());
    w.begin(&["v"], &[LogicalType::Int64], &mut out).unwrap();
    assert!(w.begin(&["v"], &[LogicalType::Int64], &mut out).is_err());
    w.write_batch(&batch, &mut out).unwrap();
    let rep = w.finish(&mut out).unwrap();
    assert_eq!(rep.bytes_written, out.len() as u64);
    let (_, rows) = read_all_rows(&out);
    assert_eq!(
        rows,
        vec![vec![ScalarValue::Int64(300)], vec![ScalarValue::Int64(100)]]
    );

    let long_s = "variant-payload-longer-than-12-bytes";
    let mut enc = VariantSubtreeEncoder::new();
    enc.push_scalar_with(|o| variant_enc::encode_str(o, long_s.as_bytes()));
    let (mut meta, mut val) = (Vec::new(), Vec::new());
    assert!(enc.finish_into(&mut meta, &mut val));
    let vocf = write_avro_file(
        &["v"],
        &[LogicalType::Variant],
        &[variant_batch(&[
            ScalarValue::variant(&meta, &val),
            ScalarValue::Null,
        ])],
        Default::default(),
    )
    .unwrap();
    let (_, vrows) = read_all_rows(&vocf);
    assert_eq!(vrows[0][0], ScalarValue::Utf8(long_s.into()));
    assert_eq!(vrows[1][0], ScalarValue::Null);

    let mut d_val = Vec::new();
    variant_enc::encode_date32(&mut d_val, 19000);
    let docf = write_avro_file(
        &["v"],
        &[LogicalType::Variant],
        &[variant_batch(&[ScalarValue::variant(
            &VARIANT_EMPTY_METADATA,
            &d_val,
        )])],
        Default::default(),
    )
    .unwrap();
    assert_eq!(read_all_rows(&docf).1[0][0], ScalarValue::Int64(19000));

    let mut arr_val = Vec::new();
    variant_enc::encode_array(&mut arr_val, &[]);
    assert!(
        write_avro_file(
            &["v"],
            &[LogicalType::Variant],
            &[variant_batch(&[ScalarValue::variant(
                &VARIANT_EMPTY_METADATA,
                &arr_val
            )])],
            Default::default()
        )
        .is_err()
    );
}

#[test]
fn cumulative_zero_byte_array_bomb_rejected_read_and_skip() {
    assert_zero_byte_array_bomb_rejected([0x99u8; 16], &[1_048_576; 100]);
}

#[test]
fn nested_multi_branch_union_preserves_inner_variant() {
    let sync = [0x42u8; 16];
    let schema = r#"["null","int",{"type":"array","items":["null","int","string"]}]"#;
    let mut raw = Vec::new();
    write_zigzag_i32(2, &mut raw);
    write_zigzag_i64(2, &mut raw);
    write_zigzag_i32(1, &mut raw);
    write_zigzag_i32(42, &mut raw);
    write_zigzag_i32(2, &mut raw);
    write_bytes(b"kept-nested-variant", &mut raw);
    raw.push(0);
    let ocf = build_raw_ocf(schema, AvroCodec::Null, sync, &[(1, raw)], &[]);
    let (_, rows) = read_all_rows(&ocf);
    assert_eq!(rows.len(), 1);
    let ScalarValue::Variant(framed) = &rows[0][0] else {
        panic!("expected Variant array, got {:?}", rows[0][0]);
    };
    let (meta, val) = crate::model::columnar::decode_variant_framed(framed).unwrap();
    let Some(crate::model::columnar::VariantRef::Array(arr)) =
        crate::model::columnar::VariantRef::decode(meta, val)
    else {
        panic!("expected VariantRef::Array");
    };
    assert_eq!(arr.len(), 2);
    assert!(matches!(
        arr.get(0),
        Some(crate::model::columnar::VariantRef::Int32(42))
    ));
    assert!(matches!(
        arr.get(1),
        Some(crate::model::columnar::VariantRef::Str(
            b"kept-nested-variant"
        ))
    ));
}

#[test]
fn flat_named_type_depth_chain_and_nested_enum_collision_rejected() {
    let mut fields = String::from(
        r#"{"name":"f0","type":{"type":"record","name":"L0","fields":[{"name":"x","type":"int"}]}}"#,
    );
    for i in 1..=100 {
        let prev = format!("L{}", i - 1);
        fields.push_str(&format!(
            r#",{{"name":"f{i}","type":{{"type":"record","name":"L{i}","fields":[{{"name":"p","type":"{prev}"}}]}}}}"#
        ));
    }
    let deep = format!(r#"{{"type":"record","name":"Root","fields":[{fields}]}}"#);
    assert!(AvroSchema::parse(&deep, 64, 4096).is_err());

    let collide = r#"{"type":"record","name":"R","fields":[{"name":"e","type":{"type":"enum","name":"R","symbols":["A"]}}]}"#;
    assert!(AvroSchema::parse(collide, 64, 4096).is_err());
}

#[test]
fn writer_cumulative_bytes_across_multiple_flushes_and_validation() {
    let vals: Vec<ScalarValue> = (0..10).map(ScalarValue::Int64).collect();
    let batch = VectorBatch::dense(
        vec![ColumnVector::try_from_scalars(LogicalType::Int64, &vals).unwrap()],
        10,
        0,
    );
    let mut out = Vec::new();
    let mut w = AvroBatchWriter::new(AvroWriteOptions {
        rows_per_block: 3,
        ..Default::default()
    });
    w.begin(&["x"], &[LogicalType::Int64], &mut out).unwrap();
    w.write_batch(&batch, &mut out).unwrap();
    let rep = w.finish(&mut out).unwrap();
    assert_eq!(rep.bytes_written, out.len() as u64);

    let v_union = super::AvroType::Union(vec![
        super::AvroType::Null,
        super::AvroType::Boolean,
        super::AvroType::Long(None),
        super::AvroType::Double,
        super::AvroType::Bytes(None),
        super::AvroType::String(None),
    ]);
    assert!(
        super::write::encode_scalar(
            &ScalarValue::Variant(vec![0xFF, 0x00, 0x00, 0x00]),
            &v_union,
            &mut Vec::new()
        )
        .is_err()
    );

    for (precision, scale) in [(0, 0), (5, 6)] {
        let mut w3 = AvroBatchWriter::new(AvroWriteOptions::default());
        assert!(
            w3.begin(
                &["d"],
                &[LogicalType::Decimal { precision, scale }],
                &mut Vec::new()
            )
            .is_err()
        );
    }
}

#[test]
fn count_blocks_and_rows_zero_block_skips_garbage_and_rejects_bad_sync() {
    let sync = [0x66u8; 16];
    let mut ocf = Vec::new();
    write_avro_header(r#""int""#, AvroCodec::Deflate, &sync, &mut ocf).unwrap();
    write_zigzag_i64(0, &mut ocf);
    write_zigzag_i64(0, &mut ocf);
    ocf.extend_from_slice(&sync);
    write_zigzag_i64(3, &mut ocf);
    write_zigzag_i64(4, &mut ocf);
    ocf.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF]);
    ocf.extend_from_slice(&sync);
    let mut sr = AvroStreamReader::try_new(ocf.as_slice(), Default::default()).unwrap();
    assert_eq!(sr.count_blocks_and_rows(&NeverCancel).unwrap(), (2, 3));

    *ocf.last_mut().unwrap() ^= 0xFF;
    let mut sr_bad = AvroStreamReader::try_new(ocf.as_slice(), Default::default()).unwrap();
    assert!(sr_bad.count_blocks_and_rows(&NeverCancel).is_err());
}

#[test]
fn read_options_budget_charges_strings_and_variant_payloads() {
    let ocf = single_col_ocf("s", LogicalType::Utf8, &[ScalarValue::Utf8("a".repeat(64))]);
    let opts = || AvroReadOptions {
        budget: Some(TestBudget::with_limit(16).as_account()),
        ..Default::default()
    };
    assert!(matches!(
        assert_ocf_err(ocf, opts()),
        AvroError::OutOfMemory
    ));

    let long_s = "b".repeat(64);
    let mut enc = VariantSubtreeEncoder::new();
    enc.push_scalar_with(|o| variant_enc::encode_str(o, long_s.as_bytes()));
    let (mut meta, mut val) = (Vec::new(), Vec::new());
    assert!(enc.finish_into(&mut meta, &mut val));
    let vocf = write_avro_file(
        &["v"],
        &[LogicalType::Variant],
        &[variant_batch(&[ScalarValue::variant(&meta, &val)])],
        Default::default(),
    )
    .unwrap();
    assert!(matches!(
        assert_ocf_err(vocf, opts()),
        AvroError::OutOfMemory
    ));
}

#[cfg(feature = "io-gzip")]
#[test]
fn deflate_raw_rejects_trailing_garbage() {
    let mut comp = Vec::new();
    crate::io::compress::compress_deflate_raw(b"hello raw deflate", 6, &mut comp).unwrap();
    comp.push(0xAA);
    let mut out = Vec::new();
    assert!(crate::io::compress::decompress_deflate_raw(&comp, &mut out, 1024).is_err());
}

#[test]
fn extreme_timestamp_in_variant_and_writer_overflow_checks() {
    let sync = [0x88u8; 16];
    let schema = r#"["null","int",{"type":"long","logicalType":"timestamp-millis"}]"#;
    let mut raw = Vec::new();
    write_zigzag_i32(2, &mut raw);
    write_zigzag_i64(i64::MAX, &mut raw);
    let ocf = build_raw_ocf(schema, AvroCodec::Null, sync, &[(1, raw)], &[]);
    assert!(matches!(
        assert_ocf_err(ocf, Default::default()),
        AvroError::Corrupt(_)
    ));

    let ts_ty = super::AvroType::Long(Some(super::AvroLogicalType::TimestampMillis));
    assert!(
        super::write::encode_scalar(
            &ScalarValue::Timestamp64 {
                ticks: i64::MAX,
                unit: TimeUnit::Second,
                tz_id: 1,
            },
            &ts_ty,
            &mut Vec::new()
        )
        .is_err()
    );

    let dec_ty = super::AvroType::Bytes(Some(super::AvroLogicalType::Decimal {
        precision: 4,
        scale: 2,
    }));
    assert!(
        super::write::encode_scalar(
            &ScalarValue::Decimal128 {
                value: 10_000,
                precision: 5,
                scale: 2,
            },
            &dec_ty,
            &mut Vec::new()
        )
        .is_err()
    );
}

#[test]
fn non_slice_read_at_persists_read_ahead_and_absent_encodes_null() {
    use crate::host::{CountingReadAt, ReadAt};

    let sync = [0x42u8; 16];
    let mut ocf = Vec::new();
    write_avro_header(r#""long""#, AvroCodec::Null, &sync, &mut ocf).unwrap();
    for v in [1i64, 2, 3] {
        write_zigzag_i64(1, &mut ocf);
        let mut payload = Vec::new();
        write_zigzag_i64(v, &mut payload);
        write_zigzag_i64(payload.len() as i64, &mut ocf);
        ocf.extend_from_slice(&payload);
        ocf.extend_from_slice(&sync);
    }
    let rd = Arc::new(CountingReadAt::new(ocf));
    let (_, batches) = read_avro_file(
        Arc::clone(&rd) as Arc<dyn ReadAt>,
        Default::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(batches.len(), 3);
    assert!(
        rd.calls() <= 2,
        "expected <= 2 read_exact_at calls, got {}",
        rd.calls()
    );

    let mut enc = Vec::new();
    assert!(
        super::write::encode_scalar(&ScalarValue::Absent, &super::AvroType::Null, &mut enc).is_ok()
    );
    assert!(enc.is_empty());
}

#[test]
fn empty_projection_and_inspect_enforce_block_count_bounds() {
    use super::codec::MAX_ZERO_BYTE_ELEMS;

    let sync = [0xABu8; 16];
    let empty_proj = AvroReadOptions {
        projection: Some(Vec::new()),
        ..Default::default()
    };

    let mut ocf_int = Vec::new();
    write_avro_header(r#""int""#, AvroCodec::Null, &sync, &mut ocf_int).unwrap();
    write_zigzag_i64(10_000, &mut ocf_int);
    write_zigzag_i64(4, &mut ocf_int);
    ocf_int.extend_from_slice(&[0u8; 4]);
    ocf_int.extend_from_slice(&sync);
    assert!(matches!(
        assert_ocf_err(ocf_int.clone(), empty_proj.clone()),
        AvroError::Corrupt(_)
    ));
    let mut stream_int = AvroStreamReader::try_new(ocf_int.as_slice(), Default::default()).unwrap();
    assert!(matches!(
        stream_int.count_blocks_and_rows(&NeverCancel),
        Err(AvroError::Corrupt(_))
    ));

    let mut ocf_null = Vec::new();
    write_avro_header(r#""null""#, AvroCodec::Null, &sync, &mut ocf_null).unwrap();
    write_zigzag_i64((MAX_ZERO_BYTE_ELEMS as i64) + 1, &mut ocf_null);
    write_zigzag_i64(0, &mut ocf_null);
    ocf_null.extend_from_slice(&sync);
    assert!(matches!(
        assert_ocf_err(ocf_null.clone(), empty_proj),
        AvroError::OutOfMemory
    ));
    let mut stream_null =
        AvroStreamReader::try_new(ocf_null.as_slice(), Default::default()).unwrap();
    assert!(matches!(
        stream_null.count_blocks_and_rows(&NeverCancel),
        Err(AvroError::OutOfMemory)
    ));
}
