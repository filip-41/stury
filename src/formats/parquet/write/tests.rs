use super::*;
use crate::formats::parquet::{ParquetReadOptions, ParquetSource};
use crate::host::OwnedReadAt;
use crate::io::compress::decompress_snappy;
use crate::model::columnar::{BufferBacking, BufferBackingList, StringView, TrackedBuf};
use alloc::sync::Arc;

#[test]
fn snappy_fixed8_roundtrips_all_branches() {
    let vals: &[u64] = &[
        0x1234_5678_9ABC_0000,
        0x1234_5678_9ABC_0000, // diff == 0
        0x1234_5678_9ABC_00FF, // m == 7
        0x1234_5678_9ABC_55FF, // m == 6
        0x1234_5678_9A11_55FF, // m == 5
        0x1234_5678_2211_55FF, // m == 4
        0x1234_5699_2211_55FF, // m == 3 (< 4)
        0x1234_AA99_2211_55FF, // m == 2 (< 4)
        0x8834_AA99_2211_55FF, // m == 0 (< 4)
        0x8834_AA99_2211_55FF, // diff == 0 again
    ];
    let mut body = Vec::with_capacity(vals.len() * 8);
    for &v in vals {
        body.extend_from_slice(&v.to_le_bytes());
    }
    for (hdr, slice) in [
        (&b""[..], &body[..]),
        (&b"\x04\x00\x00\x00\x14\x01"[..], &body[..]),
        (&b"\x01\x02\x03"[..], &b""[..]),
    ] {
        let mut comp = Vec::new();
        let n = compress_snappy_fixed8(hdr, slice, &mut comp);
        let mut expected = Vec::with_capacity(hdr.len() + slice.len());
        expected.extend_from_slice(hdr);
        expected.extend_from_slice(slice);
        let mut dec = Vec::new();
        decompress_snappy(&comp[..n], &mut dec, expected.len()).unwrap();
        assert_eq!(dec, expected);
    }
}

#[test]
fn snappy_varbytes_roundtrips_prefixes_short_long_and_multipage() {
    let mut data = Vec::new();
    let mut offsets = vec![0u32];
    let mut push_rec = |s: &[u8]| {
        data.extend_from_slice(&(s.len() as u32).to_le_bytes());
        data.extend_from_slice(s);
        offsets.push(data.len() as u32);
    };
    // Page 1 (offsets[0] == 0): shared prefixes (ext_off >= 3), 0/1..=3B strings, >65536B record.
    // Keep average record size <= 52B so the prefix compressor's size heuristic triggers.
    for i in 0..2400usize {
        let s = alloc::format!("pfx_us_east_{i:04}");
        push_rec(s.as_bytes());
    }
    for short in [&b""[..], b"a", b"ab", b"abc"] {
        push_rec(short);
    }
    let huge = vec![b'Z'; 70_000];
    push_rec(&huge);
    let p1_count = 2400 + 4 + 1;

    // Page 2 (offsets[0] > 0): second page with shorter shared prefix.
    for i in 0..72usize {
        let s = alloc::format!("item_{i:03}_tail");
        push_rec(s.as_bytes());
    }

    let hdr = b"\x02\x00\x00\x00\xA0\x01";
    for (slice_offs, label) in [(&offsets[..=p1_count], "p1"), (&offsets[p1_count..], "p2")] {
        let mut comp = Vec::new();
        let n = compress_snappy_varbytes(hdr, &data, slice_offs, &mut comp)
            .expect("varbytes compressor must trigger for shared prefixes");
        let mut expected = Vec::from(&hdr[..]);
        let (base, end) = (slice_offs[0] as usize, *slice_offs.last().unwrap() as usize);
        expected.extend_from_slice(&data[base..end]);
        let mut dec = Vec::new();
        decompress_snappy(&comp[..n], &mut dec, expected.len()).unwrap();
        assert_eq!(dec, expected, "mismatch on {label}");
    }
}

#[test]
fn string_view_outline_13_to_16_staging_single_tail_and_multi_buf() {
    // Single-buffer batch with inline (0..=12B), 13..=16B fast-copy, 13B exact-tail
    // (off + 16 > raw.len()), and >1024B string.
    let mut raw0 = Vec::new();
    let s_fast13 = b"thirteen_char"; // 13B
    let s_fast16 = b"sixteen_char_str"; // 16B
    let s_long = vec![b'L'; 1200];
    let s_tail13 = b"tail_thirteen"; // 13B at very end of raw0 => off + 16 > raw0.len()
    let off_fast13 = raw0.len() as u32;
    raw0.extend_from_slice(s_fast13);
    let off_fast16 = raw0.len() as u32;
    raw0.extend_from_slice(s_fast16);
    let off_long = raw0.len() as u32;
    raw0.extend_from_slice(&s_long);
    let off_tail13 = raw0.len() as u32;
    raw0.extend_from_slice(s_tail13);
    assert!(off_tail13 as usize + 16 > raw0.len());

    let views0 = vec![
        StringView::new_inline(b""),
        StringView::new_inline(b"inline_12_by"),
        StringView::new_outline(s_fast13, 0, off_fast13),
        StringView::new_outline(s_fast16, 0, off_fast16),
        StringView::new_outline(&s_long, 0, off_long),
        StringView::new_outline(s_tail13, 0, off_tail13),
    ];
    let b0 = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: views0,
                buffers: BufferBackingList::One(BufferBacking::from_tracked(Arc::new(
                    TrackedBuf::new(raw0),
                ))),
            },
        )],
        6,
        0,
    );

    // Multi-buffer batch with 14B and 16B outline strings across 2 buffers.
    let raw_a = b"fourteen_bytes".to_vec();
    let raw_b = b"sixteen_bytes_b2".to_vec();
    let views1 = vec![
        StringView::new_outline(&raw_a, 0, 0),
        StringView::new_outline(&raw_b, 1, 0),
    ];
    let b1 = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: views1,
                buffers: BufferBackingList::Many(vec![
                    BufferBacking::from_tracked(Arc::new(TrackedBuf::new(raw_a.clone()))),
                    BufferBacking::from_tracked(Arc::new(TrackedBuf::new(raw_b.clone()))),
                ]),
            },
        )],
        2,
        1,
    );

    let expected: Vec<String> = vec![
        String::new(),
        String::from("inline_12_by"),
        String::from_utf8(s_fast13.to_vec()).unwrap(),
        String::from_utf8(s_fast16.to_vec()).unwrap(),
        String::from_utf8(s_long).unwrap(),
        String::from_utf8(s_tail13.to_vec()).unwrap(),
        String::from_utf8(raw_a).unwrap(),
        String::from_utf8(raw_b).unwrap(),
    ];

    for dict_enc in [false, true] {
        let mut out = Vec::new();
        let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions {
            compression: CompressionCodec::Snappy,
            dictionary_encoding: dict_enc,
            ..ParquetWriteOptions::default()
        })
        .unwrap();
        w.begin(&["s"], &[LogicalType::Utf8], &mut out).unwrap();
        w.write_batch(&b0, &mut out).unwrap();
        w.write_batch(&b1, &mut out).unwrap();
        w.finish(&mut out).unwrap();

        let src = ParquetSource::with_options(
            Arc::new(OwnedReadAt::from_vec(out)),
            ParquetReadOptions::default(),
        )
        .unwrap();
        let mut got = Vec::new();
        let mut st = src.new_worker_state();
        while let Some(mut m) = src.claim_morsel() {
            let mut batch = VectorBatch::new_with_schema(&[LogicalType::Utf8], 0);
            while src.next_batch(&mut m, &mut st, &mut batch).unwrap() {
                for r in 0..batch.len() {
                    let ScalarValue::Utf8(s) = batch.columns[0].slice_row_typed_scalar(r) else {
                        panic!("expected Utf8");
                    };
                    got.push(s);
                }
            }
        }
        assert_eq!(got, expected, "mismatch with dict_enc={dict_enc}");
    }
}

#[test]
fn var_dict_abandonment_unmasked_masked_multibatch_and_long_strings() {
    use crate::formats::parquet::read_parquet_batches;
    use crate::host::{InlineExecutor, NeverCancel};

    let make_sv_col = |vals: &[Option<String>]| -> ColumnVector<'static> {
        let mut raw = Vec::new();
        let mut views = Vec::with_capacity(vals.len());
        let mut bm = ValidityBitmap::all_valid(vals.len());
        let mut has_null = false;
        for (i, opt) in vals.iter().enumerate() {
            match opt {
                Some(s) => {
                    let b = s.as_bytes();
                    if let Some(inl) = StringView::try_new_inline(b) {
                        views.push(inl);
                    } else {
                        let off = raw.len() as u32;
                        raw.extend_from_slice(b);
                        views.push(StringView::new_outline(b, 0, off));
                    }
                }
                None => {
                    views.push(StringView::EMPTY);
                    bm.set_null(i);
                    has_null = true;
                }
            }
        }
        let buffers = if raw.is_empty() {
            BufferBackingList::Empty
        } else {
            BufferBackingList::One(BufferBacking::from_vec(raw))
        };
        ColumnVector::with_validity(
            LogicalType::Utf8,
            ColumnData::StringView { views, buffers },
            has_null.then_some(bm),
        )
    };

    // 1. Unmasked + masked abandonment crossing DICT_PROBE_ROWS (256) in single and multi-batch
    //    with inline (<=12B), outline (13..=16B), and long (>16B and >64B) strings.
    let n = 340usize;
    let uniq_vals: Vec<Option<String>> = (0..n)
        .map(|i| {
            Some(match i % 3 {
                0 => alloc::format!("k{i:04}"),        // inline <= 12B
                1 => alloc::format!("outline_{i:06}"), // 14B outline
                _ => alloc::format!("long_payload_value_{i:08}_tail"), // > 16B outline
            })
        })
        .collect();
    let masked_vals: Vec<Option<String>> = (0..n)
        .map(|i| {
            if i % 9 == 0 {
                None
            } else {
                Some(alloc::format!("masked_unique_str_{i:05}"))
            }
        })
        .collect();
    // Low-cardinality long strings (> MAX_STAT_BYTES = 64B) staying in VarDict (var_rank = None).
    let long_dict_vals: Vec<Option<String>> = (0..n)
        .map(|i| {
            if i % 11 == 0 {
                None
            } else {
                let ch = if i % 2 == 0 { 'A' } else { 'B' };
                Some(core::iter::repeat_n(ch, 80).collect())
            }
        })
        .collect();

    // Nullable struct wrapping high-cardinality + low-cardinality strings (triggers masked
    // VarDict abandonment inside shred_col_bulk across 64-bit bitmap word boundaries!).
    let mut st_bm = ValidityBitmap::all_valid(n);
    for i in 0..n {
        if i % 13 == 0 || (64..128).contains(&i) {
            st_bm.set_null(i);
        }
    }
    let st_col = ColumnVector::with_validity(
        LogicalType::Struct(Arc::from([
            (Box::from("hi"), LogicalType::Utf8),
            (Box::from("lo"), LogicalType::Utf8),
        ])),
        ColumnData::Struct {
            fields: vec![
                (Box::from("hi"), make_sv_col(&uniq_vals)),
                (Box::from("lo"), make_sv_col(&long_dict_vals)),
            ],
            len: n,
        },
        Some(st_bm),
    );

    let batch_full = VectorBatch::dense(
        vec![
            make_sv_col(&uniq_vals),
            make_sv_col(&masked_vals),
            make_sv_col(&long_dict_vals),
            st_col,
        ],
        n,
        0,
    );
    // Also test multi-batch crossing row 256 (batch A = 256 rows, batch B = remaining 84 rows)
    // plus mixing StringView with Constant Utf8.
    let batch_a = VectorBatch::dense(
        vec![
            make_sv_col(&uniq_vals[..256]),
            make_sv_col(&masked_vals[..256]),
        ],
        256,
        0,
    );
    let batch_b = VectorBatch::dense(
        vec![
            make_sv_col(&uniq_vals[256..]),
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::Constant {
                    value: ScalarValue::Utf8(String::from("const_val")),
                    len: n - 256,
                },
            ),
        ],
        n - 256,
        1,
    );

    // Round-trip full batch with page_rows=100 (tests multi-page VarDict + VarBytes stats).
    let schema: Vec<LogicalType> = batch_full
        .columns
        .iter()
        .map(|c| c.logical_type.clone())
        .collect();
    let mut out = Vec::new();
    let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions {
        compression: CompressionCodec::Snappy,
        dictionary_encoding: true,
        page_rows: 100,
        row_group_rows: 200, // forces non-64-aligned `start = 200` on second RG!
        ..ParquetWriteOptions::default()
    })
    .unwrap();
    w.begin(&["u", "m", "l", "st"], &schema, &mut out).unwrap();
    w.write_batch(&batch_full, &mut out).unwrap();
    w.finish(&mut out).unwrap();

    let got = read_parquet_batches(
        Arc::new(OwnedReadAt::from_vec(out)),
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let mut got_rows = Vec::new();
    for b in &got {
        for r in 0..b.len() {
            got_rows.push(
                b.columns
                    .iter()
                    .map(|c| c.slice_row_typed_scalar(r))
                    .collect::<Vec<_>>(),
            );
        }
    }
    assert_eq!(got_rows.len(), n);
    for (r, row_vals) in got_rows.iter().enumerate() {
        for (ci, got_v) in row_vals.iter().enumerate() {
            assert_eq!(
                *got_v,
                batch_full.columns[ci].slice_row_typed_scalar(r),
                "mismatch at row {r} col {ci}"
            );
        }
    }

    // Round-trip multi-batch crossing exact 256 boundary + Constant column.
    let schema_ab = vec![LogicalType::Utf8, LogicalType::Utf8];
    let mut out_ab = Vec::new();
    let mut w_ab = ParquetBatchWriter::with_options(ParquetWriteOptions {
        compression: CompressionCodec::Snappy,
        dictionary_encoding: true,
        ..ParquetWriteOptions::default()
    })
    .unwrap();
    w_ab.begin(&["a", "b"], &schema_ab, &mut out_ab).unwrap();
    w_ab.write_batch(&batch_a, &mut out_ab).unwrap();
    w_ab.write_batch(&batch_b, &mut out_ab).unwrap();
    w_ab.finish(&mut out_ab).unwrap();

    let got_ab = read_parquet_batches(
        Arc::new(OwnedReadAt::from_vec(out_ab)),
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let mut row = 0usize;
    for b in &got_ab {
        for r in 0..b.len() {
            let (src_b, src_r) = if row < 256 {
                (&batch_a, row)
            } else {
                (&batch_b, row - 256)
            };
            assert_eq!(
                b.columns[0].slice_row_typed_scalar(r),
                src_b.columns[0].slice_row_typed_scalar(src_r)
            );
            assert_eq!(
                b.columns[1].slice_row_typed_scalar(r),
                src_b.columns[1].slice_row_typed_scalar(src_r)
            );
            row += 1;
        }
    }
    assert_eq!(row, n);
}

#[test]
fn bulk_shred_nested_struct_list_map_multipage_and_all_primitives() {
    use crate::formats::parquet::read_parquet_batches;
    use crate::host::{InlineExecutor, NeverCancel};

    let n = 200usize;
    let mut bm = ValidityBitmap::all_valid(n);
    for i in 0..n {
        if i % 17 == 0 {
            bm.set_null(i);
        }
    }
    let bools: Vec<u8> = (0..n).map(|i| u8::from(i % 2 == 0)).collect();
    let i32s: Vec<i32> = (0..n).map(|i| i as i32 - 50).collect();
    let i64s: Vec<i64> = (0..n).map(|i| (i as i64) * 1000).collect();
    let u64s: Vec<u64> = (0..n).map(|i| (i as u64) + 1_000_000).collect();
    let f64s: Vec<f64> = (0..n).map(|i| (i as f64) * 0.5).collect();
    let decs: Vec<i128> = (0..n).map(|i| (i as i128) * 123_456_789).collect();
    let ts_s: Vec<i64> = (0..n).map(|i| 1_700_000_000 + i as i64).collect();
    let st_col = ColumnVector::with_validity(
        LogicalType::Struct(Arc::from([
            (Box::from("b"), LogicalType::Bool),
            (Box::from("i32"), LogicalType::Int32),
            (Box::from("i64"), LogicalType::Int64),
            (Box::from("u64"), LogicalType::UInt64),
            (Box::from("f64"), LogicalType::Float64),
            (
                Box::from("dec"),
                LogicalType::Decimal {
                    precision: 25,
                    scale: 4,
                },
            ),
            (
                Box::from("ts"),
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Second,
                    tz_id: 1,
                },
            ),
            (Box::from("nil"), LogicalType::Null),
        ])),
        ColumnData::Struct {
            fields: vec![
                (
                    Box::from("b"),
                    ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(bools)),
                ),
                (
                    Box::from("i32"),
                    ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(i32s)),
                ),
                (
                    Box::from("i64"),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(i64s)),
                ),
                (
                    Box::from("u64"),
                    ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(u64s)),
                ),
                (
                    Box::from("f64"),
                    ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(f64s)),
                ),
                (
                    Box::from("dec"),
                    ColumnVector::new(
                        LogicalType::Decimal {
                            precision: 25,
                            scale: 4,
                        },
                        ColumnData::FlatI128(decs),
                    ),
                ),
                (
                    Box::from("ts"),
                    ColumnVector::new(
                        LogicalType::Timestamp64 {
                            unit: TimeUnit::Second,
                            tz_id: 1,
                        },
                        ColumnData::FlatI64(ts_s),
                    ),
                ),
                (
                    Box::from("nil"),
                    ColumnVector::new(
                        LogicalType::Null,
                        ColumnData::Constant {
                            value: ScalarValue::Null,
                            len: n,
                        },
                    ),
                ),
            ],
            len: n,
        },
        Some(bm),
    );

    // Non-empty List<Utf8> with nullable elements + non-empty Map<Utf8, Int64> with nullable vals.
    let mut list_offs = vec![0u32];
    let mut list_views = Vec::new();
    let mut list_bm = ValidityBitmap::with_capacity(n * 2);
    let mut map_offs = vec![0u32];
    let mut map_keys = Vec::new();
    let mut map_vals = Vec::new();
    let mut map_vbm = ValidityBitmap::with_capacity(n * 2);
    for i in 0..n {
        list_views.push(StringView::new_inline(if i % 2 == 0 {
            b"a"
        } else {
            b"bb"
        }));
        list_bm.push(true);
        if i % 3 != 0 {
            list_views.push(StringView::EMPTY);
            list_bm.push(false);
        }
        list_offs.push(list_views.len() as u32);

        map_keys.push(StringView::new_inline(b"k1"));
        map_vals.push(i as i64);
        map_vbm.push(i % 5 != 0);
        if i % 2 == 0 {
            map_keys.push(StringView::new_inline(b"k2"));
            map_vals.push((i as i64) * -3);
            map_vbm.push(true);
        }
        map_offs.push(map_keys.len() as u32);
    }
    let list_col = ColumnVector::new(
        LogicalType::List(Box::new(LogicalType::Utf8)),
        ColumnData::List {
            offsets: list_offs,
            values: Box::new(ColumnVector::with_validity(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: list_views,
                    buffers: BufferBackingList::Empty,
                },
                Some(list_bm),
            )),
        },
    );
    let entry_lt = LogicalType::Struct(Arc::from([
        (Box::from("key"), LogicalType::Utf8),
        (Box::from("value"), LogicalType::Int64),
    ]));
    let map_len = map_keys.len();
    let map_col = ColumnVector::new(
        LogicalType::List(Box::new(entry_lt.clone())),
        ColumnData::List {
            offsets: map_offs,
            values: Box::new(ColumnVector::new(
                entry_lt,
                ColumnData::Struct {
                    fields: vec![
                        (
                            Box::from("key"),
                            ColumnVector::new(
                                LogicalType::Utf8,
                                ColumnData::StringView {
                                    views: map_keys,
                                    buffers: BufferBackingList::Empty,
                                },
                            ),
                        ),
                        (
                            Box::from("value"),
                            ColumnVector::with_validity(
                                LogicalType::Int64,
                                ColumnData::FlatI64(map_vals),
                                Some(map_vbm),
                            ),
                        ),
                    ],
                    len: map_len,
                },
            )),
        },
    );

    let batch = VectorBatch::dense(vec![st_col, list_col, map_col], n, 0);
    let schema: Vec<LogicalType> = batch
        .columns
        .iter()
        .map(|c| c.logical_type.clone())
        .collect();

    // Write with small page_rows=37 to exercise multi-page SWAR rep-level splitting.
    let mut out = Vec::new();
    let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions {
        compression: CompressionCodec::Snappy,
        map_columns: vec![2],
        page_rows: 37,
        row_group_rows: 130,
        ..ParquetWriteOptions::default()
    })
    .unwrap();
    w.begin(&["st", "lst", "mp"], &schema, &mut out).unwrap();
    w.write_batch(&batch, &mut out).unwrap();
    w.finish(&mut out).unwrap();

    let got = read_parquet_batches(
        Arc::new(OwnedReadAt::from_vec(out)),
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let mut row = 0usize;
    for b in &got {
        for r in 0..b.len() {
            for ci in 0..3 {
                let got_v = b.columns[ci].slice_row_typed_scalar(r);
                let exp_v = batch.columns[ci].slice_row_typed_scalar(row);
                if ci == 0 {
                    // Timestamp64(Second) is normalized to Millisecond on Parquet write.
                    if let (ScalarValue::Struct(gv), ScalarValue::Struct(ev)) = (&got_v, &exp_v) {
                        assert_eq!(gv.len(), ev.len());
                        for (fi, ((gn, gval), (en, eval))) in gv.iter().zip(ev.iter()).enumerate() {
                            assert_eq!(gn, en);
                            if fi == 6 {
                                if let (
                                    ScalarValue::Timestamp64 {
                                        ticks: gt,
                                        unit: TimeUnit::Millisecond,
                                        tz_id: gtz,
                                    },
                                    ScalarValue::Timestamp64 {
                                        ticks: et,
                                        unit: TimeUnit::Second,
                                        tz_id: etz,
                                    },
                                ) = (gval, eval)
                                {
                                    assert_eq!(*gt, *et * 1_000);
                                    assert_eq!(gtz, etz);
                                } else {
                                    panic!("unexpected timestamp field at row {row}: {gval:?}");
                                }
                            } else {
                                assert_eq!(gval, eval, "struct field {fi} mismatch row {row}");
                            }
                        }
                    } else {
                        assert_eq!(got_v, exp_v, "null struct mismatch row {row}");
                    }
                } else {
                    assert_eq!(got_v, exp_v, "col {ci} mismatch row {row}");
                }
            }
            row += 1;
        }
    }
    assert_eq!(row, n);
}
