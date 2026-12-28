//! Integration tests for Apache Avro 1.11.1 OCF: `AvroTableSource` + SQL `GROUP BY`/`ORDER BY`,
//! `FileReadAt` streaming, cross-format conversion, and CLI `fmt`/`inspect`/`validate`.

use std::sync::Arc;

use stury::formats::avro::{
    AvroCodec, AvroReadOptions, AvroWriteOptions, read_avro_file, write_avro_file,
};
use stury::host::{FileReadAt, NeverCancel};
use stury::model::columnar::{ColumnVector, LogicalType, ScalarValue, VectorBatch};
use stury::model::format::FormatId;
use stury::model::write::WriteOptions;
use stury::ops::query::{AvroTableSource, QueryEngine};

#[test]
fn avro_table_source_sql_group_by_order_by_and_file_read_at() {
    let total = 2_400usize;
    let groups: Vec<ScalarValue> = (0..total)
        .map(|i| ScalarValue::Utf8(format!("g{}", i % 4)))
        .collect();
    let vals: Vec<ScalarValue> = (0..total)
        .map(|i| ScalarValue::Int64((i % 10) as i64))
        .collect();
    let schema = [LogicalType::Utf8, LogicalType::Int64];
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::try_from_scalars(LogicalType::Utf8, &groups).unwrap(),
            ColumnVector::try_from_scalars(LogicalType::Int64, &vals).unwrap(),
        ],
        total,
        0,
    );
    let bytes = write_avro_file(
        &["grp", "val"],
        &schema,
        &[batch],
        AvroWriteOptions {
            codec: AvroCodec::Snappy,
            rows_per_block: 700,
            ..Default::default()
        },
    )
    .unwrap();

    // Stream back via FileReadAt from a temp file.
    let tmp = std::env::temp_dir().join(format!("stury_avro_test_{}.avro", std::process::id()));
    std::fs::write(&tmp, &bytes).unwrap();
    let fra = Arc::new(FileReadAt::open(&tmp).unwrap());
    let (meta, batches) = read_avro_file(
        Arc::clone(&fra) as _,
        AvroReadOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(meta.codec, AvroCodec::Snappy);
    let read_rows: usize = batches.iter().map(VectorBatch::len).sum();
    assert_eq!(read_rows, total);

    // Run SQL GROUP BY + ORDER BY over AvroTableSource.
    let src = Arc::new(AvroTableSource::from_read_at(fra).unwrap());
    let engine = QueryEngine::new().with_table("t", src);
    let res = engine
        .query_sql_serial(
            "SELECT grp, COUNT(*) AS cnt, SUM(val) AS s FROM t GROUP BY grp ORDER BY grp",
        )
        .unwrap();
    let mut rows = Vec::new();
    for b in &res.batches {
        for r in 0..b.len() {
            rows.push((
                b.columns[0].slice_row_typed_scalar(r),
                b.columns[1].slice_row_typed_scalar(r),
                b.columns[2].slice_row_typed_scalar(r),
            ));
        }
    }
    let _ = std::fs::remove_file(&tmp);

    assert_eq!(rows.len(), 4);
    for (i, (g, cnt, _sum)) in rows.iter().enumerate() {
        assert_eq!(g, &ScalarValue::Utf8(format!("g{i}")));
        assert_eq!(cnt, &ScalarValue::Int64(600));
    }
}

#[test]
fn avro_cross_format_roundtrip_and_cli_smoke() {
    let ndjson = br#"{"id":1,"name":"alice"}
{"id":2,"name":"bob"}
"#;
    let wo = WriteOptions::default();
    let avro = stury::convert(ndjson, FormatId::Ndjson, FormatId::Avro, &wo).unwrap();
    stury::validate(&avro, FormatId::Avro).unwrap();
    assert_eq!(stury::sniff(&avro).format, Some(FormatId::Avro));
    assert_eq!(stury::sniff(&avro).score, 100);

    let parquet = stury::convert(&avro, FormatId::Avro, FormatId::Parquet, &wo).unwrap();
    stury::validate(&parquet, FormatId::Parquet).unwrap();
    let csv = stury::convert(&parquet, FormatId::Parquet, FormatId::Csv, &wo).unwrap();
    assert_eq!(
        std::str::from_utf8(&csv).unwrap(),
        "id,name\n1,alice\n2,bob\n"
    );

    let bin = env!("CARGO_BIN_EXE_stury");
    let pid = std::process::id();
    let in_json = std::env::temp_dir().join(format!("stury_cli_avro_in_{pid}.ndjson"));
    let mid_avro = std::env::temp_dir().join(format!("stury_cli_avro_{pid}.avro"));
    let out_pq = std::env::temp_dir().join(format!("stury_cli_avro_{pid}.parquet"));
    std::fs::write(&in_json, ndjson).unwrap();

    let s1 = std::process::Command::new(bin)
        .args(["fmt", "--from", "ndjson", "--to", "avro", "-o"])
        .arg(&mid_avro)
        .arg(&in_json)
        .status()
        .unwrap();
    assert!(s1.success());

    let s2 = std::process::Command::new(bin)
        .args(["validate"])
        .arg(&mid_avro)
        .status()
        .unwrap();
    assert!(s2.success());

    let insp = std::process::Command::new(bin)
        .args(["inspect", "--to", "json"])
        .arg(&mid_avro)
        .output()
        .unwrap();
    assert!(insp.status.success());
    let insp_text = String::from_utf8(insp.stdout).unwrap();
    assert!(
        insp_text.contains("\"avro\""),
        "inspect output: {insp_text}"
    );
    assert!(
        insp_text.contains("\"codec\": \"null\""),
        "inspect output: {insp_text}"
    );
    assert!(
        insp_text.contains("\"rows\": 2"),
        "inspect output: {insp_text}"
    );

    let s3 = std::process::Command::new(bin)
        .args(["fmt", "--from", "avro", "--to", "parquet", "-o"])
        .arg(&out_pq)
        .arg(&mid_avro)
        .status()
        .unwrap();
    assert!(s3.success());

    let _ = std::fs::remove_file(&in_json);
    let _ = std::fs::remove_file(&mid_avro);
    let _ = std::fs::remove_file(&out_pq);
}

fn write_zig_i64(v: i64, out: &mut Vec<u8>) {
    let mut u = ((v << 1) ^ (v >> 63)) as u64;
    while u >= 0x80 {
        out.push((u as u8 & 0x7F) | 0x80);
        u >>= 7;
    }
    out.push(u as u8);
}

fn write_avro_str(s: &[u8], out: &mut Vec<u8>) {
    write_zig_i64(s.len() as i64, out);
    out.extend_from_slice(s);
}

fn build_raw_ocf(schema: &str, codec: &str, blocks: &[(i64, &[u8])]) -> Vec<u8> {
    let sync = [0xA5u8; 16];
    let mut out = Vec::new();
    out.extend_from_slice(b"Obj\x01");
    write_zig_i64(2, &mut out);
    write_avro_str(b"avro.schema", &mut out);
    write_avro_str(schema.as_bytes(), &mut out);
    write_avro_str(b"avro.codec", &mut out);
    write_avro_str(codec.as_bytes(), &mut out);
    out.push(0);
    out.extend_from_slice(&sync);
    for &(count, payload) in blocks {
        write_zig_i64(count, &mut out);
        write_zig_i64(payload.len() as i64, &mut out);
        out.extend_from_slice(payload);
        out.extend_from_slice(&sync);
    }
    out
}

#[test]
fn avro_bzip2_xz_zero_row_compressed_blocks_and_bombs() {
    use stury::host::OwnedReadAt;

    // Real empty bzip2 and xz streams inside valid 0-row compressed OCF blocks!
    const BZ2_EMPTY: &[u8] = &[66, 90, 104, 49, 23, 114, 69, 56, 80, 144, 0, 0, 0, 0];
    const XZ_EMPTY_CRC64: &[u8] = &[
        253, 55, 122, 88, 90, 0, 0, 4, 230, 214, 180, 70, 0, 0, 0, 0, 28, 223, 68, 33, 31, 182,
        243, 125, 1, 0, 0, 0, 0, 4, 89, 90,
    ];
    let ocf_bz2 = build_raw_ocf(r#""int""#, "bzip2", &[(0, BZ2_EMPTY)]);
    let (_, batches) = read_avro_file(
        Arc::new(OwnedReadAt::from_vec(ocf_bz2)),
        AvroReadOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert!(batches.is_empty());

    let ocf_xz = build_raw_ocf(r#""int""#, "xz", &[(0, XZ_EMPTY_CRC64)]);
    let (_, batches) = read_avro_file(
        Arc::new(OwnedReadAt::from_vec(ocf_xz)),
        AvroReadOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert!(batches.is_empty());

    // 2 MiB bzip2 zero bomb rejected cleanly under tight `max_block_bytes`.
    const BZ2_2MB_ZEROS: &[u8] = &[
        66, 90, 104, 57, 49, 65, 89, 38, 83, 89, 126, 225, 145, 177, 0, 16, 16, 96, 0, 192, 0, 0,
        4, 0, 8, 32, 0, 48, 204, 5, 41, 166, 4, 3, 98, 8, 7, 139, 185, 34, 156, 40, 72, 63, 112,
        200, 216, 128,
    ];
    let bomb = build_raw_ocf(r#""bytes""#, "bzip2", &[(1, BZ2_2MB_ZEROS)]);
    assert!(
        read_avro_file(
            Arc::new(OwnedReadAt::from_vec(bomb)),
            AvroReadOptions {
                max_block_bytes: 4096,
                ..Default::default()
            },
            &NeverCancel,
        )
        .is_err()
    );
}

#[test]
fn avro_nested_three_branch_union_null_count_star_skip_and_schema_conformance() {
    use stury::formats::avro::{AvroError, AvroSchema};
    use stury::host::OwnedReadAt;

    // Nested 3-branch union ["null", "int", "string"] emits SQL NULL consistently.
    let schema = r#"{"type":"record","name":"R","fields":[{"name":"a","type":{"type":"array","items":["null","int","string"]}}]}"#;
    let mut blk = Vec::new();
    write_zig_i64(2, &mut blk); // 2 array items
    write_zig_i64(0, &mut blk); // branch 0 = null
    write_zig_i64(1, &mut blk); // branch 1 = int
    write_zig_i64(42, &mut blk);
    blk.push(0); // end array
    let ocf = build_raw_ocf(schema, "null", &[(1, &blk)]);
    let (_, batches) = read_avro_file(
        Arc::new(OwnedReadAt::from_vec(ocf.clone())),
        AvroReadOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    let ScalarValue::List(items) = batches[0].columns[0].slice_row_typed_scalar(0) else {
        panic!("expected List");
    };
    assert_eq!(items[0], ScalarValue::Null);

    // COUNT(*) empty projection fast-skips payloads while still verifying sync markers.
    let (_, skip_batches) = read_avro_file(
        Arc::new(OwnedReadAt::from_vec(ocf.clone())),
        AvroReadOptions {
            projection: Some(Vec::new()),
            ..Default::default()
        },
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(skip_batches.iter().map(VectorBatch::len).sum::<usize>(), 1);
    let mut bad_sync = ocf;
    *bad_sync.last_mut().unwrap() ^= 0xFF;
    assert!(
        read_avro_file(
            Arc::new(OwnedReadAt::from_vec(bad_sync)),
            AvroReadOptions {
                projection: Some(Vec::new()),
                ..Default::default()
            },
            &NeverCancel,
        )
        .is_err()
    );

    // Avro 1.11.1 schema conformance checks.
    assert!(
        AvroSchema::parse(
            r#"{"type":"record","name":"int","fields":[{"name":"x","type":"int"}]}"#,
            64,
            4096
        )
        .is_err()
    );
    assert!(matches!(
        AvroSchema::parse(
            r#"{"type":"record","name":"Node","fields":[{"name":"next","type":["null","Node"]}]}"#,
            64,
            4096
        ),
        Err(AvroError::Unsupported(_))
    ));
    assert!(
        AvroSchema::parse(
            r#"{"type":"record","name":"R","fields":[{"name":"x","type":"int","default":999999999999}]}"#,
            64,
            4096
        )
        .is_err()
    );
    assert!(
        AvroSchema::parse(
            r#"{"type":"record","name":"R","fields":[{"name":"f","type":{"type":"fixed","name":"F","size":4},"default":"ab"}]}"#,
            64,
            4096
        )
        .is_err()
    );
}
