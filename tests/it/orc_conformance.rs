//! Integration and conformance tests for Apache ORC v0.12:
//! - SQL `WHERE id = 500` mid-stripe exact row filtering (`1, 8500` regression guard)
//! - `UNION<STRUCT, MAP>` decoding via `VariantSubtreeEncoder` (no silent `NULL`)
//! - Zero-copy `DICTIONARY_V2` repeated large string without memory amplification
//! - `DECIMAL(p)` omitted protobuf scale defaulting to `0` & precision enforcement
//! - `TimestampStatistics` ORC-epoch ms vs UTC ms only on `TIMESTAMP_INSTANT`
//! - `sum(stripe.number_of_rows) == footer.number_of_rows` & duplicate column rejection
//! - `orc <-> parquet <-> avro` cross-format roundtrips & CLI `fmt`/`validate`/`inspect`/`schema`/`outline`

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use stury::formats::orc::{
    OrcBatchWriter, OrcCodec, OrcReadOptions, OrcSource, OrcWriteOptions, read_orc_batches,
};
use stury::host::{InlineExecutor, NeverCancel, OwnedReadAt};
use stury::model::columnar::{
    BudgetAccount, ColumnVector, LogicalType, ScalarValue, TimeUnit, TimezoneTable, VariantRef,
    VectorBatch,
};
use stury::model::format::FormatId;
use stury::model::write::{FormatBatchWriter, WriteOptions};
use stury::ops::query::{OrcTableSource, QueryEngine};

const ORC_EPOCH_MS: i64 = 1_420_070_400_000;

struct CapBudget {
    limit: usize,
    used: AtomicUsize,
}

impl CapBudget {
    fn new(limit: usize) -> Self {
        Self {
            limit,
            used: AtomicUsize::new(0),
        }
    }
    fn used(&self) -> usize {
        self.used.load(Ordering::SeqCst)
    }
}

impl BudgetAccount for CapBudget {
    fn try_reserve(&self, bytes: usize) -> bool {
        let mut cur = self.used.load(Ordering::SeqCst);
        loop {
            let Some(next) = cur.checked_add(bytes) else {
                return false;
            };
            if next > self.limit {
                return false;
            }
            match self
                .used
                .compare_exchange_weak(cur, next, Ordering::SeqCst, Ordering::SeqCst)
            {
                Ok(_) => return true,
                Err(actual) => cur = actual,
            }
        }
    }

    fn release(&self, bytes: usize) {
        self.used.fetch_sub(bytes, Ordering::SeqCst);
    }
}

// Tiny local protobuf encoder for constructing raw ORC conformance fixtures.
fn pb_varint(out: &mut Vec<u8>, mut v: u64) {
    while v >= 0x80 {
        out.push((v as u8 & 0x7F) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}
fn pb_tag(out: &mut Vec<u8>, field: u32, wire: u8) {
    pb_varint(out, (u64::from(field) << 3) | u64::from(wire));
}
fn pb_u64(out: &mut Vec<u8>, field: u32, v: u64) {
    pb_tag(out, field, 0);
    pb_varint(out, v);
}
fn pb_bytes(out: &mut Vec<u8>, field: u32, b: &[u8]) {
    pb_tag(out, field, 2);
    pb_varint(out, b.len() as u64);
    out.extend_from_slice(b);
}
fn pb_msg(out: &mut Vec<u8>, field: u32, f: impl FnOnce(&mut Vec<u8>)) {
    let mut sub = Vec::new();
    f(&mut sub);
    pb_bytes(out, field, &sub);
}
fn rle_v2_short_repeat_u64(out: &mut Vec<u8>, val: u64, count: usize) {
    let mut left = count;
    while left > 0 {
        let take = left.clamp(1, 10);
        if take >= 3 {
            let enc = val;
            let w_bytes = if enc == 0 {
                1usize
            } else {
                ((64 - enc.leading_zeros()) as usize).div_ceil(8)
            };
            out.push((((w_bytes - 1) as u8) << 3) | ((take - 3) as u8));
            for sh in (0..w_bytes).rev() {
                out.push((enc >> (sh * 8)) as u8);
            }
            left -= take;
        } else {
            // DIRECT 1-bit or 64-bit literal chunk
            let w = if val == 0 { 1u8 } else { 64u8 };
            let fb = if val == 0 { 0u8 } else { 31u8 };
            out.push(0x40 | (fb << 1));
            out.push((take - 1) as u8);
            for _ in 0..take {
                if w == 1 {
                    out.push(0);
                    break;
                }
                out.extend_from_slice(&val.to_be_bytes());
            }
            left = 0;
        }
    }
}
fn byte_rle_lit(out: &mut Vec<u8>, bytes: &[u8]) {
    assert!(!bytes.is_empty() && bytes.len() <= 128);
    out.push((256 - bytes.len()) as u8);
    out.extend_from_slice(bytes);
}
fn wrap_raw_orc(
    stripe_data: &[u8],
    streams: &[(u32, u32, u64)], // (kind, col, len)
    encodings: &[(u32, u32)],    // (kind, dict_size)
    types_fn: impl FnOnce(&mut Vec<u8>),
    rows: u64,
    footer_rows: u64,
) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(b"ORC");
    let stripe_off = 3u64;
    out.extend_from_slice(stripe_data);
    let mut sf = Vec::new();
    for &(k, c, l) in streams {
        pb_msg(&mut sf, 1, |w| {
            pb_u64(w, 1, u64::from(k));
            pb_u64(w, 2, u64::from(c));
            pb_u64(w, 3, l);
        });
    }
    for &(ek, ds) in encodings {
        pb_msg(&mut sf, 2, |w| {
            pb_u64(w, 1, u64::from(ek));
            if ds > 0 {
                pb_u64(w, 2, u64::from(ds));
            }
        });
    }
    out.extend_from_slice(&sf);

    let mut footer = Vec::new();
    pb_u64(&mut footer, 1, 3);
    pb_u64(&mut footer, 2, (stripe_data.len() + sf.len()) as u64);
    pb_msg(&mut footer, 3, |w| {
        pb_u64(w, 1, stripe_off);
        pb_u64(w, 2, 0);
        pb_u64(w, 3, stripe_data.len() as u64);
        pb_u64(w, 4, sf.len() as u64);
        pb_u64(w, 5, rows);
    });
    types_fn(&mut footer);
    pb_u64(&mut footer, 6, footer_rows);
    out.extend_from_slice(&footer);

    let mut ps = Vec::new();
    pb_u64(&mut ps, 1, footer.len() as u64);
    pb_u64(&mut ps, 2, 0); // NONE
    pb_u64(&mut ps, 3, 256 * 1024);
    pb_msg(&mut ps, 4, |w| {
        pb_varint(w, 0);
        pb_varint(w, 12);
    });
    pb_u64(&mut ps, 5, 0);
    pb_bytes(&mut ps, 8000, b"ORC");
    out.extend_from_slice(&ps);
    out.push(ps.len() as u8);
    out
}

#[test]
fn orc_sql_where_mid_stripe_returns_exact_filtered_row() {
    let n = 65_536usize;
    let ids: Vec<ScalarValue> = (0..n).map(|i| ScalarValue::Int64(i as i64)).collect();
    let vals: Vec<ScalarValue> = (0..n)
        .map(|i| ScalarValue::Int64((i * 17) as i64))
        .collect();
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::try_from_scalars(LogicalType::Int64, &ids).unwrap(),
            ColumnVector::try_from_scalars(LogicalType::Int64, &vals).unwrap(),
        ],
        n,
        0,
    );
    let mut orc_bytes = Vec::new();
    let mut w = OrcBatchWriter::with_options(OrcWriteOptions {
        codec: OrcCodec::None,
        stripe_rows: n,
        ..Default::default()
    })
    .unwrap();
    w.begin(
        &["id", "val"],
        &[LogicalType::Int64, LogicalType::Int64],
        &mut orc_bytes,
    )
    .unwrap();
    w.write_batch(&batch, &mut orc_bytes).unwrap();
    w.finish(&mut orc_bytes).unwrap();

    let src =
        Arc::new(OrcTableSource::from_read_at(Arc::new(OwnedReadAt::from_vec(orc_bytes))).unwrap());
    let engine = QueryEngine::new().with_table("t", src);
    let res = engine
        .query_sql_serial("SELECT COUNT(*), SUM(val) FROM t WHERE id = 500")
        .unwrap();
    let b = &res.batches[0];
    assert_eq!(b.len(), 1);
    assert_eq!(
        b.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );
    match b.columns[1].slice_row_typed_scalar(0) {
        ScalarValue::Int64(v) => assert_eq!(v, 8_500),
        ScalarValue::Decimal128 {
            value, scale: 0, ..
        } => assert_eq!(value, 8_500),
        other => panic!("unexpected SUM(val): {other:?}"),
    }
}

#[test]
fn orc_union_with_struct_and_map_encodes_variant_without_null_loss() {
    // Schema: root STRUCT<u: UNION<STRUCT<x: INT>, MAP<STRING, INT>>>
    // type 0 = STRUCT(u: 1)
    // type 1 = UNION(2, 4)
    // type 2 = STRUCT(x: 3)
    // type 3 = INT
    // type 4 = MAP(5, 6)
    // type 5 = STRING
    // type 6 = INT
    let mut data = Vec::new();
    let mut streams = Vec::new();

    // Row 0 -> tag 0 (STRUCT{x: 42}), Row 1 -> tag 1 (MAP{"k": 7})
    let mut tag_stream = Vec::new();
    byte_rle_lit(&mut tag_stream, &[0, 1]);
    streams.push((1, 1, tag_stream.len() as u64));
    data.extend_from_slice(&tag_stream);

    // type 3 (INT): zigzag(42) = 84
    let mut sx_stream = Vec::new();
    sx_stream.extend_from_slice(&[0x40 | (7 << 1), 0, 84]); // DIRECT 8-bit, len=1, val=84
    streams.push((1, 3, sx_stream.len() as u64));
    data.extend_from_slice(&sx_stream);

    // type 4 (MAP LENGTH): 1 entry
    let mut map_len = Vec::new();
    map_len.extend_from_slice(&[0x40 | (7 << 1), 0, 1]);
    streams.push((2, 4, map_len.len() as u64));
    data.extend_from_slice(&map_len);

    // type 5 (MAP KEY STRING): "k"
    let key_data = b"k";
    streams.push((1, 5, key_data.len() as u64));
    data.extend_from_slice(key_data);
    let mut key_len = Vec::new();
    key_len.extend_from_slice(&[0x40 | (7 << 1), 0, 1]);
    streams.push((2, 5, key_len.len() as u64));
    data.extend_from_slice(&key_len);

    // type 6 (MAP VAL INT): zigzag(7) = 14
    let mut mv_stream = Vec::new();
    mv_stream.extend_from_slice(&[0x40 | (7 << 1), 0, 14]);
    streams.push((1, 6, mv_stream.len() as u64));
    data.extend_from_slice(&mv_stream);

    let encs = [
        (2, 0), // 0 root
        (2, 0), // 1 union
        (2, 0), // 2 struct
        (2, 0), // 3 int
        (2, 0), // 4 map
        (2, 0), // 5 string
        (2, 0), // 6 int
    ];
    let file = wrap_raw_orc(
        &data,
        &streams,
        &encs,
        |f| {
            pb_msg(f, 4, |w| {
                pb_u64(w, 1, 12);
                pb_msg(w, 2, |p| pb_varint(p, 1));
                pb_bytes(w, 3, b"u");
            });
            pb_msg(f, 4, |w| {
                pb_u64(w, 1, 13);
                pb_msg(w, 2, |p| {
                    pb_varint(p, 2);
                    pb_varint(p, 4);
                });
            });
            pb_msg(f, 4, |w| {
                pb_u64(w, 1, 12);
                pb_msg(w, 2, |p| pb_varint(p, 3));
                pb_bytes(w, 3, b"x");
            });
            pb_msg(f, 4, |w| pb_u64(w, 1, 3));
            pb_msg(f, 4, |w| {
                pb_u64(w, 1, 11);
                pb_msg(w, 2, |p| {
                    pb_varint(p, 5);
                    pb_varint(p, 6);
                });
            });
            pb_msg(f, 4, |w| pb_u64(w, 1, 7));
            pb_msg(f, 4, |w| pb_u64(w, 1, 3));
        },
        2,
        2,
    );

    let batches = read_orc_batches(
        Arc::new(OwnedReadAt::from_vec(file)),
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let col = &batches[0].columns[0];
    let stury::model::columnar::ColumnData::Variant(vc) = &col.data else {
        panic!("expected Variant column for UNION");
    };
    match vc.value_ref(0).unwrap() {
        VariantRef::Object(obj) => {
            assert_eq!(obj.len(), 1);
            assert_eq!(obj.get_key_at(0), Some(b"x".as_slice()));
            assert_eq!(obj.get(b"x").and_then(|v| v.as_decimal()), Some((42, 0)));
        }
        other => panic!("expected Object for UNION<STRUCT>, got {other:?}"),
    }
    match vc.value_ref(1).unwrap() {
        VariantRef::Array(arr) => {
            assert_eq!(arr.len(), 1);
            match arr.get(0).unwrap() {
                VariantRef::Object(entry) => {
                    assert!(matches!(entry.get(b"key"), Some(VariantRef::Str(b"k"))));
                    assert_eq!(
                        entry.get(b"value").and_then(|v| v.as_decimal()),
                        Some((7, 0))
                    );
                }
                other => panic!("expected Object entry for MAP, got {other:?}"),
            }
        }
        other => panic!("expected Array of entries for UNION<MAP>, got {other:?}"),
    }
}

#[test]
fn orc_dictionary_v2_bomb_is_zero_copy_and_budget_bounded() {
    // 1 single 4 KiB dictionary entry referenced by 50,000 rows: previously copied 200 MiB!
    // With zero-copy DICTIONARY_V2 it stores 4 KiB ONCE + 50k * 16 B StringViews (~804 KiB).
    let rows = 50_000usize;
    let dict_str = vec![b'A'; 4096];
    let mut dict_len = Vec::new();
    dict_len.extend_from_slice(&[0x40 | (15 << 1), 0, 0x10, 0x00]); // DIRECT 16-bit, len=1, val=4096
    let mut idx_stream = Vec::new();
    rle_v2_short_repeat_u64(&mut idx_stream, 0, rows);

    let mut data = Vec::new();
    let streams = [
        (1, 1, idx_stream.len() as u64),
        (2, 1, dict_len.len() as u64),
        (3, 1, dict_str.len() as u64),
    ];
    data.extend_from_slice(&idx_stream);
    data.extend_from_slice(&dict_len);
    data.extend_from_slice(&dict_str);

    let file = wrap_raw_orc(
        &data,
        &streams,
        &[(2, 0), (3, 1)], // root DirectV2, col 1 DictionaryV2(dict_size=1)
        |f| {
            pb_msg(f, 4, |w| {
                pb_u64(w, 1, 12);
                pb_msg(w, 2, |p| pb_varint(p, 1));
                pb_bytes(w, 3, b"s");
            });
            pb_msg(f, 4, |w| pb_u64(w, 1, 7)); // STRING
        },
        rows as u64,
        rows as u64,
    );

    let budget = Arc::new(CapBudget::new(4 * 1024 * 1024)); // 4 MiB ceiling vs 200 MiB naive!
    let src = OrcSource::with_file_meta(
        Arc::new(OwnedReadAt::from_vec(file.clone())),
        Arc::new(
            OrcSource::new(
                Arc::new(OwnedReadAt::from_vec(file)),
                None,
                Vec::new(),
                None,
            )
            .unwrap()
            .file_meta()
            .as_ref()
            .clone(),
        ),
        OrcReadOptions {
            budget: Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>),
            ..Default::default()
        },
    )
    .unwrap();
    let mut m = src.claim_morsel().unwrap();
    let mut st = src.new_worker_state();
    let mut batch = VectorBatch::new_with_schema(&src.logical_schema(), 2048);
    assert!(
        src.next_batch(&mut m, &mut st, &mut batch, &NeverCancel)
            .unwrap()
    );
    assert_eq!(batch.len(), 2048);
    assert_eq!(
        batch.columns[0].slice_row_typed_scalar(0),
        ScalarValue::Utf8("A".repeat(4096))
    );
    assert!(budget.used() < 4 * 1024 * 1024);
}

#[test]
fn orc_decimal_omitted_scale_defaults_to_zero_and_timestamp_stats_epoch() {
    // 1) DECIMAL(10) with omitted scale field 6 MUST resolve to Decimal(10, 0).
    let mut dec_data = vec![0x02]; // zigzag(1) = 2
    let scale_stream = vec![0x40, 0, 0]; // DIRECT 1-bit, len=1, scale=0
    let mut data = Vec::new();
    let streams = [
        (1, 1, dec_data.len() as u64),
        (5, 1, scale_stream.len() as u64),
    ];
    data.append(&mut dec_data);
    data.extend_from_slice(&scale_stream);
    let file = wrap_raw_orc(
        &data,
        &streams,
        &[(2, 0), (2, 0)],
        |f| {
            pb_msg(f, 4, |w| {
                pb_u64(w, 1, 12);
                pb_msg(w, 2, |p| pb_varint(p, 1));
                pb_bytes(w, 3, b"d");
            });
            pb_msg(f, 4, |w| {
                pb_u64(w, 1, 14); // DECIMAL
                pb_u64(w, 5, 10); // precision = 10, scale OMITTED
            });
        },
        1,
        1,
    );
    let src = OrcSource::new(
        Arc::new(OwnedReadAt::from_vec(file)),
        None,
        Vec::new(),
        None,
    )
    .unwrap();
    assert_eq!(
        src.logical_schema(),
        vec![LogicalType::Decimal {
            precision: 10,
            scale: 0
        }]
    );

    // 2) TimestampStatistics: naive TIMESTAMP has ORC-epoch ms and NO utc fields;
    //    TIMESTAMP_INSTANT has ORC-epoch ms AND Unix-epoch ms in fields 3-4.
    let unix_ms = 1_700_000_000_000i64;
    let ns = unix_ms * 1_000_000;
    let schema = [
        LogicalType::Timestamp64 {
            unit: TimeUnit::Nanosecond,
            tz_id: TimezoneTable::NAIVE,
        },
        LogicalType::Timestamp64 {
            unit: TimeUnit::Nanosecond,
            tz_id: TimezoneTable::UTC,
        },
    ];
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::try_from_scalars(
                schema[0].clone(),
                &[ScalarValue::Timestamp64 {
                    ticks: ns,
                    unit: TimeUnit::Nanosecond,
                    tz_id: TimezoneTable::NAIVE,
                }],
            )
            .unwrap(),
            ColumnVector::try_from_scalars(
                schema[1].clone(),
                &[ScalarValue::Timestamp64 {
                    ticks: ns,
                    unit: TimeUnit::Nanosecond,
                    tz_id: TimezoneTable::UTC,
                }],
            )
            .unwrap(),
        ],
        1,
        0,
    );
    let mut ts_orc = Vec::new();
    let mut w = OrcBatchWriter::new(WriteOptions::default()).unwrap();
    w.begin(&["naive", "utc"], &schema, &mut ts_orc).unwrap();
    w.write_batch(&batch, &mut ts_orc).unwrap();
    w.finish(&mut ts_orc).unwrap();

    let ts_src = OrcSource::new(
        Arc::new(OwnedReadAt::from_vec(ts_orc)),
        None,
        Vec::new(),
        None,
    )
    .unwrap();
    let meta = ts_src.file_meta();
    let naive_st = meta.footer.statistics[1].timestamp_stats.unwrap();
    assert_eq!(naive_st.minimum, Some(unix_ms - ORC_EPOCH_MS));
    assert_eq!(naive_st.maximum, Some(unix_ms - ORC_EPOCH_MS));
    assert_eq!(naive_st.minimum_utc, None);
    assert_eq!(naive_st.maximum_utc, None);

    let utc_st = meta.footer.statistics[2].timestamp_stats.unwrap();
    assert_eq!(utc_st.minimum, Some(unix_ms - ORC_EPOCH_MS));
    assert_eq!(utc_st.maximum, Some(unix_ms - ORC_EPOCH_MS));
    assert_eq!(utc_st.minimum_utc, Some(unix_ms));
    assert_eq!(utc_st.maximum_utc, Some(unix_ms));
}

#[test]
fn orc_rejects_mismatched_footer_rows_and_duplicate_writer_columns() {
    let bad = wrap_raw_orc(
        &[],
        &[],
        &[(2, 0)],
        |f| {
            pb_msg(f, 4, |w| pb_u64(w, 1, 12));
        },
        1,
        99, // mismatch: sum(stripes)=1 != footer=99
    );
    assert!(OrcSource::new(Arc::new(OwnedReadAt::from_vec(bad)), None, Vec::new(), None).is_err());

    let mut out = Vec::new();
    let mut w = OrcBatchWriter::new(WriteOptions::default()).unwrap();
    assert!(
        w.begin(
            &["dup", "dup"],
            &[LogicalType::Int64, LogicalType::Int64],
            &mut out
        )
        .is_err()
    );
}

#[test]
fn orc_parquet_avro_roundtrip_and_cli_commands() {
    let ndjson = br#"{"id":1,"name":"alice"}
{"id":2,"name":"bob"}
"#;
    let wo = WriteOptions::default();
    let orc = stury::convert(ndjson, FormatId::Ndjson, FormatId::Orc, &wo).unwrap();
    stury::validate(&orc, FormatId::Orc).unwrap();
    assert_eq!(stury::sniff(&orc).format, Some(FormatId::Orc));

    let pq = stury::convert(&orc, FormatId::Orc, FormatId::Parquet, &wo).unwrap();
    let avro = stury::convert(&pq, FormatId::Parquet, FormatId::Avro, &wo).unwrap();
    let orc2 = stury::convert(&avro, FormatId::Avro, FormatId::Orc, &wo).unwrap();
    let csv = stury::convert(&orc2, FormatId::Orc, FormatId::Csv, &wo).unwrap();
    assert_eq!(
        std::str::from_utf8(&csv).unwrap(),
        "id,name\n1,alice\n2,bob\n"
    );

    let bin = env!("CARGO_BIN_EXE_stury");
    let pid = std::process::id();
    let p_orc = std::env::temp_dir().join(format!("stury_cli_orc_{pid}.orc"));
    let p_pq = std::env::temp_dir().join(format!("stury_cli_orc_{pid}.parquet"));
    std::fs::write(&p_orc, &orc).unwrap();

    assert!(
        std::process::Command::new(bin)
            .args(["validate"])
            .arg(&p_orc)
            .status()
            .unwrap()
            .success()
    );
    assert!(
        std::process::Command::new(bin)
            .args(["inspect", "--to", "json"])
            .arg(&p_orc)
            .status()
            .unwrap()
            .success()
    );
    assert!(
        std::process::Command::new(bin)
            .args(["schema", "infer"])
            .arg(&p_orc)
            .status()
            .unwrap()
            .success()
    );
    assert!(
        std::process::Command::new(bin)
            .args(["outline"])
            .arg(&p_orc)
            .status()
            .unwrap()
            .success()
    );
    assert!(
        std::process::Command::new(bin)
            .args(["fmt", "--from", "orc", "--to", "parquet", "-o"])
            .arg(&p_pq)
            .arg(&p_orc)
            .status()
            .unwrap()
            .success()
    );

    let _ = std::fs::remove_file(&p_orc);
    let _ = std::fs::remove_file(&p_pq);
}
