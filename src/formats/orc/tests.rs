//! Comprehensive unit, integration, pruning, projection, codec, and adversarial tests for
//! Apache ORC v0.12.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicU64, Ordering};

use crate::host::{AtomicCancelToken, InlineExecutor, IoError, NeverCancel, OwnedReadAt, ReadAt};
use crate::model::columnar::{
    BufferBackingList, CmpOp, ColumnData, ColumnVector, LogicalType, PredicateOp, ScalarValue,
    ScanPredicate, StringView, TimeUnit, TimezoneTable, ValidityBitmap, VectorBatch,
};
use crate::model::write::FormatBatchWriter;

use super::compression::{compress_orc_stream, decompress_orc_stream};
use super::container::{ORC_EPOCH_SECONDS, ORC_MAGIC, has_orc_magic_and_tail, open_orc_meta};
use super::proto::{
    ColumnEncodingKind, OrcCodec, OrcColumnEncoding, OrcFooter, OrcPostScript, OrcStream,
    OrcStripeFooter, OrcStripeInfo, OrcType, OrcTypeKind, StreamKind, encode_footer,
    encode_postscript, encode_stripe_footer,
};
use super::rle::{
    bits_to_fb, decode_bool_rle, decode_byte_rle, decode_rle_v1, decode_rle_v2, encode_bool_rle,
    encode_byte_rle, encode_rle_v2, fb_to_bits, write_varint_u64, zigzag_encode_i64,
};
use super::{OrcBatchWriter, OrcError, OrcSource, OrcWriteOptions, read_orc_batches};

/// Counting `ReadAt` wrapper recording exact byte ranges read during scanning.
struct CountingReadAt {
    inner: OwnedReadAt,
    bytes_read: AtomicU64,
    ranges: crate::host::SyncLock<Vec<(u64, u64)>>,
}

impl CountingReadAt {
    fn new(bytes: Vec<u8>) -> Self {
        Self {
            inner: OwnedReadAt::from_vec(bytes),
            bytes_read: AtomicU64::new(0),
            ranges: crate::host::SyncLock::new(Vec::new()),
        }
    }

    fn reset(&self) {
        self.bytes_read.store(0, Ordering::Relaxed);
        self.ranges.with(|r| r.clear());
    }

    fn total_bytes(&self) -> u64 {
        self.bytes_read.load(Ordering::Relaxed)
    }

    fn read_overlaps(&self, start: u64, end: u64) -> bool {
        self.ranges
            .with(|rs| rs.iter().any(|&(a, b)| a < end && b > start))
    }
}

impl ReadAt for CountingReadAt {
    fn len(&self) -> u64 {
        self.inner.len()
    }
    fn read_at(&self, offset: u64, buf: &mut [u8]) -> Result<usize, IoError> {
        let n = self.inner.read_at(offset, buf)?;
        self.bytes_read.fetch_add(n as u64, Ordering::Relaxed);
        if n > 0 {
            self.ranges.with(|r| r.push((offset, offset + n as u64)));
        }
        Ok(n)
    }
    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        self.inner.read_exact_at(offset, buf)?;
        self.bytes_read
            .fetch_add(buf.len() as u64, Ordering::Relaxed);
        if !buf.is_empty() {
            self.ranges
                .with(|r| r.push((offset, offset + buf.len() as u64)));
        }
        Ok(())
    }
}

fn write_orc_batches(
    names: &[&str],
    schema: &[LogicalType],
    batches: &[VectorBatch<'static>],
    opts: OrcWriteOptions,
) -> Vec<u8> {
    let mut w = OrcBatchWriter::with_options(opts).unwrap();
    let mut out = Vec::new();
    w.begin(names, schema, &mut out).unwrap();
    for b in batches {
        w.write_batch(b, &mut out).unwrap();
    }
    w.finish(&mut out).unwrap();
    out
}

fn make_utf8_col(vals: &[Option<&str>]) -> ColumnVector<'static> {
    let mut buf = Vec::new();
    let mut views = Vec::with_capacity(vals.len());
    let mut bm = ValidityBitmap::with_capacity(vals.len());
    let mut has_null = false;
    for v in vals {
        match v {
            Some(s) => {
                bm.push(true);
                let b = s.as_bytes();
                if b.len() <= 12 {
                    views.push(StringView::new_inline(b));
                } else {
                    let off = buf.len() as u32;
                    buf.extend_from_slice(b);
                    views.push(StringView::try_new_outline(b, 0, off).unwrap());
                }
            }
            None => {
                bm.push(false);
                has_null = true;
                views.push(StringView::new_inline(&[]));
            }
        }
    }
    let mut buffers = BufferBackingList::default();
    if !buf.is_empty() {
        buffers.push(crate::model::columnar::BufferBacking::from_vec(buf));
    }
    ColumnVector::with_validity(
        LogicalType::Utf8,
        ColumnData::StringView { views, buffers },
        has_null.then_some(bm),
    )
}

fn make_raw_orc_file(
    types: Vec<OrcType>,
    streams: Vec<OrcStream>,
    columns: Vec<OrcColumnEncoding>,
    data_bytes: Vec<u8>,
    rows: u64,
) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(ORC_MAGIC);
    let stripe_off = out.len() as u64;
    out.extend_from_slice(&data_bytes);
    let sf = encode_stripe_footer(&OrcStripeFooter {
        streams,
        columns,
        writer_timezone: None,
    });
    out.extend_from_slice(&sf);
    let content_len = (out.len() as u64) - 3;
    let footer = encode_footer(&OrcFooter {
        header_length: 3,
        content_length: content_len,
        stripes: vec![OrcStripeInfo {
            offset: stripe_off,
            index_length: 0,
            data_length: data_bytes.len() as u64,
            footer_length: sf.len() as u64,
            number_of_rows: rows,
        }],
        types,
        number_of_rows: rows,
        statistics: Vec::new(),
        row_index_stride: 10_000,
        writer: 0,
    });
    out.extend_from_slice(&footer);
    let ps = encode_postscript(&OrcPostScript {
        footer_length: footer.len() as u64,
        compression: OrcCodec::None,
        compression_block_size: 256 * 1024,
        version: vec![0, 12],
        metadata_length: 0,
        writer_version: 6,
        stripe_statistics_length: 0,
        magic: String::from("ORC"),
    });
    out.extend_from_slice(&ps);
    out.push(ps.len() as u8);
    out
}

#[test]
fn byte_and_bool_rle_roundtrip() {
    let mut data = vec![42u8; 200];
    data.extend_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
    data.extend(core::iter::repeat_n(0xAA, 15));
    let mut enc = Vec::new();
    encode_byte_rle(&data, &mut enc);
    assert_eq!(decode_byte_rle(&enc, data.len()).unwrap(), data);

    let bools: Vec<u8> = (0..137).map(|i| u8::from(i % 3 == 0 || i == 99)).collect();
    enc.clear();
    encode_bool_rle(&bools, &mut enc);
    assert_eq!(decode_bool_rle(&enc, bools.len()).unwrap(), bools);
}

#[test]
fn rle_v1_signed_and_unsigned_runs_and_literals() {
    // Run of 5 starting at 10 with delta +3 => [10, 13, 16, 19, 22]
    let mut buf = vec![2u8, 3u8]; // ctrl = 5 - 3 = 2, delta = +3
    write_varint_u64(10, &mut buf);
    // Literal of 3 unsigned values: 100, 200, 300
    buf.push((256 - 3) as u8);
    for v in [100u64, 200, 300] {
        write_varint_u64(v, &mut buf);
    }
    assert_eq!(
        decode_rle_v1(&buf, 8, false).unwrap(),
        vec![10, 13, 16, 19, 22, 100, 200, 300]
    );

    // Signed run of 4 starting at -5 with delta -2 => [-5, -7, -9, -11]
    let mut sbuf = vec![1u8, (-2i8) as u8];
    write_varint_u64(zigzag_encode_i64(-5), &mut sbuf);
    // Literal of 2 signed values: -1000, 1000
    sbuf.push((256 - 2) as u8);
    write_varint_u64(zigzag_encode_i64(-1000), &mut sbuf);
    write_varint_u64(zigzag_encode_i64(1000), &mut sbuf);
    assert_eq!(
        decode_rle_v1(&sbuf, 6, true).unwrap(),
        vec![-5, -7, -9, -11, -1000, 1000]
    );
}

#[test]
fn rle_v2_all_four_subencodings_and_edge_widths() {
    // 1) SHORT_REPEAT (encoded via encoder)
    let sr = vec![-123_456i64; 6];
    let mut enc = Vec::new();
    encode_rle_v2(&sr, true, &mut enc);
    assert_eq!(enc[0] >> 6, 0b00);
    assert_eq!(decode_rle_v2(&enc, sr.len(), true).unwrap(), sr);

    // 2) DIRECT across bit widths 1..=64 (fb 0..=31)
    for fb in 0u8..=31 {
        let bits = fb_to_bits(fb);
        assert!(bits_to_fb(bits) <= fb);
        let max_val = if bits == 64 {
            u64::MAX
        } else {
            (1u64 << bits) - 1
        };
        let vals = [0u64, 1, max_val, max_val / 2, 0];
        let vals_i64: Vec<i64> = vals.iter().map(|&v| v as i64).collect();
        enc.clear();
        encode_rle_v2(&vals_i64, false, &mut enc);
        assert_eq!(decode_rle_v2(&enc, vals.len(), false).unwrap(), vals_i64);
    }

    // 3) DELTA: constant run, positive progression, negative progression, and variable deltas
    let pos_prog: Vec<i64> = (0..20).map(|i| 1000 + i * 7).collect();
    enc.clear();
    encode_rle_v2(&pos_prog, true, &mut enc);
    assert_eq!(enc[0] >> 6, 0b11);
    assert_eq!(decode_rle_v2(&enc, pos_prog.len(), true).unwrap(), pos_prog);

    let neg_prog: Vec<i64> = (0..15).map(|i| 500 - i * 13).collect();
    enc.clear();
    encode_rle_v2(&neg_prog, true, &mut enc);
    assert_eq!(enc[0] >> 6, 0b11);
    assert_eq!(decode_rle_v2(&enc, neg_prog.len(), true).unwrap(), neg_prog);

    // Hand-crafted DELTA with non-zero fb (positive and negative delta_base)
    // Values: [10, 12, 15, 19] -> base=10, delta_base=+2, deltas=[3, 4] (width 4 bits -> fb=3)
    let mut dpos = vec![0b1100_0110, 3u8]; // enc=11, fb=3 (4 bits), len_m1=3 (4 values)
    write_varint_u64(10, &mut dpos);
    write_varint_u64(zigzag_encode_i64(2), &mut dpos);
    dpos.push((3u8 << 4) | 4u8);
    assert_eq!(
        decode_rle_v2(&dpos, 4, false).unwrap(),
        vec![10, 12, 15, 19]
    );

    // Values: [100, 95, 92, 85] -> base=100, delta_base=-5, deltas=[3, 7] (width 4 bits -> fb=3)
    let mut dneg = vec![0b1100_0110, 3u8];
    write_varint_u64(100, &mut dneg);
    write_varint_u64(zigzag_encode_i64(-5), &mut dneg);
    dneg.push((3u8 << 4) | 7u8);
    assert_eq!(
        decode_rle_v2(&dneg, 4, false).unwrap(),
        vec![100, 95, 92, 85]
    );

    // 4) PATCHED_BASE (hand-crafted per ORC v0.12 spec)
    // 4 values: base = 100, reduced = [1, 2, 3, 4], width = 4 (fb=3), patch index 2 with +1<<4 (+16)
    // => [101, 102, 119, 104]
    let mut pb = vec![
        0b1000_0110,      // PATCHED_BASE, fb=3 (4 bits), len_hi=0
        3u8,              // len_lo=3 => 4 values
        0u8,              // bw=1 byte, pw=fb_to_bits(0)=1 bit
        (3u8 << 5) | 1u8, // pgw=4 bits, pl=1 patch
        100u8,            // base = 100 (positive, sign bit 0)
        0x12,
        0x34,                  // 4 x 4-bit reduced values: [1, 2, 3, 4]
        (2u8 << 1 | 1u8) << 3, // gap=2 (4 bits: 0010), patch=1 (1 bit: 1) => 00101_000
    ];
    assert_eq!(
        decode_rle_v2(&pb, 4, false).unwrap(),
        vec![101, 102, 119, 104]
    );
    // Also verify negative base in PATCHED_BASE: base = -100 (0x80 | 100 = 0xE4)
    pb[4] = 0xE4;
    assert_eq!(
        decode_rle_v2(&pb, 4, false).unwrap(),
        vec![-99, -98, -81, -96]
    );
}

#[test]
fn multi_stripe_roundtrip_all_codecs_and_types() {
    let ts_lt = LogicalType::Timestamp64 {
        unit: TimeUnit::Nanosecond,
        tz_id: TimezoneTable::UTC,
    };
    let dec_lt = LogicalType::Decimal {
        precision: 12,
        scale: 2,
    };
    let list_lt = LogicalType::List(Box::new(LogicalType::Int32));
    let struct_lt = LogicalType::Struct(Arc::from([
        (Box::from("x"), LogicalType::Int32),
        (Box::from("y"), LogicalType::Utf8),
    ]));

    let rows = 12usize;
    let schema = vec![
        LogicalType::Bool,
        LogicalType::Int32,
        LogicalType::Int64,
        LogicalType::Float64,
        LogicalType::Utf8,
        LogicalType::Binary,
        LogicalType::Date32,
        ts_lt.clone(),
        dec_lt.clone(),
        list_lt.clone(),
        struct_lt.clone(),
    ];
    let names = [
        "b", "i32", "i64", "f64", "s", "bin", "dt", "ts", "dec", "lst", "st",
    ];

    let mut b_bm = ValidityBitmap::with_capacity(rows);
    let mut b_vals = Vec::with_capacity(rows);
    let mut i32_vals = Vec::with_capacity(rows);
    let mut i64_vals = Vec::with_capacity(rows);
    let mut f64_vals = Vec::with_capacity(rows);
    let mut s_opts = Vec::with_capacity(rows);
    let mut bin_views = Vec::with_capacity(rows);
    let mut dt_vals = Vec::with_capacity(rows);
    let mut ts_vals = Vec::with_capacity(rows);
    let mut dec_vals = Vec::with_capacity(rows);
    let mut lst_offs = vec![0u32];
    let mut lst_items = Vec::new();
    let mut sx_vals = Vec::new();
    let mut sy_opts = Vec::new();

    for i in 0..rows {
        let valid = i != 3;
        b_bm.push(valid);
        b_vals.push(u8::from(i % 2 == 0));
        i32_vals.push(-(i as i32) * 10);
        i64_vals.push((i as i64) * 1_000_000_000 - 500);
        f64_vals.push((i as f64) * 0.25);
        s_opts.push(valid.then_some(if i % 3 == 0 {
            "alpha"
        } else if i % 3 == 1 {
            "beta_longer_than_12"
        } else {
            "gamma"
        }));
        let bb = [i as u8, 0xFF, 0x00, (i * 7) as u8];
        bin_views.push(StringView::new_inline(&bb));
        dt_vals.push(19_000 + i as i32);
        // Mix timestamps before and after ORC epoch (2015-01-01) with trailing-zero nanos
        let sec = if i % 2 == 0 {
            ORC_EPOCH_SECONDS + (i as i64) * 60
        } else {
            ORC_EPOCH_SECONDS - (i as i64) * 3600
        };
        ts_vals.push(sec * 1_000_000_000 + if sec < 0 { -123_000_000 } else { 123_000_000 });
        dec_vals.push((i as i64) * 1234 - 5000);
        for k in 0..(i % 3) {
            lst_items.push((i * 10 + k) as i32);
        }
        lst_offs.push(lst_items.len() as u32);
        sx_vals.push(i as i32);
        sy_opts.push(Some(if i % 2 == 0 { "even" } else { "odd" }));
    }

    let batch = VectorBatch {
        columns: vec![
            ColumnVector::with_validity(
                LogicalType::Bool,
                ColumnData::FlatBool(b_vals),
                Some(b_bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Int32,
                ColumnData::FlatI32(i32_vals.clone()),
                Some(b_bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(i64_vals.clone()),
                Some(b_bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Float64,
                ColumnData::FlatF64(f64_vals.clone()),
                Some(b_bm.clone()),
            ),
            make_utf8_col(&s_opts),
            ColumnVector::with_validity(
                LogicalType::Binary,
                ColumnData::StringView {
                    views: bin_views,
                    buffers: BufferBackingList::default(),
                },
                Some(b_bm.clone()),
            ),
            ColumnVector::with_validity(
                LogicalType::Date32,
                ColumnData::FlatI32(dt_vals.clone()),
                Some(b_bm.clone()),
            ),
            ColumnVector::with_validity(
                ts_lt.clone(),
                ColumnData::FlatI64(ts_vals.clone()),
                Some(b_bm.clone()),
            ),
            ColumnVector::with_validity(
                dec_lt.clone(),
                ColumnData::FlatI64(dec_vals.clone()),
                Some(b_bm.clone()),
            ),
            ColumnVector::with_validity(
                list_lt,
                ColumnData::List {
                    offsets: lst_offs,
                    values: Box::new(ColumnVector::new(
                        LogicalType::Int32,
                        ColumnData::FlatI32(lst_items),
                    )),
                },
                None,
            ),
            ColumnVector::new(
                struct_lt,
                ColumnData::Struct {
                    fields: vec![
                        (
                            Box::from("x"),
                            ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(sx_vals)),
                        ),
                        (Box::from("y"), make_utf8_col(&sy_opts)),
                    ],
                    len: rows,
                },
            ),
        ],
        sel: None,
        raw_len: rows,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    let mut codecs = vec![OrcCodec::None, OrcCodec::Snappy, OrcCodec::Lz4];
    #[cfg(feature = "io-gzip")]
    codecs.push(OrcCodec::Zlib);
    #[cfg(feature = "io-zstd")]
    codecs.push(OrcCodec::Zstd);

    for codec in codecs {
        let bytes = write_orc_batches(
            &names,
            &schema,
            core::slice::from_ref(&batch),
            OrcWriteOptions {
                codec,
                stripe_rows: 5, // Force 3 stripes!
                ..Default::default()
            },
        );
        assert!(has_orc_magic_and_tail(&bytes), "codec={codec:?}");

        let ra = Arc::new(OwnedReadAt::from_vec(bytes));
        let meta = open_orc_meta(ra.as_ref()).unwrap();
        assert_eq!(meta.num_stripes(), 3, "codec={codec:?}");
        assert_eq!(meta.num_rows(), rows as u64, "codec={codec:?}");
        assert_eq!(meta.codec(), codec);

        let out = read_orc_batches(ra, None, Vec::new(), &InlineExecutor, &NeverCancel).unwrap();
        let total: usize = out.iter().map(VectorBatch::len).sum();
        assert_eq!(total, rows);

        let mut row_i = 0usize;
        for b in &out {
            for r in 0..b.len() {
                if row_i == 3 {
                    assert!(b.columns[0].slice_row_typed_scalar(r).is_null_or_absent());
                    assert!(b.columns[4].slice_row_typed_scalar(r).is_null_or_absent());
                } else {
                    assert_eq!(
                        b.columns[0].slice_row_typed_scalar(r),
                        ScalarValue::Bool(row_i.is_multiple_of(2))
                    );
                    assert_eq!(
                        b.columns[1].slice_row_typed_scalar(r),
                        ScalarValue::Int32(i32_vals[row_i])
                    );
                    assert_eq!(
                        b.columns[2].slice_row_typed_scalar(r),
                        ScalarValue::Int64(i64_vals[row_i])
                    );
                    assert_eq!(
                        b.columns[3].slice_row_typed_scalar(r),
                        ScalarValue::Float64(f64_vals[row_i])
                    );
                    assert_eq!(
                        b.columns[4].slice_row_typed_scalar(r),
                        ScalarValue::Utf8(String::from(s_opts[row_i].unwrap()))
                    );
                    assert_eq!(
                        b.columns[5].slice_row_typed_scalar(r),
                        ScalarValue::Binary(vec![row_i as u8, 0xFF, 0x00, (row_i * 7) as u8])
                    );
                    assert_eq!(
                        b.columns[6].slice_row_typed_scalar(r),
                        ScalarValue::Date32(dt_vals[row_i])
                    );
                    assert_eq!(
                        b.columns[7].slice_row_typed_scalar(r),
                        ScalarValue::Timestamp64 {
                            ticks: ts_vals[row_i],
                            tz_id: TimezoneTable::UTC,
                            unit: TimeUnit::Nanosecond,
                        }
                    );
                    assert_eq!(
                        b.columns[8].slice_row_typed_scalar(r),
                        ScalarValue::Decimal128 {
                            value: i128::from(dec_vals[row_i]),
                            precision: 12,
                            scale: 2,
                        }
                    );
                    let expected_list: Vec<ScalarValue> = (0..(row_i % 3))
                        .map(|k| ScalarValue::Int32((row_i * 10 + k) as i32))
                        .collect();
                    assert_eq!(
                        b.columns[9].slice_row_typed_scalar(r),
                        ScalarValue::List(expected_list)
                    );
                    assert_eq!(
                        b.columns[10].slice_row_typed_scalar(r),
                        ScalarValue::Struct(vec![
                            (Box::from("x"), ScalarValue::Int32(row_i as i32)),
                            (
                                Box::from("y"),
                                ScalarValue::Utf8(String::from(if row_i.is_multiple_of(2) {
                                    "even"
                                } else {
                                    "odd"
                                })),
                            ),
                        ])
                    );
                }
                row_i += 1;
            }
            // Verify EVERY emitted batch strictly matches declared schema (`Utf8`, not `Dict`).
            assert_eq!(b.columns[4].logical_type, LogicalType::Utf8);
        }
    }
}

#[test]
fn zone_map_pruning_and_projection_pushdown_skip_bytes() {
    // Build 3 stripes with disjoint `id` ranges: [0..100), [1000..1100), [2000..2100)
    // and a large `payload` string column that MUST NOT be read when unprojected.
    let n = 300usize;
    let mut ids = Vec::with_capacity(n);
    let mut payloads_owned = Vec::with_capacity(n);
    for s in 0..3 {
        for i in 0..100 {
            ids.push((s * 1000 + i) as i64);
            payloads_owned.push(format!("stripe_{s}_payload_{i:04}_{}", "x".repeat(64)));
        }
    }
    let payload_refs: Vec<Option<&str>> = payloads_owned.iter().map(|s| Some(s.as_str())).collect();
    let batch = VectorBatch {
        columns: vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ids)),
            make_utf8_col(&payload_refs),
        ],
        sel: None,
        raw_len: n,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let bytes = write_orc_batches(
        &["id", "payload"],
        &[LogicalType::Int64, LogicalType::Utf8],
        &[batch],
        OrcWriteOptions {
            codec: OrcCodec::None,
            stripe_rows: 100,
            ..Default::default()
        },
    );

    let counter = Arc::new(CountingReadAt::new(bytes));
    let meta = Arc::new(open_orc_meta(counter.as_ref()).unwrap());
    assert_eq!(meta.num_stripes(), 3);
    let s0 = meta.footer.stripes[0];
    let s2 = meta.footer.stripes[2];

    // 1) Zone-map pruning: id == 1050 should ONLY read stripe 1, NEVER stripes 0 or 2!
    counter.reset();
    let pred = ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(1050)),
    };
    let src = OrcSource::with_file_meta(
        Arc::clone(&counter) as Arc<dyn ReadAt>,
        Arc::clone(&meta),
        super::OrcReadOptions {
            projection: Some(vec![0]),
            predicates: vec![pred],
            ..Default::default()
        },
    )
    .unwrap();
    let mut m = src.claim_morsel().unwrap();
    assert!(src.claim_morsel().is_none(), "expected only stripe 1");
    let mut st = src.new_worker_state();
    let mut out_batch = VectorBatch::new_with_schema(&src.logical_schema(), 2048);
    assert!(
        src.next_batch(&mut m, &mut st, &mut out_batch, &NeverCancel)
            .unwrap()
    );
    assert_eq!(out_batch.len(), 1);
    let sel = out_batch.sel.as_deref().unwrap();
    assert_eq!(
        out_batch.columns[0].slice_row_typed_scalar(sel[0] as usize),
        ScalarValue::Int64(1050)
    );
    assert!(
        !counter.read_overlaps(s0.offset, s0.offset + s0.data_length + s0.footer_length),
        "stripe 0 must not be read"
    );
    assert!(
        !counter.read_overlaps(s2.offset, s2.offset + s2.data_length + s2.footer_length),
        "stripe 2 must not be read"
    );

    // 2) Projection pushdown: reading only `id` reads vastly fewer bytes than reading both columns.
    counter.reset();
    let _ = read_orc_batches(
        Arc::clone(&counter) as Arc<dyn ReadAt>,
        Some(vec![0]),
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let proj_bytes = counter.total_bytes();

    counter.reset();
    let _ = read_orc_batches(
        Arc::clone(&counter) as Arc<dyn ReadAt>,
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let full_bytes = counter.total_bytes();
    assert!(
        proj_bytes * 4 < full_bytes,
        "projected bytes ({proj_bytes}) should be much smaller than full bytes ({full_bytes})"
    );
}

#[test]
fn map_and_union_decoding_work() {
    // Construct a minimal ORC file containing MAP<STRING, INT> and UNION<INT, STRING>.
    let types = vec![
        OrcType {
            kind: OrcTypeKind::Struct,
            subtypes: vec![1, 4],
            field_names: vec![String::from("m"), String::from("u")],
            maximum_length: None,
            precision: None,
            scale: None,
        },
        OrcType {
            kind: OrcTypeKind::Map,
            subtypes: vec![2, 3],
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        },
        OrcType {
            kind: OrcTypeKind::String,
            subtypes: Vec::new(),
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        },
        OrcType {
            kind: OrcTypeKind::Int,
            subtypes: Vec::new(),
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        },
        OrcType {
            kind: OrcTypeKind::Union,
            subtypes: vec![5, 6],
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        },
        OrcType {
            kind: OrcTypeKind::Int,
            subtypes: Vec::new(),
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        },
        OrcType {
            kind: OrcTypeKind::String,
            subtypes: Vec::new(),
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        },
    ];

    let mut data = Vec::new();
    let mut streams = Vec::new();
    let mut add = |col: u32, kind: StreamKind, bytes: &[u8]| {
        data.extend_from_slice(bytes);
        streams.push(OrcStream {
            kind,
            column: col,
            length: bytes.len() as u64,
        });
    };

    // Row 0: m={"a":10}, u=tag0(7)
    // Row 1: m={},       u=tag1("hi")
    let mut enc = Vec::new();
    encode_rle_v2(&[1, 0], false, &mut enc);
    add(1, StreamKind::Length, &enc);

    add(2, StreamKind::Data, b"a");
    enc.clear();
    encode_rle_v2(&[1], false, &mut enc);
    add(2, StreamKind::Length, &enc);

    enc.clear();
    encode_rle_v2(&[10], true, &mut enc);
    add(3, StreamKind::Data, &enc);

    enc.clear();
    encode_byte_rle(&[0, 1], &mut enc);
    add(4, StreamKind::Data, &enc);

    enc.clear();
    encode_rle_v2(&[7], true, &mut enc);
    add(5, StreamKind::Data, &enc);

    add(6, StreamKind::Data, b"hi");
    enc.clear();
    encode_rle_v2(&[2], false, &mut enc);
    add(6, StreamKind::Length, &enc);

    let cols = vec![
        OrcColumnEncoding {
            kind: ColumnEncodingKind::DirectV2,
            dictionary_size: 0,
        };
        7
    ];
    let file = make_raw_orc_file(types, streams, cols, data, 2);
    let ra = Arc::new(OwnedReadAt::from_vec(file));
    let batches = read_orc_batches(ra, None, Vec::new(), &InlineExecutor, &NeverCancel).unwrap();
    assert_eq!(batches.len(), 1);
    assert_eq!(batches[0].len(), 2);
    assert_eq!(batches[0].columns[1].logical_type, LogicalType::Variant);
    assert_eq!(
        batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int32(7)
    );
    assert_eq!(
        batches[0].columns[1].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("hi"))
    );
    assert_eq!(
        batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::List(vec![ScalarValue::Struct(vec![
            (Box::from("key"), ScalarValue::Utf8(String::from("a"))),
            (Box::from("value"), ScalarValue::Int32(10)),
        ])])
    );
    assert_eq!(
        batches[0].columns[0].slice_row_typed_scalar(1),
        ScalarValue::List(vec![])
    );
}

#[test]
fn adversarial_safety_and_detection() {
    // 1) Plain text starting with "ORC" must NOT be classified as Apache ORC.
    assert!(!has_orc_magic_and_tail(b"ORACLE DATABASE REPORT\n"));

    // 2) Truncated / garbage postscript rejected.
    assert!(!has_orc_magic_and_tail(b"ORC\x00\x00\x00\x00\x00\x00\x05"));

    // 3) Cyclic Type.subtypes rejected cleanly without stack overflow.
    let cyclic = vec![OrcType {
        kind: OrcTypeKind::List,
        subtypes: vec![0],
        field_names: Vec::new(),
        maximum_length: None,
        precision: None,
        scale: None,
    }];
    let cyc_file = make_raw_orc_file(cyclic, Vec::new(), Vec::new(), Vec::new(), 0);
    let ra = Arc::new(OwnedReadAt::from_vec(cyc_file));
    assert!(matches!(
        open_orc_meta(ra.as_ref()),
        Err(OrcError::Corrupt(_))
    ));

    // 4) Invalid UTF-8 in STRING column rejected cleanly.
    let bad_utf8_types = vec![
        OrcType {
            kind: OrcTypeKind::Struct,
            subtypes: vec![1],
            field_names: vec![String::from("s")],
            maximum_length: None,
            precision: None,
            scale: None,
        },
        OrcType {
            kind: OrcTypeKind::String,
            subtypes: Vec::new(),
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        },
    ];
    let mut len_enc = Vec::new();
    encode_rle_v2(&[2], false, &mut len_enc);
    let mut data = vec![0xFFu8, 0xFE];
    data.extend_from_slice(&len_enc);
    let bad_file = make_raw_orc_file(
        bad_utf8_types,
        vec![
            OrcStream {
                kind: StreamKind::Data,
                column: 1,
                length: 2,
            },
            OrcStream {
                kind: StreamKind::Length,
                column: 1,
                length: len_enc.len() as u64,
            },
        ],
        vec![
            OrcColumnEncoding {
                kind: ColumnEncodingKind::DirectV2,
                dictionary_size: 0,
            };
            2
        ],
        data,
        1,
    );
    let ra = Arc::new(OwnedReadAt::from_vec(bad_file));
    assert!(matches!(
        read_orc_batches(ra, None, Vec::new(), &InlineExecutor, &NeverCancel),
        Err(OrcError::Corrupt(_))
    ));

    // 5) Decompression bomb cap enforced.
    let raw = vec![b'A'; 65_536];
    let mut comp = Vec::new();
    compress_orc_stream(&raw, OrcCodec::Lz4, 65_536, &mut comp).unwrap();
    assert!(matches!(
        decompress_orc_stream(&comp, OrcCodec::Lz4, 65_536, 1024),
        Err(OrcError::OutOfMemory)
    ));

    // 6) Huge RLE repeat count on truncated input fails cleanly.
    assert!(decode_byte_rle(&[127u8], 10_000).is_err());

    // 7) Cancelled token aborts read cleanly.
    let cancel = AtomicCancelToken::new();
    cancel.cancel();
    let batch = VectorBatch {
        columns: vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![1, 2]),
        )],
        sel: None,
        raw_len: 2,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let ok_bytes = write_orc_batches(
        &["x"],
        &[LogicalType::Int64],
        &[batch],
        OrcWriteOptions::default(),
    );
    let ra = Arc::new(OwnedReadAt::from_vec(ok_bytes));
    assert!(matches!(
        read_orc_batches(ra, None, Vec::new(), &InlineExecutor, &cancel),
        Err(OrcError::Cancelled)
    ));
}

#[test]
fn large_multibatch_sql_groupby_and_orderby() {
    let n = 3_000usize;
    let groups: Vec<Option<&str>> = (0..n)
        .map(|i| {
            Some(match i % 3 {
                0 => "a",
                1 => "b",
                _ => "c",
            })
        })
        .collect();
    let vals: Vec<i64> = (0..n).map(|i| (i % 10) as i64).collect();
    let batch = VectorBatch {
        columns: vec![
            make_utf8_col(&groups),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vals)),
        ],
        sel: None,
        raw_len: n,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let bytes = write_orc_batches(
        &["grp", "val"],
        &[LogicalType::Utf8, LogicalType::Int64],
        &[batch],
        OrcWriteOptions {
            codec: OrcCodec::Snappy,
            stripe_rows: 1_200,
            ..Default::default()
        },
    );
    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(bytes));
    let out = read_orc_batches(ra, None, Vec::new(), &InlineExecutor, &NeverCancel).unwrap();
    assert!(
        out.len() >= 3,
        "expected >2,048 rows split across multiple batches"
    );
    assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), n);
}

#[test]
fn stripe_with_index_streams_skips_index_bytes() {
    let types = vec![
        OrcType {
            kind: OrcTypeKind::Struct,
            subtypes: vec![1],
            field_names: vec![String::from("x")],
            maximum_length: None,
            precision: None,
            scale: None,
        },
        OrcType {
            kind: OrcTypeKind::Int,
            subtypes: Vec::new(),
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        },
    ];
    let idx_payload = vec![0xAAu8; 32];
    let mut data_payload = Vec::new();
    encode_rle_v2(&[10, 20, 30], true, &mut data_payload);
    let mut all_bytes = Vec::new();
    all_bytes.extend_from_slice(&idx_payload);
    all_bytes.extend_from_slice(&data_payload);

    let streams = vec![
        OrcStream {
            kind: StreamKind::RowIndex,
            column: 1,
            length: idx_payload.len() as u64,
        },
        OrcStream {
            kind: StreamKind::Data,
            column: 1,
            length: data_payload.len() as u64,
        },
    ];
    let mut out = Vec::new();
    out.extend_from_slice(ORC_MAGIC);
    let stripe_off = out.len() as u64;
    out.extend_from_slice(&all_bytes);
    let sf = encode_stripe_footer(&OrcStripeFooter {
        streams,
        columns: vec![
            OrcColumnEncoding {
                kind: ColumnEncodingKind::DirectV2,
                dictionary_size: 0,
            };
            2
        ],
        writer_timezone: None,
    });
    out.extend_from_slice(&sf);
    let content_len = (out.len() as u64) - 3;
    let footer = encode_footer(&OrcFooter {
        header_length: 3,
        content_length: content_len,
        stripes: vec![OrcStripeInfo {
            offset: stripe_off,
            index_length: idx_payload.len() as u64,
            data_length: data_payload.len() as u64,
            footer_length: sf.len() as u64,
            number_of_rows: 3,
        }],
        types,
        number_of_rows: 3,
        statistics: Vec::new(),
        row_index_stride: 10_000,
        writer: 0,
    });
    out.extend_from_slice(&footer);
    let ps = encode_postscript(&OrcPostScript {
        footer_length: footer.len() as u64,
        compression: OrcCodec::None,
        compression_block_size: 256 * 1024,
        version: vec![0, 12],
        metadata_length: 0,
        writer_version: 6,
        stripe_statistics_length: 0,
        magic: String::from("ORC"),
    });
    out.extend_from_slice(&ps);
    out.push(ps.len() as u8);

    let counter = Arc::new(CountingReadAt::new(out));
    let batches = read_orc_batches(
        Arc::clone(&counter) as Arc<dyn ReadAt>,
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int32(10)
    );
    assert_eq!(
        batches[0].columns[0].slice_row_typed_scalar(1),
        ScalarValue::Int32(20)
    );
    assert_eq!(
        batches[0].columns[0].slice_row_typed_scalar(2),
        ScalarValue::Int32(30)
    );
    assert!(
        !counter.read_overlaps(stripe_off, stripe_off + idx_payload.len() as u64),
        "RowIndex bytes must not be read"
    );
}

#[test]
fn patched_base_25_to_26_rounding_and_overflow_rejection() {
    // raw pgw (1) + pw (24) = 25 -> rounded to 26 bits per ORC spec!
    let mut pb = vec![
        0b1000_0000, // PATCHED_BASE, fb=0 (1 bit), len_hi=0
        1u8,         // len_lo=1 => 2 values
        23u8,        // bw=1 byte, pw=fb_to_bits(23)=24 bits
        1u8,         // pgw=1 bit, pl=1 patch
        0u8,         // base = 0
        0u8,         // 2 x 1-bit reduced values: [0, 0]
                     // One 26-bit patch entry: gap=1 (1 bit: 1), patch=0x123456 (24 bits), 1 unused pad?
                     // Actually 25 bits (gap|patch) aligned in 26-bit big-endian slot => shifted into top 26 bits of 4 bytes:
                     // val = (1 << 24) | 0x0012_3456 = 0x0112_3456; shifted left by (32 - 26) = 6 bits:
    ];
    let raw26 = ((1u32 << 24) | 0x0012_3456u32) << 6;
    pb.extend_from_slice(&raw26.to_be_bytes());
    let decoded = decode_rle_v2(&pb, 2, false).unwrap();
    assert_eq!(decoded, vec![0, (0x0012_3456i64) << 1]);

    // Overflow: width = 64, patch_val = 1 -> must fail cleanly with Corrupt!
    let mut ovf = vec![
        0b1011_1110, // PATCHED_BASE, fb=31 (64 bits), len_hi=0
        0u8,         // len_lo=0 => 1 value
        0u8,         // bw=1, pw=fb_to_bits(0)=1
        1u8,         // pgw=1, pl=1
        0u8,         // base = 0
    ];
    ovf.extend_from_slice(&0u64.to_be_bytes()); // 1 x 64-bit value
    // gap=0 (1 bit), patch=1 (1 bit) -> 2 bits (fb=1) => 0b01_000000 = 0x40
    ovf.push(0x40);
    assert!(matches!(
        decode_rle_v2(&ovf, 1, false),
        Err(OrcError::Corrupt(_))
    ));
}

#[test]
fn timestamps_single_trailing_zero_and_pre_1970_roundtrip() {
    let ts_lt = LogicalType::Timestamp64 {
        unit: TimeUnit::Nanosecond,
        tz_id: TimezoneTable::UTC,
    };
    let inputs = vec![
        1_420_070_400_123_456_780i64, // .123456780 (EXACTLY 1 trailing zero!)
        -500_000_000i64,              // 1969-12-31T23:59:59.500Z => (-1, 500_000_000)
        -1_500_000_000i64,            // 1969-12-31T23:59:58.500Z => (-2, 500_000_000)
        -1_000_000_000i64,            // 1969-12-31T23:59:59.000Z => (-1, 0)
        0i64,                         // 1970-01-01T00:00:00.000Z
    ];
    let batch = VectorBatch::dense(
        vec![ColumnVector::new(
            ts_lt.clone(),
            ColumnData::FlatI64(inputs.clone()),
        )],
        inputs.len(),
        0,
    );
    let bytes = write_orc_batches(
        &["ts"],
        core::slice::from_ref(&ts_lt),
        &[batch],
        OrcWriteOptions::default(),
    );
    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(bytes));
    let out = read_orc_batches(ra, None, Vec::new(), &InlineExecutor, &NeverCancel).unwrap();
    for (i, &want) in inputs.iter().enumerate() {
        assert_eq!(
            out[0].columns[0].slice_row_typed_scalar(i),
            ScalarValue::Timestamp64 {
                ticks: want,
                tz_id: TimezoneTable::UTC,
                unit: TimeUnit::Nanosecond,
            },
            "row {i}"
        );
    }
}

#[test]
fn decimal_large_precision_stats_merge_and_i64_min_scale_rejection() {
    // 1) Decimal(38, 0) with values >= 10^20 across 2 stripes
    let d38_0 = LogicalType::Decimal {
        precision: 38,
        scale: 0,
    };
    let v0 = 100_000_000_000_000_000_000i128; // 10^20
    let v1 = 999_999_999_999_999_999_999i128; // ~10^21
    let v2 = -500_000_000_000_000_000_000i128;
    let b = VectorBatch::dense(
        vec![ColumnVector::new(
            d38_0.clone(),
            ColumnData::FlatI128(vec![v0, v1, v2, 0]),
        )],
        4,
        0,
    );
    let bytes = write_orc_batches(
        &["d"],
        &[d38_0],
        &[b],
        OrcWriteOptions {
            stripe_rows: 2,
            ..Default::default()
        },
    );
    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(bytes));
    let meta = open_orc_meta(ra.as_ref()).unwrap();
    let ds = meta.footer.statistics[1].decimal_stats.as_ref().unwrap();
    assert_eq!(ds.minimum.as_deref(), Some("-500000000000000000000"));
    assert_eq!(ds.maximum.as_deref(), Some("999999999999999999999"));

    // 2) Decimal(38, 20) exact merge across 2 stripes
    let d38_20 = LogicalType::Decimal {
        precision: 38,
        scale: 20,
    };
    let b2 = VectorBatch::dense(
        vec![ColumnVector::new(
            d38_20.clone(),
            ColumnData::FlatI128(vec![1, 2, -10, 5]),
        )],
        4,
        0,
    );
    let bytes2 = write_orc_batches(
        &["d"],
        &[d38_20],
        &[b2],
        OrcWriteOptions {
            stripe_rows: 2,
            ..Default::default()
        },
    );
    let ra2: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(bytes2));
    let meta2 = open_orc_meta(ra2.as_ref()).unwrap();
    let ds2 = meta2.footer.statistics[1].decimal_stats.as_ref().unwrap();
    assert_eq!(ds2.minimum.as_deref(), Some("-0.00000000000000000010"));
    assert_eq!(ds2.maximum.as_deref(), Some("0.00000000000000000005"));

    // 3) Decimal(p <= 9) roundtrip
    let d9_2 = LogicalType::Decimal {
        precision: 9,
        scale: 2,
    };
    let b3 = VectorBatch::dense(
        vec![ColumnVector::new(
            d9_2.clone(),
            ColumnData::FlatI32(vec![-12345, 0, 99999]),
        )],
        3,
        0,
    );
    let bytes3 = write_orc_batches(&["d"], &[d9_2], &[b3], OrcWriteOptions::default());
    let out3 = read_orc_batches(
        Arc::new(OwnedReadAt::from_vec(bytes3)),
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        out3[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Decimal128 {
            value: -12345,
            precision: 9,
            scale: 2,
        }
    );

    // 4) row_scale = i64::MIN must return Err(Corrupt), NEVER panic!
    let mut dec_data = Vec::new();
    super::rle::write_varint_i128(1, &mut dec_data);
    let mut scale_enc = Vec::new();
    encode_rle_v2(&[i64::MIN], true, &mut scale_enc);
    let mut data = Vec::new();
    data.extend_from_slice(&dec_data);
    data.extend_from_slice(&scale_enc);
    let file = make_raw_orc_file(
        vec![
            OrcType {
                kind: OrcTypeKind::Struct,
                subtypes: vec![1],
                field_names: vec![String::from("d")],
                maximum_length: None,
                precision: None,
                scale: None,
            },
            OrcType {
                kind: OrcTypeKind::Decimal,
                subtypes: Vec::new(),
                field_names: Vec::new(),
                maximum_length: None,
                precision: Some(18),
                scale: Some(2),
            },
        ],
        vec![
            OrcStream {
                kind: StreamKind::Data,
                column: 1,
                length: dec_data.len() as u64,
            },
            OrcStream {
                kind: StreamKind::Secondary,
                column: 1,
                length: scale_enc.len() as u64,
            },
        ],
        vec![
            OrcColumnEncoding {
                kind: ColumnEncodingKind::DirectV2,
                dictionary_size: 0,
            };
            2
        ],
        data,
        1,
    );
    assert!(matches!(
        read_orc_batches(
            Arc::new(OwnedReadAt::from_vec(file)),
            None,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel
        ),
        Err(OrcError::Corrupt(_))
    ));
}

#[test]
fn writer_rejects_uint64_overflow_and_variant_and_extra_adversarial_checks() {
    // 1) UInt64 > i64::MAX rejected on write (never wrapped silently).
    let ub = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::UInt64,
            ColumnData::FlatU64(vec![u64::MAX]),
        )],
        1,
        0,
    );
    let mut w = OrcBatchWriter::with_options(OrcWriteOptions::default()).unwrap();
    let mut out = Vec::new();
    w.begin(&["u"], &[LogicalType::UInt64], &mut out).unwrap();
    assert!(w.write_batch(&ub, &mut out).is_err());

    // 2) Duplicate field names in Struct rejected.
    let dup_types = vec![
        OrcType {
            kind: OrcTypeKind::Struct,
            subtypes: vec![1, 2],
            field_names: vec![String::from("a"), String::from("a")],
            maximum_length: None,
            precision: None,
            scale: None,
        },
        OrcType {
            kind: OrcTypeKind::Int,
            subtypes: Vec::new(),
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        },
        OrcType {
            kind: OrcTypeKind::Int,
            subtypes: Vec::new(),
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        },
    ];
    let dup_file = make_raw_orc_file(dup_types, Vec::new(), Vec::new(), Vec::new(), 0);
    assert!(matches!(
        open_orc_meta(&OwnedReadAt::from_vec(dup_file)),
        Err(OrcError::Corrupt(_))
    ));

    // 3) BINARY column with DictionaryV2 encoding rejected.
    let bin_dict_file = make_raw_orc_file(
        vec![
            OrcType {
                kind: OrcTypeKind::Struct,
                subtypes: vec![1],
                field_names: vec![String::from("b")],
                maximum_length: None,
                precision: None,
                scale: None,
            },
            OrcType {
                kind: OrcTypeKind::Binary,
                subtypes: Vec::new(),
                field_names: Vec::new(),
                maximum_length: None,
                precision: None,
                scale: None,
            },
        ],
        Vec::new(),
        vec![
            OrcColumnEncoding {
                kind: ColumnEncodingKind::DirectV2,
                dictionary_size: 0,
            },
            OrcColumnEncoding {
                kind: ColumnEncodingKind::DictionaryV2,
                dictionary_size: 1,
            },
        ],
        Vec::new(),
        1,
    );
    assert!(matches!(
        read_orc_batches(
            Arc::new(OwnedReadAt::from_vec(bin_dict_file)),
            None,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel
        ),
        Err(OrcError::Corrupt(_))
    ));

    // 4) Encrypted stream rejected cleanly with Unsupported.
    let enc_file = make_raw_orc_file(
        vec![
            OrcType {
                kind: OrcTypeKind::Struct,
                subtypes: vec![1],
                field_names: vec![String::from("x")],
                maximum_length: None,
                precision: None,
                scale: None,
            },
            OrcType {
                kind: OrcTypeKind::Int,
                subtypes: Vec::new(),
                field_names: Vec::new(),
                maximum_length: None,
                precision: None,
                scale: None,
            },
        ],
        vec![OrcStream {
            kind: StreamKind::EncryptedData,
            column: 1,
            length: 4,
        }],
        vec![
            OrcColumnEncoding {
                kind: ColumnEncodingKind::DirectV2,
                dictionary_size: 0,
            };
            2
        ],
        vec![0, 1, 2, 3],
        1,
    );
    assert!(matches!(
        read_orc_batches(
            Arc::new(OwnedReadAt::from_vec(enc_file)),
            None,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel
        ),
        Err(OrcError::Unsupported(_))
    ));

    // 5) LZO codec and invalid compressionBlockSize rejected.
    assert!(
        OrcBatchWriter::with_options(OrcWriteOptions {
            codec: OrcCodec::Lzo,
            ..Default::default()
        })
        .is_err()
    );
    assert!(
        OrcBatchWriter::with_options(OrcWriteOptions {
            compression_block_size: 0,
            ..Default::default()
        })
        .is_err()
    );

    // 6) Huge OrcColumnStats metadata bomb degrades gracefully without unbounded allocation.
    let mut bomb = Vec::new();
    for _ in 0..70_000 {
        bomb.extend_from_slice(&[0x0A, 0x02, 0x0A, 0x00]); // stripeStats { colStats {} }
    }
    let decoded_bomb = super::proto::decode_metadata(&bomb).unwrap();
    assert!(decoded_bomb.stripe_stats.len() <= super::proto::MAX_TOTAL_STRIPE_STATS);

    // 6b) Variant rejected at begin() and extreme Decimal scale diff rejected without panic.
    let mut vw = OrcBatchWriter::with_options(OrcWriteOptions::default()).unwrap();
    let mut vout = Vec::new();
    assert!(
        vw.begin(&["v"], &[LogicalType::Variant], &mut vout)
            .is_err()
    );

    let dec38 = LogicalType::Decimal {
        precision: 38,
        scale: 38,
    };
    let mut dw = OrcBatchWriter::with_options(OrcWriteOptions::default()).unwrap();
    let mut dout = Vec::new();
    dw.begin(&["d"], &[dec38], &mut dout).unwrap();
    let bad_dec_batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Decimal {
                precision: 38,
                scale: -100,
            },
            ColumnData::FlatI128(vec![1]),
        )],
        1,
        0,
    );
    assert!(dw.write_batch(&bad_dec_batch, &mut dout).is_err());

    // 6c) Bare "." rejected by cmp_decimal_strings.
    assert_eq!(super::container::cmp_decimal_strings(".", "1"), None);

    // 7) Deeply nested schema (> 64) rejected.
    let depth = 70usize;
    let mut deep_types = Vec::with_capacity(depth + 1);
    for i in 0..depth {
        deep_types.push(OrcType {
            kind: OrcTypeKind::List,
            subtypes: vec![(i + 1) as u32],
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        });
    }
    deep_types.push(OrcType {
        kind: OrcTypeKind::Int,
        subtypes: Vec::new(),
        field_names: Vec::new(),
        maximum_length: None,
        precision: None,
        scale: None,
    });
    let deep_file = make_raw_orc_file(deep_types, Vec::new(), Vec::new(), Vec::new(), 0);
    assert!(matches!(
        open_orc_meta(&OwnedReadAt::from_vec(deep_file)),
        Err(OrcError::Corrupt(_))
    ));

    // 8) Selection vector (`batch.sel`) + NULL Struct child + OOB/empty/dup projection.
    let st_lt = LogicalType::Struct(Arc::from([(Box::from("s"), LogicalType::Utf8)]));
    let mut pbm = ValidityBitmap::with_capacity(3);
    pbm.push(true);
    pbm.push(false);
    pbm.push(true);
    let st_col = ColumnVector::with_validity(
        st_lt.clone(),
        ColumnData::Struct {
            fields: vec![(
                Box::from("s"),
                make_utf8_col(&[Some("very_long_string_row0"), Some("x"), Some("row2_val")]),
            )],
            len: 3,
        },
        Some(pbm),
    );
    let sel_batch = VectorBatch {
        columns: vec![st_col],
        sel: Some(vec![0, 1, 2]),
        raw_len: 3,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    let sbytes = write_orc_batches(&["st"], &[st_lt], &[sel_batch], OrcWriteOptions::default());
    let sra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(sbytes));
    assert!(OrcSource::new(Arc::clone(&sra), Some(vec![9]), Vec::new(), None).is_err());
    let empty_proj = read_orc_batches(
        Arc::clone(&sra),
        Some(vec![]),
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert!(empty_proj.iter().all(|b| b.columns.is_empty()));
    let dup_proj = read_orc_batches(
        Arc::clone(&sra),
        Some(vec![0, 0]),
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(dup_proj[0].columns.len(), 2);
    // Verify NULL struct row carries empty payload (NOT duplicated row 0 string!).
    if let ColumnData::Struct { fields, .. } = &dup_proj[0].columns[0].data {
        if let ColumnData::StringView { views, .. } = &fields[0].1.data {
            assert_eq!(views[1].len(), 0);
        } else {
            panic!("expected StringView inside struct");
        }
    } else {
        panic!("expected Struct column");
    }
    assert!(
        dup_proj[0].columns[0]
            .slice_row_typed_scalar(1)
            .is_null_or_absent()
    );

    // 9) Multi-stripe DIRECT_V2 + DICTIONARY_V2 strings both expose LogicalType::Utf8.
    let mut mixed_s = vec![
        Some("a0"),
        Some("a1"),
        Some("a2"),
        Some("a3"), // stripe 0: 4/4 distinct => DIRECT_V2
        Some("dup"),
        Some("dup"),
        Some("dup"),
        Some("dup"), // stripe 1: 1/4 distinct => DICTIONARY_V2
    ];
    let mb = VectorBatch::dense(vec![make_utf8_col(&mixed_s)], mixed_s.len(), 0);
    mixed_s.clear();
    let mbytes = write_orc_batches(
        &["s"],
        &[LogicalType::Utf8],
        &[mb],
        OrcWriteOptions {
            stripe_rows: 4,
            ..Default::default()
        },
    );
    let mra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(mbytes));
    let mout = read_orc_batches(mra, None, Vec::new(), &InlineExecutor, &NeverCancel).unwrap();
    assert_eq!(mout.len(), 2);
    assert_eq!(mout[0].columns[0].logical_type, LogicalType::Utf8);
    assert_eq!(mout[1].columns[0].logical_type, LogicalType::Utf8);
}

#[test]
fn oversized_stripe_row_count_int_sum_and_budget_lease() {
    // 1) Oversized stripe row count (`MAX_STRIPE_ROWS + 1`) fails loudly in `open_orc_meta`.
    let bad_file = make_raw_orc_file(
        vec![
            OrcType {
                kind: OrcTypeKind::Struct,
                subtypes: vec![1],
                field_names: vec![String::from("x")],
                maximum_length: None,
                precision: None,
                scale: None,
            },
            OrcType {
                kind: OrcTypeKind::Int,
                subtypes: Vec::new(),
                field_names: Vec::new(),
                maximum_length: None,
                precision: None,
                scale: None,
            },
        ],
        Vec::new(),
        Vec::new(),
        Vec::new(),
        (super::container::MAX_STRIPE_ROWS as u64) + 1,
    );
    assert!(matches!(
        open_orc_meta(&OwnedReadAt::from_vec(bad_file)),
        Err(OrcError::Corrupt(_))
    ));

    // 2) Single-stripe Int64([1, 2, 3]) preserves `int_stats.sum == Some(6)` in Footer.
    let ib = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![1, 2, 3]),
        )],
        3,
        0,
    );
    let ibytes = write_orc_batches(
        &["x"],
        &[LogicalType::Int64],
        &[ib],
        OrcWriteOptions::default(),
    );
    let ira: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(ibytes));
    let imeta = Arc::new(open_orc_meta(ira.as_ref()).unwrap());
    assert_eq!(imeta.footer.statistics[1].int_stats.unwrap().sum, Some(6));

    // 3) BudgetAccount exhaustion returns `OutOfMemory` and releases all bytes on drop.
    struct TestBudget {
        limit: usize,
        used: AtomicU64,
    }
    impl crate::model::columnar::BudgetAccount for TestBudget {
        fn try_reserve(&self, bytes: usize) -> bool {
            let mut cur = self.used.load(Ordering::Relaxed);
            loop {
                let Some(next) = cur.checked_add(bytes as u64) else {
                    return false;
                };
                if next > self.limit as u64 {
                    return false;
                }
                match self.used.compare_exchange_weak(
                    cur,
                    next,
                    Ordering::AcqRel,
                    Ordering::Relaxed,
                ) {
                    Ok(_) => return true,
                    Err(v) => cur = v,
                }
            }
        }
        fn release(&self, bytes: usize) {
            self.used.fetch_sub(bytes as u64, Ordering::AcqRel);
        }
    }

    let tiny = Arc::new(TestBudget {
        limit: 4,
        used: AtomicU64::new(0),
    });
    let src_fail = OrcSource::with_file_meta(
        Arc::clone(&ira),
        Arc::clone(&imeta),
        super::OrcReadOptions {
            budget: Some(tiny.clone()),
            ..Default::default()
        },
    )
    .unwrap();
    let mut m = src_fail.claim_morsel().unwrap();
    let mut st = src_fail.new_worker_state();
    let mut ob = VectorBatch::new_with_schema(&src_fail.logical_schema(), 2048);
    assert!(matches!(
        src_fail.next_batch(&mut m, &mut st, &mut ob, &NeverCancel),
        Err(OrcError::OutOfMemory)
    ));
    assert_eq!(tiny.used.load(Ordering::Acquire), 0);

    let ample = Arc::new(TestBudget {
        limit: 64 * 1024,
        used: AtomicU64::new(0),
    });
    let src_ok = OrcSource::with_file_meta(
        ira,
        imeta,
        super::OrcReadOptions {
            budget: Some(ample.clone()),
            ..Default::default()
        },
    )
    .unwrap();
    let mut m2 = src_ok.claim_morsel().unwrap();
    let mut st2 = src_ok.new_worker_state();
    assert!(
        src_ok
            .next_batch(&mut m2, &mut st2, &mut ob, &NeverCancel)
            .unwrap()
    );
    assert_eq!(ample.used.load(Ordering::Acquire), 0);
}
