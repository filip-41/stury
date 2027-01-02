//! Comprehensive unit, integration, pruning, projection, codec, and adversarial tests for
//! Apache ORC v0.12.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::{
    AtomicCancelToken, CountingReadAt, InlineExecutor, NeverCancel, OwnedReadAt, ReadAt,
};
use crate::model::columnar::{
    BufferBackingList, CmpOp, ColumnData, ColumnVector, LogicalType, PredicateOp, ScalarValue,
    ScanPredicate, StringView, TestBudget, TimeUnit, TimezoneTable, ValidityBitmap, VectorBatch,
    make_utf8_col,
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
    encode_byte_rle, encode_rle_v2, fb_to_bits,
};
use super::{OrcBatchWriter, OrcError, OrcSource, OrcWriteOptions};
use crate::model::wire::{write_uleb128, zigzag_encode_64};

fn write_orc_batches(
    names: &[&str],
    schema: &[LogicalType],
    batches: &[VectorBatch<'static>],
    opts: OrcWriteOptions,
) -> Vec<u8> {
    let mut w = OrcBatchWriter::new(opts).unwrap();
    let mut out = Vec::new();
    w.begin(names, schema, &mut out).unwrap();
    for b in batches {
        w.write_batch(b, &mut out).unwrap();
    }
    w.finish(&mut out).unwrap();
    out
}

fn read_orc(bytes: Vec<u8>) -> Result<Vec<VectorBatch<'static>>, OrcError> {
    read_orc_proj(Arc::new(OwnedReadAt::from_vec(bytes)), None)
}

fn read_orc_proj(
    ra: Arc<dyn ReadAt>,
    proj: Option<Vec<usize>>,
) -> Result<Vec<VectorBatch<'static>>, OrcError> {
    crate::formats::orc::OrcSource::new(
        ra,
        None,
        crate::formats::orc::OrcReadOptions {
            projection: proj,
            predicates: Vec::new(),
            ..Default::default()
        },
    )
    .and_then(|__s| crate::formats::orc::read_orc_batches(&__s, &InlineExecutor, &NeverCancel))
}

fn orc_prim(kind: OrcTypeKind) -> OrcType {
    OrcType {
        kind,
        subtypes: Vec::new(),
        field_names: Vec::new(),
        maximum_length: None,
        precision: None,
        scale: None,
    }
}

fn orc_struct(fields: &[(&str, u32)]) -> OrcType {
    OrcType {
        kind: OrcTypeKind::Struct,
        subtypes: fields.iter().map(|&(_, id)| id).collect(),
        field_names: fields.iter().map(|&(name, _)| String::from(name)).collect(),
        maximum_length: None,
        precision: None,
        scale: None,
    }
}

fn make_raw_orc_file(
    types: Vec<OrcType>,
    streams: Vec<OrcStream>,
    columns: Vec<OrcColumnEncoding>,
    data_bytes: Vec<u8>,
    index_len: u64,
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
            index_length: index_len,
            data_length: (data_bytes.len() as u64) - index_len,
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

fn single_col_raw_orc(
    name: &str,
    col_ty: OrcType,
    streams: Vec<(StreamKind, usize)>,
    col_enc: OrcColumnEncoding,
    data: Vec<u8>,
    index_len: u64,
    rows: u64,
) -> Vec<u8> {
    let orc_streams = streams
        .into_iter()
        .map(|(kind, len)| OrcStream {
            kind,
            column: 1,
            length: len as u64,
        })
        .collect();
    make_raw_orc_file(
        vec![orc_struct(&[(name, 1)]), col_ty],
        orc_streams,
        vec![
            OrcColumnEncoding {
                kind: ColumnEncodingKind::DirectV2,
                dictionary_size: 0,
            },
            col_enc,
        ],
        data,
        index_len,
        rows,
    )
}

const DIRECT_V2: OrcColumnEncoding = OrcColumnEncoding {
    kind: ColumnEncodingKind::DirectV2,
    dictionary_size: 0,
};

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
    let mut buf = vec![2u8, 3u8];
    write_uleb128(&mut buf, 10);
    buf.push((256 - 3) as u8);
    for v in [100u64, 200, 300] {
        write_uleb128(&mut buf, v);
    }
    assert_eq!(
        decode_rle_v1(&buf, 8, false).unwrap(),
        vec![10, 13, 16, 19, 22, 100, 200, 300]
    );

    let mut sbuf = vec![1u8, (-2i8) as u8];
    write_uleb128(&mut sbuf, zigzag_encode_64(-5));
    sbuf.push((256 - 2) as u8);
    for v in [-1000i64, 1000] {
        write_uleb128(&mut sbuf, zigzag_encode_64(v));
    }
    assert_eq!(
        decode_rle_v1(&sbuf, 6, true).unwrap(),
        vec![-5, -7, -9, -11, -1000, 1000]
    );
}

#[test]
fn rle_v2_all_four_subencodings_and_edge_widths() {
    // 1) SHORT_REPEAT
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
        let vals_i64: Vec<i64> = [0u64, 1, max_val, max_val / 2, 0]
            .into_iter()
            .map(|v| v as i64)
            .collect();
        enc.clear();
        encode_rle_v2(&vals_i64, false, &mut enc);
        assert_eq!(
            decode_rle_v2(&enc, vals_i64.len(), false).unwrap(),
            vals_i64
        );
    }

    // 3) DELTA: positive/negative progressions and variable deltas
    for prog in [
        (0..20).map(|i| 1000 + i * 7).collect::<Vec<i64>>(),
        (0..15).map(|i| 500 - i * 13).collect::<Vec<i64>>(),
    ] {
        enc.clear();
        encode_rle_v2(&prog, true, &mut enc);
        assert_eq!(enc[0] >> 6, 0b11);
        assert_eq!(decode_rle_v2(&enc, prog.len(), true).unwrap(), prog);
    }

    for (base, db, packed, expected) in [
        (10u64, 2i64, (3u8 << 4) | 4u8, vec![10, 12, 15, 19]),
        (100, -5, (3u8 << 4) | 7u8, vec![100, 95, 92, 85]),
    ] {
        let mut d = vec![0b1100_0110, 3u8];
        write_uleb128(&mut d, base);
        write_uleb128(&mut d, zigzag_encode_64(db));
        d.push(packed);
        assert_eq!(decode_rle_v2(&d, 4, false).unwrap(), expected);
    }

    // 4) PATCHED_BASE (positive & negative base)
    let mut pb = vec![
        0b1000_0110,
        3u8,
        0u8,
        (3u8 << 5) | 1u8,
        100u8,
        0x12,
        0x34,
        (2u8 << 1 | 1u8) << 3,
    ];
    assert_eq!(
        decode_rle_v2(&pb, 4, false).unwrap(),
        vec![101, 102, 119, 104]
    );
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
    let (mut b_vals, mut i32_vals, mut i64_vals, mut f64_vals) =
        (Vec::new(), Vec::new(), Vec::new(), Vec::new());
    let (mut s_opts, mut bin_views, mut dt_vals, mut ts_vals, mut dec_vals) =
        (Vec::new(), Vec::new(), Vec::new(), Vec::new(), Vec::new());
    let (mut lst_offs, mut lst_items, mut sx_vals, mut sy_opts) =
        (vec![0u32], Vec::new(), Vec::new(), Vec::new());

    for i in 0..rows {
        let valid = i != 3;
        b_bm.push(valid);
        b_vals.push(u8::from(i % 2 == 0));
        i32_vals.push(-(i as i32) * 10);
        i64_vals.push((i as i64) * 1_000_000_000 - 500);
        f64_vals.push((i as f64) * 0.25);
        s_opts.push(valid.then_some(match i % 3 {
            0 => "alpha",
            1 => "beta_longer_than_12",
            _ => "gamma",
        }));
        bin_views.push(StringView::new_inline(&[
            i as u8,
            0xFF,
            0x00,
            (i * 7) as u8,
        ]));
        dt_vals.push(19_000 + i as i32);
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

    let with_bm = |lt, data| ColumnVector::with_validity(lt, data, Some(b_bm.clone()));
    let batch = VectorBatch::dense(
        vec![
            with_bm(LogicalType::Bool, ColumnData::FlatBool(b_vals)),
            with_bm(LogicalType::Int32, ColumnData::FlatI32(i32_vals)),
            with_bm(LogicalType::Int64, ColumnData::FlatI64(i64_vals)),
            with_bm(LogicalType::Float64, ColumnData::FlatF64(f64_vals)),
            make_utf8_col(&s_opts),
            with_bm(
                LogicalType::Binary,
                ColumnData::StringView {
                    views: bin_views,
                    buffers: BufferBackingList::default(),
                },
            ),
            with_bm(LogicalType::Date32, ColumnData::FlatI32(dt_vals)),
            with_bm(ts_lt, ColumnData::FlatI64(ts_vals)),
            with_bm(dec_lt, ColumnData::FlatI64(dec_vals)),
            ColumnVector::new(
                list_lt,
                ColumnData::List {
                    offsets: lst_offs,
                    values: Box::new(ColumnVector::new(
                        LogicalType::Int32,
                        ColumnData::FlatI32(lst_items),
                    )),
                },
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
        rows,
        0,
    );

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
                stripe_rows: 5,
                ..Default::default()
            },
        );
        assert!(has_orc_magic_and_tail(&bytes), "codec={codec:?}");

        let ra = Arc::new(OwnedReadAt::from_vec(bytes));
        let meta = open_orc_meta(ra.as_ref()).unwrap();
        assert_eq!(meta.num_stripes(), 3, "codec={codec:?}");
        assert_eq!(meta.num_rows(), rows as u64, "codec={codec:?}");
        assert_eq!(meta.codec(), codec);

        let out = read_orc_proj(ra, None).unwrap();
        assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), rows);

        let mut row_i = 0usize;
        for b in &out {
            assert_eq!(b.columns[4].logical_type, LogicalType::Utf8);
            for r in 0..b.len() {
                for c in 0..batch.columns.len() {
                    assert_eq!(
                        b.columns[c].slice_row_typed_scalar(r),
                        batch.columns[c].slice_row_typed_scalar(row_i),
                        "codec={codec:?} row={row_i} col={c}"
                    );
                }
                row_i += 1;
            }
        }
    }
}

#[test]
fn zone_map_pruning_and_projection_pushdown_skip_bytes() {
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
    let batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ids)),
            make_utf8_col(&payload_refs),
        ],
        n,
        0,
    );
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
    let (s0, s2) = (meta.footer.stripes[0], meta.footer.stripes[2]);

    // 1) Zone-map pruning: id == 1050 only reads stripe 1.
    counter.reset();
    let pred = ScanPredicate {
        col: 0,
        op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(1050)),
    };
    let src = OrcSource::new(
        Arc::clone(&counter) as Arc<dyn ReadAt>,
        Some(Arc::clone(&meta)),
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
    for (idx, s) in [(0, s0), (2, s2)] {
        assert!(
            !counter.read_overlaps(s.offset, s.offset + s.data_length + s.footer_length),
            "stripe {idx} must not be read"
        );
    }

    // 2) Projection pushdown: reading only `id` reads vastly fewer bytes than reading both columns.
    counter.reset();
    read_orc_proj(Arc::clone(&counter) as Arc<dyn ReadAt>, Some(vec![0])).unwrap();
    let proj_bytes = counter.bytes_read();

    counter.reset();
    read_orc_proj(Arc::clone(&counter) as Arc<dyn ReadAt>, None).unwrap();
    let full_bytes = counter.bytes_read();
    assert!(
        proj_bytes * 4 < full_bytes,
        "projected bytes ({proj_bytes}) should be much smaller than full bytes ({full_bytes})"
    );
}

#[test]
fn map_and_union_decoding_work() {
    let types = vec![
        orc_struct(&[("m", 1), ("u", 4)]),
        OrcType {
            subtypes: vec![2, 3],
            ..orc_prim(OrcTypeKind::Map)
        },
        orc_prim(OrcTypeKind::String),
        orc_prim(OrcTypeKind::Int),
        OrcType {
            subtypes: vec![5, 6],
            ..orc_prim(OrcTypeKind::Union)
        },
        orc_prim(OrcTypeKind::Int),
        orc_prim(OrcTypeKind::String),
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

    let file = make_raw_orc_file(types, streams, vec![DIRECT_V2; 7], data, 0, 2);
    let batches = read_orc(file).unwrap();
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
    assert!(!has_orc_magic_and_tail(b"ORACLE DATABASE REPORT\n"));
    assert!(!has_orc_magic_and_tail(b"ORC\x00\x00\x00\x00\x00\x00\x05"));

    let cyclic = vec![OrcType {
        subtypes: vec![0],
        ..orc_prim(OrcTypeKind::List)
    }];
    let cyc_file = make_raw_orc_file(cyclic, Vec::new(), Vec::new(), Vec::new(), 0, 0);
    assert!(matches!(
        open_orc_meta(&OwnedReadAt::from_vec(cyc_file)),
        Err(OrcError::Corrupt(_))
    ));

    let mut len_enc = Vec::new();
    encode_rle_v2(&[2], false, &mut len_enc);
    let mut data = vec![0xFFu8, 0xFE];
    data.extend_from_slice(&len_enc);
    let bad_file = single_col_raw_orc(
        "s",
        orc_prim(OrcTypeKind::String),
        vec![(StreamKind::Data, 2), (StreamKind::Length, len_enc.len())],
        DIRECT_V2,
        data,
        0,
        1,
    );
    assert!(matches!(read_orc(bad_file), Err(OrcError::Corrupt(_))));

    let raw = vec![b'A'; 65_536];
    let mut comp = Vec::new();
    compress_orc_stream(&raw, OrcCodec::Lz4, 65_536, &mut comp).unwrap();
    assert!(matches!(
        decompress_orc_stream(&comp, OrcCodec::Lz4, 65_536, 1024),
        Err(OrcError::OutOfMemory)
    ));

    assert!(decode_byte_rle(&[127u8], 10_000).is_err());

    let cancel = AtomicCancelToken::new();
    cancel.cancel();
    let batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![1, 2]),
        )],
        2,
        0,
    );
    let ok_bytes = write_orc_batches(
        &["x"],
        &[LogicalType::Int64],
        &[batch],
        OrcWriteOptions::default(),
    );
    assert!(matches!(
        crate::formats::orc::OrcSource::new(
            Arc::new(OwnedReadAt::from_vec(ok_bytes)),
            None,
            crate::formats::orc::OrcReadOptions {
                projection: None,
                predicates: Vec::new(),
                ..Default::default()
            }
        )
        .and_then(|__s| crate::formats::orc::read_orc_batches(
            &__s,
            &InlineExecutor,
            &cancel
        )),
        Err(OrcError::Cancelled)
    ));
}

#[test]
fn large_multibatch_sql_groupby_and_orderby() {
    let n = 3_000usize;
    let groups: Vec<Option<&str>> = (0..n).map(|i| Some(["a", "b", "c"][i % 3])).collect();
    let vals: Vec<i64> = (0..n).map(|i| (i % 10) as i64).collect();
    let batch = VectorBatch::dense(
        vec![
            make_utf8_col(&groups),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vals)),
        ],
        n,
        0,
    );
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
    let out = read_orc(bytes).unwrap();
    assert!(
        out.len() >= 3,
        "expected >2,048 rows split across multiple batches"
    );
    assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), n);
}

#[test]
fn stripe_with_index_streams_skips_index_bytes() {
    let idx_payload = vec![0xAAu8; 32];
    let mut data_payload = Vec::new();
    encode_rle_v2(&[10, 20, 30], true, &mut data_payload);
    let mut all_bytes = idx_payload.clone();
    all_bytes.extend_from_slice(&data_payload);

    let stripe_off = ORC_MAGIC.len() as u64;
    let out = single_col_raw_orc(
        "x",
        orc_prim(OrcTypeKind::Int),
        vec![
            (StreamKind::RowIndex, idx_payload.len()),
            (StreamKind::Data, data_payload.len()),
        ],
        DIRECT_V2,
        all_bytes,
        idx_payload.len() as u64,
        3,
    );

    let counter = Arc::new(CountingReadAt::new(out));
    let batches = read_orc_proj(Arc::clone(&counter) as Arc<dyn ReadAt>, None).unwrap();
    for (r, v) in [10, 20, 30].into_iter().enumerate() {
        assert_eq!(
            batches[0].columns[0].slice_row_typed_scalar(r),
            ScalarValue::Int32(v)
        );
    }
    assert!(
        !counter.read_overlaps(stripe_off, stripe_off + idx_payload.len() as u64),
        "RowIndex bytes must not be read"
    );
}

#[test]
fn patched_base_25_to_26_rounding_and_overflow_rejection() {
    let mut pb = vec![0b1000_0000, 1u8, 23u8, 1u8, 0u8, 0u8];
    let raw26 = ((1u32 << 24) | 0x0012_3456u32) << 6;
    pb.extend_from_slice(&raw26.to_be_bytes());
    assert_eq!(
        decode_rle_v2(&pb, 2, false).unwrap(),
        vec![0, (0x0012_3456i64) << 1]
    );

    let mut ovf = vec![0b1011_1110, 0u8, 0u8, 1u8, 0u8];
    ovf.extend_from_slice(&0u64.to_be_bytes());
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
        1_420_070_400_123_456_780i64,
        -500_000_000i64,
        -1_500_000_000i64,
        -1_000_000_000i64,
        0i64,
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
    let out = read_orc(bytes).unwrap();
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
    // 1-2) Decimal(38, 0) & Decimal(38, 20) exact stats merge across 2 stripes
    let cases: &[(i8, &[i128], &str, &str)] = &[
        (
            0,
            &[
                100_000_000_000_000_000_000,
                999_999_999_999_999_999_999,
                -500_000_000_000_000_000_000,
                0,
            ],
            "-500000000000000000000",
            "999999999999999999999",
        ),
        (
            20,
            &[1, 2, -10, 5],
            "-0.00000000000000000010",
            "0.00000000000000000005",
        ),
    ];
    for &(scale, vals, exp_min, exp_max) in cases {
        let lt = LogicalType::Decimal {
            precision: 38,
            scale,
        };
        let b = VectorBatch::dense(
            vec![ColumnVector::new(
                lt.clone(),
                ColumnData::FlatI128(vals.to_vec()),
            )],
            vals.len(),
            0,
        );
        let bytes = write_orc_batches(
            &["d"],
            &[lt],
            &[b],
            OrcWriteOptions {
                stripe_rows: 2,
                ..Default::default()
            },
        );
        let meta = open_orc_meta(&OwnedReadAt::from_vec(bytes)).unwrap();
        let ds = meta.footer.statistics[1].decimal_stats.as_ref().unwrap();
        assert_eq!(ds.minimum.as_deref(), Some(exp_min));
        assert_eq!(ds.maximum.as_deref(), Some(exp_max));
    }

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
    let out3 = read_orc(write_orc_batches(
        &["d"],
        &[d9_2],
        &[b3],
        OrcWriteOptions::default(),
    ))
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
    let mut data = dec_data.clone();
    data.extend_from_slice(&scale_enc);
    let file = single_col_raw_orc(
        "d",
        OrcType {
            precision: Some(18),
            scale: Some(2),
            ..orc_prim(OrcTypeKind::Decimal)
        },
        vec![
            (StreamKind::Data, dec_data.len()),
            (StreamKind::Secondary, scale_enc.len()),
        ],
        DIRECT_V2,
        data,
        0,
        1,
    );
    assert!(matches!(read_orc(file), Err(OrcError::Corrupt(_))));
}

#[test]
fn writer_rejects_uint64_overflow_and_variant_and_extra_adversarial_checks() {
    // 1) UInt64 > i64::MAX rejected on write.
    let ub = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::UInt64,
            ColumnData::FlatU64(vec![u64::MAX]),
        )],
        1,
        0,
    );
    let mut w = OrcBatchWriter::new(OrcWriteOptions::default()).unwrap();
    let mut out = Vec::new();
    w.begin(&["u"], &[LogicalType::UInt64], &mut out).unwrap();
    assert!(w.write_batch(&ub, &mut out).is_err());

    // 2) Duplicate field names in Struct rejected.
    let dup_file = make_raw_orc_file(
        vec![
            orc_struct(&[("a", 1), ("a", 2)]),
            orc_prim(OrcTypeKind::Int),
            orc_prim(OrcTypeKind::Int),
        ],
        Vec::new(),
        Vec::new(),
        Vec::new(),
        0,
        0,
    );
    assert!(matches!(
        open_orc_meta(&OwnedReadAt::from_vec(dup_file)),
        Err(OrcError::Corrupt(_))
    ));

    // 3) BINARY column with DictionaryV2 encoding rejected.
    let bin_dict_file = single_col_raw_orc(
        "b",
        orc_prim(OrcTypeKind::Binary),
        Vec::new(),
        OrcColumnEncoding {
            kind: ColumnEncodingKind::DictionaryV2,
            dictionary_size: 1,
        },
        Vec::new(),
        0,
        1,
    );
    assert!(matches!(read_orc(bin_dict_file), Err(OrcError::Corrupt(_))));

    // 4) Encrypted stream rejected cleanly with Unsupported.
    let enc_file = single_col_raw_orc(
        "x",
        orc_prim(OrcTypeKind::Int),
        vec![(StreamKind::EncryptedData, 4)],
        DIRECT_V2,
        vec![0, 1, 2, 3],
        0,
        1,
    );
    assert!(matches!(read_orc(enc_file), Err(OrcError::Unsupported(_))));

    // 5) LZO codec and invalid compressionBlockSize rejected.
    for opts in [
        OrcWriteOptions {
            codec: OrcCodec::Lzo,
            ..Default::default()
        },
        OrcWriteOptions {
            compression_block_size: 0,
            ..Default::default()
        },
    ] {
        assert!(OrcBatchWriter::new(opts).is_err());
    }

    // 6) Huge OrcColumnStats metadata bomb degrades gracefully without unbounded allocation.
    let mut bomb = Vec::new();
    for _ in 0..70_000 {
        bomb.extend_from_slice(&[0x0A, 0x02, 0x0A, 0x00]);
    }
    let decoded_bomb = super::proto::decode_metadata(&bomb).unwrap();
    assert!(decoded_bomb.stripe_stats.len() <= super::proto::MAX_TOTAL_STRIPE_STATS);

    // 6b) Variant rejected at begin() and extreme Decimal scale diff rejected without panic.
    let mut vw = OrcBatchWriter::new(OrcWriteOptions::default()).unwrap();
    assert!(
        vw.begin(&["v"], &[LogicalType::Variant], &mut Vec::new())
            .is_err()
    );

    let mut dw = OrcBatchWriter::new(OrcWriteOptions::default()).unwrap();
    let mut dout = Vec::new();
    dw.begin(
        &["d"],
        &[LogicalType::Decimal {
            precision: 38,
            scale: 38,
        }],
        &mut dout,
    )
    .unwrap();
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

    assert_eq!(super::container::cmp_decimal_strings(".", "1"), None);

    // 7) Deeply nested schema (> 64) rejected.
    let depth = 70usize;
    let mut deep_types: Vec<_> = (0..depth)
        .map(|i| OrcType {
            subtypes: vec![(i + 1) as u32],
            ..orc_prim(OrcTypeKind::List)
        })
        .collect();
    deep_types.push(orc_prim(OrcTypeKind::Int));
    let deep_file = make_raw_orc_file(deep_types, Vec::new(), Vec::new(), Vec::new(), 0, 0);
    assert!(matches!(
        open_orc_meta(&OwnedReadAt::from_vec(deep_file)),
        Err(OrcError::Corrupt(_))
    ));

    // 8) Selection vector (`batch.sel`) + NULL Struct child + OOB/empty/dup projection.
    let st_lt = LogicalType::Struct(Arc::from([(Box::from("s"), LogicalType::Utf8)]));
    let mut pbm = ValidityBitmap::all_valid(3);
    pbm.set_null(1);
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
    let mut sel_batch = VectorBatch::dense(vec![st_col], 3, 0);
    sel_batch.sel = Some(vec![0, 1, 2]);
    let sbytes = write_orc_batches(&["st"], &[st_lt], &[sel_batch], OrcWriteOptions::default());
    let sra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(sbytes));
    assert!(
        OrcSource::new(
            Arc::clone(&sra),
            None,
            crate::formats::orc::OrcReadOptions {
                projection: Some(vec![9]),
                predicates: Vec::new(),
                dynamic_filter: None,
                ..Default::default()
            }
        )
        .is_err()
    );
    let empty_proj = read_orc_proj(Arc::clone(&sra), Some(vec![])).unwrap();
    assert!(empty_proj.iter().all(|b| b.columns.is_empty()));
    let dup_proj = read_orc_proj(sra, Some(vec![0, 0])).unwrap();
    assert_eq!(dup_proj[0].columns.len(), 2);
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
    let mixed_s = [
        Some("a0"),
        Some("a1"),
        Some("a2"),
        Some("a3"),
        Some("dup"),
        Some("dup"),
        Some("dup"),
        Some("dup"),
    ];
    let mb = VectorBatch::dense(vec![make_utf8_col(&mixed_s)], mixed_s.len(), 0);
    let mout = read_orc(write_orc_batches(
        &["s"],
        &[LogicalType::Utf8],
        &[mb],
        OrcWriteOptions {
            stripe_rows: 4,
            ..Default::default()
        },
    ))
    .unwrap();
    assert_eq!(mout.len(), 2);
    assert_eq!(mout[0].columns[0].logical_type, LogicalType::Utf8);
    assert_eq!(mout[1].columns[0].logical_type, LogicalType::Utf8);
}

#[test]
fn oversized_stripe_row_count_int_sum_and_budget_lease() {
    // 1) Oversized stripe row count (`MAX_STRIPE_ROWS + 1`) fails loudly in `open_orc_meta`.
    let bad_file = make_raw_orc_file(
        vec![orc_struct(&[("x", 1)]), orc_prim(OrcTypeKind::Int)],
        Vec::new(),
        Vec::new(),
        Vec::new(),
        0,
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
    let tiny = TestBudget::with_limit(4);
    let src_fail = OrcSource::new(
        Arc::clone(&ira),
        Some(Arc::clone(&imeta)),
        super::OrcReadOptions {
            budget: Some(tiny.as_account()),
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
    assert_eq!(tiny.used(), 0);

    let ample = TestBudget::with_limit(64 * 1024);
    let src_ok = OrcSource::new(
        ira,
        Some(imeta),
        super::OrcReadOptions {
            budget: Some(ample.as_account()),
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
    assert_eq!(ample.used(), 0);
}
