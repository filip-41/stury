use super::super::tests_nested::{make_list_col, make_struct_col, read_all_rows, write_batches};
use super::*;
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
                    TrackedBuf::new(raw0, None),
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
                    BufferBacking::from_tracked(Arc::new(TrackedBuf::new(raw_a.clone(), None))),
                    BufferBacking::from_tracked(Arc::new(TrackedBuf::new(raw_b.clone(), None))),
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
        let out = write_batches(
            &["s"],
            &[b0.clone(), b1.clone()],
            ParquetWriteOptions {
                compression: CompressionCodec::Snappy,
                dictionary_encoding: dict_enc,
                ..ParquetWriteOptions::default()
            },
        );
        let (_, rows) = read_all_rows(out, false);
        let got: Vec<String> = rows
            .into_iter()
            .map(|mut r| match r.remove(0) {
                ScalarValue::Utf8(s) => s,
                _ => panic!("expected Utf8"),
            })
            .collect();
        assert_eq!(got, expected, "mismatch with dict_enc={dict_enc}");
    }
}

#[test]
fn var_dict_abandonment_unmasked_masked_multibatch_and_long_strings() {
    let make_sv_col = |vals: &[Option<String>]| -> ColumnVector<'static> {
        let refs: Vec<Option<&str>> = vals.iter().map(Option::as_deref).collect();
        crate::model::columnar::make_utf8_col(&refs)
    };

    let n = 340usize;
    let uniq_vals: Vec<Option<String>> = (0..n)
        .map(|i| {
            Some(match i % 3 {
                0 => alloc::format!("k{i:04}"),
                1 => alloc::format!("outline_{i:06}"),
                _ => alloc::format!("long_payload_value_{i:08}_tail"),
            })
        })
        .collect();
    let masked_vals: Vec<Option<String>> = (0..n)
        .map(|i| (i % 9 != 0).then(|| alloc::format!("masked_unique_str_{i:05}")))
        .collect();
    let long_dict_vals: Vec<Option<String>> = (0..n)
        .map(|i| {
            (i % 11 != 0)
                .then(|| core::iter::repeat_n(if i % 2 == 0 { 'A' } else { 'B' }, 80).collect())
        })
        .collect();

    let st_nulls: Vec<usize> = (0..n)
        .filter(|i| i % 13 == 0 || (64..128).contains(i))
        .collect();
    let st_col = make_struct_col(
        vec![
            ("hi", make_sv_col(&uniq_vals)),
            ("lo", make_sv_col(&long_dict_vals)),
        ],
        &st_nulls,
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

    let out = write_batches(
        &["u", "m", "l", "st"],
        core::slice::from_ref(&batch_full),
        ParquetWriteOptions {
            compression: CompressionCodec::Snappy,
            dictionary_encoding: true,
            page_rows: 100,
            row_group_rows: 200,
            ..ParquetWriteOptions::default()
        },
    );
    let (_, got_rows) = read_all_rows(out, false);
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

    let out_ab = write_batches(
        &["a", "b"],
        &[batch_a.clone(), batch_b.clone()],
        ParquetWriteOptions {
            compression: CompressionCodec::Snappy,
            dictionary_encoding: true,
            ..ParquetWriteOptions::default()
        },
    );
    let (_, got_ab) = read_all_rows(out_ab, false);
    assert_eq!(got_ab.len(), n);
    for (row, vals) in got_ab.iter().enumerate() {
        let (src_b, src_r) = if row < 256 {
            (&batch_a, row)
        } else {
            (&batch_b, row - 256)
        };
        assert_eq!(vals[0], src_b.columns[0].slice_row_typed_scalar(src_r));
        assert_eq!(vals[1], src_b.columns[1].slice_row_typed_scalar(src_r));
    }
}

#[test]
fn bulk_shred_nested_struct_list_map_multipage_and_all_primitives() {
    let n = 200usize;
    let st_nulls: Vec<usize> = (0..n).filter(|i| i % 17 == 0).collect();
    let dec_lt = LogicalType::Decimal {
        precision: 25,
        scale: 4,
    };
    let ts_lt = LogicalType::Timestamp64 {
        unit: TimeUnit::Second,
        tz_id: 1,
    };
    let st_col = make_struct_col(
        vec![
            (
                "b",
                ColumnVector::new(
                    LogicalType::Bool,
                    ColumnData::FlatBool((0..n).map(|i| u8::from(i % 2 == 0)).collect()),
                ),
            ),
            (
                "i32",
                ColumnVector::new(
                    LogicalType::Int32,
                    ColumnData::FlatI32((0..n).map(|i| i as i32 - 50).collect()),
                ),
            ),
            (
                "i64",
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..n).map(|i| (i as i64) * 1000).collect()),
                ),
            ),
            (
                "u64",
                ColumnVector::new(
                    LogicalType::UInt64,
                    ColumnData::FlatU64((0..n).map(|i| (i as u64) + 1_000_000).collect()),
                ),
            ),
            (
                "f64",
                ColumnVector::new(
                    LogicalType::Float64,
                    ColumnData::FlatF64((0..n).map(|i| (i as f64) * 0.5).collect()),
                ),
            ),
            (
                "dec",
                ColumnVector::new(
                    dec_lt,
                    ColumnData::FlatI128((0..n).map(|i| (i as i128) * 123_456_789).collect()),
                ),
            ),
            (
                "ts",
                ColumnVector::new(
                    ts_lt,
                    ColumnData::FlatI64((0..n).map(|i| 1_700_000_000 + i as i64).collect()),
                ),
            ),
            (
                "nil",
                ColumnVector::new(
                    LogicalType::Null,
                    ColumnData::Constant {
                        value: ScalarValue::Null,
                        len: n,
                    },
                ),
            ),
        ],
        &st_nulls,
    );

    let (mut list_offs, mut list_views, mut list_bm) =
        (vec![0u32], Vec::new(), ValidityBitmap::with_capacity(n * 2));
    let (mut map_offs, mut map_keys, mut map_vals, mut map_vbm) = (
        vec![0u32],
        Vec::new(),
        Vec::new(),
        ValidityBitmap::with_capacity(n * 2),
    );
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
    let list_col = make_list_col(
        list_offs,
        ColumnVector::with_validity(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: list_views,
                buffers: BufferBackingList::Empty,
            },
            Some(list_bm),
        ),
        &[],
    );
    let map_col = make_list_col(
        map_offs,
        make_struct_col(
            vec![
                (
                    "key",
                    ColumnVector::new(
                        LogicalType::Utf8,
                        ColumnData::StringView {
                            views: map_keys,
                            buffers: BufferBackingList::Empty,
                        },
                    ),
                ),
                (
                    "value",
                    ColumnVector::with_validity(
                        LogicalType::Int64,
                        ColumnData::FlatI64(map_vals),
                        Some(map_vbm),
                    ),
                ),
            ],
            &[],
        ),
        &[],
    );

    let batch = VectorBatch::dense(vec![st_col, list_col, map_col], n, 0);
    let out = write_batches(
        &["st", "lst", "mp"],
        core::slice::from_ref(&batch),
        ParquetWriteOptions {
            compression: CompressionCodec::Snappy,
            map_columns: vec![2],
            page_rows: 37,
            row_group_rows: 130,
            ..ParquetWriteOptions::default()
        },
    );
    let (_, got_rows) = read_all_rows(out, false);
    assert_eq!(got_rows.len(), n);
    for (row, vals) in got_rows.iter().enumerate() {
        for (ci, got_v) in vals.iter().enumerate() {
            let exp_v = batch.columns[ci].slice_row_typed_scalar(row);
            if ci == 0 {
                if let (ScalarValue::Struct(gv), ScalarValue::Struct(ev)) = (got_v, &exp_v) {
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
                    assert_eq!(*got_v, exp_v, "null struct mismatch row {row}");
                }
            } else {
                assert_eq!(*got_v, exp_v, "col {ci} mismatch row {row}");
            }
        }
    }
}
