//! Comprehensive pure-Rust round-trip tests for nested Parquet (`Struct`, `List`, `Map`),
//! `DataPageV2`, `DELTA_BINARY_PACKED`, `BYTE_STREAM_SPLIT`, and pure-Rust Zstd compression.

use alloc::boxed::Box;
use alloc::format;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::{InlineExecutor, IoError, NeverCancel, OwnedReadAt, ReadAt};
use crate::model::columnar::{
    BufferBacking, BufferBackingList, CmpOp, ColumnData, ColumnVector, LogicalType, PredicateOp,
    ScalarValue, ScanPredicate, StringView, TimeUnit, ValidityBitmap, VectorBatch,
};
use crate::model::write::{FormatBatchWriter, WriteError};

use super::thrift::{CompactReader, Encoding, PageType, ParquetLogicalType, RepetitionType};
use super::{
    CompressionCodec, ParquetBatchWriter, ParquetSource, ParquetWriteOptions, read_parquet_batches,
};

/// Non-slice `ReadAt` wrapper to exercise coalesced byte-range fetching on nested columns.
struct NonSliceReadAt(Vec<u8>);

impl ReadAt for NonSliceReadAt {
    fn len(&self) -> u64 {
        self.0.len() as u64
    }
    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
        let end = start.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
        let src = self.0.get(start..end).ok_or(IoError::UnexpectedEof)?;
        buf.copy_from_slice(src);
        Ok(())
    }
}

fn make_utf8_col(vals: &[Option<&str>]) -> ColumnVector<'static> {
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
    let mut col = ColumnVector::new(LogicalType::Utf8, ColumnData::StringView { views, buffers });
    if has_null {
        col.set_arrow_validity(Some(bm));
    }
    col
}

fn make_i64_col(vals: &[Option<i64>]) -> ColumnVector<'static> {
    let mut data = Vec::with_capacity(vals.len());
    let mut bm = ValidityBitmap::all_valid(vals.len());
    let mut has_null = false;
    for (i, opt) in vals.iter().enumerate() {
        match opt {
            Some(v) => data.push(*v),
            None => {
                data.push(0);
                bm.set_null(i);
                has_null = true;
            }
        }
    }
    let mut col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(data));
    if has_null {
        col.set_arrow_validity(Some(bm));
    }
    col
}

fn make_i32_col(vals: &[Option<i32>]) -> ColumnVector<'static> {
    let mut data = Vec::with_capacity(vals.len());
    let mut bm = ValidityBitmap::all_valid(vals.len());
    let mut has_null = false;
    for (i, opt) in vals.iter().enumerate() {
        match opt {
            Some(v) => data.push(*v),
            None => {
                data.push(0);
                bm.set_null(i);
                has_null = true;
            }
        }
    }
    let mut col = ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(data));
    if has_null {
        col.set_arrow_validity(Some(bm));
    }
    col
}

fn make_f64_col(vals: &[Option<f64>]) -> ColumnVector<'static> {
    let mut data = Vec::with_capacity(vals.len());
    let mut bm = ValidityBitmap::all_valid(vals.len());
    let mut has_null = false;
    for (i, opt) in vals.iter().enumerate() {
        match opt {
            Some(v) => data.push(*v),
            None => {
                data.push(0.0);
                bm.set_null(i);
                has_null = true;
            }
        }
    }
    let mut col = ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(data));
    if has_null {
        col.set_arrow_validity(Some(bm));
    }
    col
}

fn make_bool_col(vals: &[Option<bool>]) -> ColumnVector<'static> {
    let mut data = Vec::with_capacity(vals.len());
    let mut bm = ValidityBitmap::all_valid(vals.len());
    let mut has_null = false;
    for (i, opt) in vals.iter().enumerate() {
        match opt {
            Some(v) => data.push(u8::from(*v)),
            None => {
                data.push(0);
                bm.set_null(i);
                has_null = true;
            }
        }
    }
    let mut col = ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(data));
    if has_null {
        col.set_arrow_validity(Some(bm));
    }
    col
}

fn make_struct_col(
    fields: Vec<(&str, ColumnVector<'static>)>,
    null_rows: &[usize],
) -> ColumnVector<'static> {
    let len = fields[0].1.len();
    let lt_fields: Arc<[(Box<str>, LogicalType)]> = fields
        .iter()
        .map(|(n, c)| (Box::from(*n), c.logical_type.clone()))
        .collect();
    let data_fields: Vec<(Box<str>, ColumnVector<'static>)> =
        fields.into_iter().map(|(n, c)| (Box::from(n), c)).collect();
    let mut col = ColumnVector::new(
        LogicalType::Struct(lt_fields),
        ColumnData::Struct {
            fields: data_fields,
            len,
        },
    );
    if !null_rows.is_empty() {
        let mut bm = ValidityBitmap::all_valid(len);
        for &r in null_rows {
            bm.set_null(r);
        }
        col.set_arrow_validity(Some(bm));
    }
    col
}

fn make_list_col(
    offsets: Vec<u32>,
    values: ColumnVector<'static>,
    null_rows: &[usize],
) -> ColumnVector<'static> {
    let len = offsets.len() - 1;
    let lt = LogicalType::List(Box::new(values.logical_type.clone()));
    let mut col = ColumnVector::new(
        lt,
        ColumnData::List {
            offsets,
            values: Box::new(values),
        },
    );
    if !null_rows.is_empty() {
        let mut bm = ValidityBitmap::all_valid(len);
        for &r in null_rows {
            bm.set_null(r);
        }
        col.set_arrow_validity(Some(bm));
    }
    col
}

fn write_batches(
    names: &[&str],
    batches: &[VectorBatch<'static>],
    opts: ParquetWriteOptions,
) -> Vec<u8> {
    let schema: Vec<LogicalType> = batches[0]
        .columns
        .iter()
        .map(|c| c.logical_type.clone())
        .collect();
    let mut out = Vec::new();
    let mut w = ParquetBatchWriter::with_options(opts).unwrap();
    w.begin(names, &schema, &mut out).unwrap();
    for b in batches {
        w.write_batch(b, &mut out).unwrap();
    }
    w.finish(&mut out).unwrap();
    out
}

fn read_all_rows(bytes: Vec<u8>, non_slice: bool) -> (Vec<LogicalType>, Vec<Vec<ScalarValue>>) {
    let reader: Arc<dyn ReadAt> = if non_slice {
        Arc::new(NonSliceReadAt(bytes))
    } else {
        Arc::new(OwnedReadAt::from_vec(bytes))
    };
    let src = ParquetSource::new(Arc::clone(&reader), None, Vec::new(), None).unwrap();
    let schema = src.logical_schema();
    let batches =
        read_parquet_batches(reader, None, Vec::new(), &InlineExecutor, &NeverCancel).unwrap();
    let mut rows = Vec::new();
    for b in &batches {
        for r in 0..b.len() {
            rows.push(
                b.columns
                    .iter()
                    .map(|c| c.slice_row_typed_scalar(r))
                    .collect(),
            );
        }
    }
    (schema, rows)
}

fn batch_to_rows(batches: &[VectorBatch<'static>]) -> Vec<Vec<ScalarValue>> {
    let mut rows = Vec::new();
    for b in batches {
        for r in 0..b.len() {
            rows.push(
                b.columns
                    .iter()
                    .map(|c| c.slice_row_typed_scalar(r))
                    .collect(),
            );
        }
    }
    rows
}

#[test]
fn roundtrip_nested_structs_nullable_and_struct_in_struct() {
    // 5 rows:
    // 0: { id: 1, inner: { x: 10, label: "short" } }
    // 1: { id: 2, inner: { x: null, label: "a_long_utf8_string_🚀_over_12b" } }
    // 2: { id: null, inner: null }
    // 3: null (entire outer struct is null)
    // 4: { id: 5, inner: { x: -42, label: null } }
    let inner = make_struct_col(
        vec![
            ("x", make_i32_col(&[Some(10), None, None, None, Some(-42)])),
            (
                "label",
                make_utf8_col(&[
                    Some("short"),
                    Some("a_long_utf8_string_🚀_over_12b"),
                    None,
                    None,
                    None,
                ]),
            ),
        ],
        &[2, 3],
    );
    let outer = make_struct_col(
        vec![
            ("id", make_i64_col(&[Some(1), Some(2), None, None, Some(5)])),
            ("inner", inner),
        ],
        &[3],
    );
    let batch = VectorBatch::dense(vec![outer], 5, 0);
    let expected = batch_to_rows(core::slice::from_ref(&batch));

    for (v2, dict, non_slice) in [
        (false, false, false),
        (false, true, true),
        (true, false, false),
        (true, true, true),
    ] {
        let bytes = write_batches(
            &["rec"],
            core::slice::from_ref(&batch),
            ParquetWriteOptions {
                data_page_v2: v2,
                dictionary_encoding: dict,
                page_rows: 2,
                row_group_rows: 3,
                ..ParquetWriteOptions::default()
            },
        );
        let (schema, got) = read_all_rows(bytes, non_slice);
        assert_eq!(schema, vec![batch.columns[0].logical_type.clone()]);
        assert_eq!(got, expected, "v2={v2} dict={dict} non_slice={non_slice}");
    }
}

#[test]
fn roundtrip_lists_primitives_strings_structs_and_list_of_list() {
    // 5 rows covering null list, empty list, null elements, nested structs, nested lists.
    // col 0: List<Int64>:
    //   r0: [10, null, 30]
    //   r1: []
    //   r2: null
    //   r3: [null]
    //   r4: [100, 200]
    let list_i64 = make_list_col(
        vec![0, 3, 3, 3, 4, 6],
        make_i64_col(&[Some(10), None, Some(30), None, Some(100), Some(200)]),
        &[2],
    );

    // col 1: List<Utf8>:
    //   r0: ["", "café_🚀_long_payload_12345"]
    //   r1: null
    //   r2: []
    //   r3: [null, "ok"]
    //   r4: ["hi"]
    let list_str = make_list_col(
        vec![0, 2, 2, 2, 4, 5],
        make_utf8_col(&[
            Some(""),
            Some("café_🚀_long_payload_12345"),
            None,
            Some("ok"),
            Some("hi"),
        ]),
        &[1],
    );

    // col 2: List<Struct { k: Int64, active: Bool }>:
    //   r0: [{k: 1, active: true}, null, {k: null, active: false}]
    //   r1: []
    //   r2: null
    //   r3: [{k: 9, active: null}]
    //   r4: [null]
    let elem_struct = make_struct_col(
        vec![
            ("k", make_i64_col(&[Some(1), None, None, Some(9), None])),
            (
                "active",
                make_bool_col(&[Some(true), None, Some(false), None, None]),
            ),
        ],
        &[1, 4],
    );
    let list_struct = make_list_col(vec![0, 3, 3, 3, 4, 5], elem_struct, &[2]);

    // col 3: List<List<Int64>>:
    //   r0: [[1, 2], [], null, [null, 3]]
    //   r1: []
    //   r2: null
    //   r3: [[]]
    //   r4: [[null], [42]]
    let inner_list = make_list_col(
        vec![0, 2, 2, 2, 4, 4, 5, 6],
        make_i64_col(&[Some(1), Some(2), None, Some(3), None, Some(42)]),
        &[2],
    );
    let list_of_list = make_list_col(vec![0, 4, 4, 4, 5, 7], inner_list, &[2]);

    let batch = VectorBatch::dense(vec![list_i64, list_str, list_struct, list_of_list], 5, 0);
    let expected = batch_to_rows(core::slice::from_ref(&batch));

    for (codec, v2, dict) in [
        (CompressionCodec::Uncompressed, false, false),
        (CompressionCodec::Snappy, false, true),
        (CompressionCodec::Gzip, true, false),
        (CompressionCodec::Zstd, true, true),
    ] {
        let bytes = write_batches(
            &["li", "ls", "lst", "ll"],
            core::slice::from_ref(&batch),
            ParquetWriteOptions {
                compression: codec,
                data_page_v2: v2,
                dictionary_encoding: dict,
                page_rows: 2,
                row_group_rows: 3,
                ..ParquetWriteOptions::default()
            },
        );
        let (schema, got) = read_all_rows(bytes, v2);
        assert_eq!(
            schema,
            batch
                .columns
                .iter()
                .map(|c| c.logical_type.clone())
                .collect::<Vec<_>>()
        );
        assert_eq!(got, expected, "codec={codec:?} v2={v2} dict={dict}");
    }
}

#[test]
fn roundtrip_maps_primitive_and_nested_list_values() {
    // col 0: Map<Utf8, Int64>:
    //   r0: {"a": 1, "b": null}
    //   r1: {}
    //   r2: null
    //   r3: {"long_map_key_exceeding_12b": -99}
    let mp1_entries = make_struct_col(
        vec![
            (
                "key",
                make_utf8_col(&[Some("a"), Some("b"), Some("long_map_key_exceeding_12b")]),
            ),
            ("value", make_i64_col(&[Some(1), None, Some(-99)])),
        ],
        &[],
    );
    let mp1 = make_list_col(vec![0, 2, 2, 2, 3], mp1_entries, &[2]);

    // col 1: Map<Utf8, List<Int64>>:
    //   r0: {"x": [1, null, 2], "y": [], "z": null}
    //   r1: null
    //   r2: {}
    //   r3: {"w": [42]}
    let mp2_val_list = make_list_col(
        vec![0, 3, 3, 3, 4],
        make_i64_col(&[Some(1), None, Some(2), Some(42)]),
        &[2],
    );
    let mp2_entries = make_struct_col(
        vec![
            (
                "key",
                make_utf8_col(&[Some("x"), Some("y"), Some("z"), Some("w")]),
            ),
            ("value", mp2_val_list),
        ],
        &[],
    );
    let mp2 = make_list_col(vec![0, 3, 3, 3, 4], mp2_entries, &[1]);

    let batch = VectorBatch::dense(vec![mp1, mp2], 4, 0);
    let expected = batch_to_rows(core::slice::from_ref(&batch));

    for v2 in [false, true] {
        let bytes = write_batches(
            &["m_i64", "m_list"],
            core::slice::from_ref(&batch),
            ParquetWriteOptions {
                map_columns: vec![0, 1],
                data_page_v2: v2,
                page_rows: 2,
                row_group_rows: 2,
                ..ParquetWriteOptions::default()
            },
        );
        // Verify footer Thrift metadata emits Parquet MAP with REQUIRED key.
        let flen = u32::from_le_bytes(bytes[bytes.len() - 8..bytes.len() - 4].try_into().unwrap())
            as usize;
        let fm = CompactReader::new(&bytes[bytes.len() - 8 - flen..bytes.len() - 8])
            .read_file_metadata()
            .unwrap();
        let map_elems: Vec<_> = fm
            .schema
            .iter()
            .filter(|e| e.logical_type == Some(ParquetLogicalType::Map))
            .collect();
        assert_eq!(map_elems.len(), 2);
        let key_elems: Vec<_> = fm.schema.iter().filter(|e| e.name == "key").collect();
        assert_eq!(key_elems.len(), 2);
        assert!(
            key_elems
                .iter()
                .all(|e| e.repetition_type == Some(RepetitionType::Required))
        );

        let (_, got) = read_all_rows(bytes, v2);
        assert_eq!(got, expected, "v2={v2}");
    }

    // Null MAP key must be cleanly rejected on write.
    let bad_entries = make_struct_col(
        vec![
            ("key", make_utf8_col(&[None])),
            ("value", make_i64_col(&[Some(1)])),
        ],
        &[],
    );
    let bad_map = make_list_col(vec![0, 1], bad_entries, &[]);
    let bad_batch = VectorBatch::dense(vec![bad_map], 1, 0);
    let mut out = Vec::new();
    let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions {
        map_columns: vec![0],
        ..ParquetWriteOptions::default()
    })
    .unwrap();
    w.begin(
        &["m"],
        &[bad_batch.columns[0].logical_type.clone()],
        &mut out,
    )
    .unwrap();
    assert!(matches!(
        w.write_batch(&bad_batch, &mut out),
        Err(WriteError::UnsupportedValue(_))
    ));
}

#[test]
fn mixed_flat_and_nested_multibatch_projection_predicates_and_parallel_chunks() {
    let build_batch = |base: i64, n: usize| -> VectorBatch<'static> {
        let ids: Vec<Option<i64>> = (0..n).map(|i| Some(base + i as i64)).collect();
        let mut list_offs = vec![0u32];
        let mut list_elems = Vec::new();
        let mut null_lists = Vec::new();
        let mut st_a = Vec::new();
        let mut st_b_owned = Vec::new();
        let mut null_structs = Vec::new();
        for i in 0..n {
            let v = base + i as i64;
            if v % 7 == 0 {
                null_lists.push(i);
            } else if v % 5 != 0 {
                list_elems.push(Some(v * 10));
                if v % 2 == 0 {
                    list_elems.push(None);
                }
                list_elems.push(Some(v * 10 + 1));
            }
            list_offs.push(list_elems.len() as u32);
            if v % 6 == 0 {
                null_structs.push(i);
                st_a.push(None);
                st_b_owned.push(None);
            } else {
                st_a.push(Some(v as i32));
                st_b_owned.push(Some(format!("payload_item_{v:04}")));
            }
        }
        let st_b_refs: Vec<Option<&str>> = st_b_owned.iter().map(|o| o.as_deref()).collect();
        let col_id = make_i64_col(&ids);
        let col_st = make_struct_col(
            vec![("a", make_i32_col(&st_a)), ("b", make_utf8_col(&st_b_refs))],
            &null_structs,
        );
        let col_lst = make_list_col(list_offs, make_i64_col(&list_elems), &null_lists);
        VectorBatch::dense(vec![col_id, col_st, col_lst], n, 0)
    };

    let b0 = build_batch(0, 35);
    let b1 = build_batch(35, 40);
    let b2 = build_batch(75, 25);
    let expected = batch_to_rows(&[b0.clone(), b1.clone(), b2.clone()]);

    // Exercise parallel `new_chunk_builder` + `commit_chunk` alongside `write_batch`.
    let schema: Vec<LogicalType> = b0.columns.iter().map(|c| c.logical_type.clone()).collect();
    let mut out = Vec::new();
    let mut writer = ParquetBatchWriter::with_options(ParquetWriteOptions {
        row_group_rows: 20,
        page_rows: 9,
        compression: CompressionCodec::Snappy,
        ..ParquetWriteOptions::default()
    })
    .unwrap();
    writer
        .begin(&["id", "meta", "nums"], &schema, &mut out)
        .unwrap();
    let mut cb = writer.new_chunk_builder().expect("nested chunk builder");
    let mut chunks0 = Vec::new();
    cb.push_batch(&b0, &mut chunks0).unwrap();
    if let Some(last) = cb.finish_chunk().unwrap() {
        chunks0.push(last);
    }
    for ch in chunks0 {
        writer.commit_chunk(ch, &mut out).unwrap();
    }
    writer.write_batch(&b1, &mut out).unwrap();
    writer.write_batch(&b2, &mut out).unwrap();
    writer.finish(&mut out).unwrap();

    // 1. Full read.
    let (_, got) = read_all_rows(out.clone(), true);
    assert_eq!(got, expected);

    // 2. Reordered mixed projection `[2, 0]` (nums, id) with predicate on projected col 1 (`id >= 80`).
    let reader: Arc<dyn ReadAt> = Arc::new(NonSliceReadAt(out.clone()));
    let preds = vec![ScanPredicate {
        col: 1,
        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(80)),
    }];
    let filtered = read_parquet_batches(
        Arc::clone(&reader),
        Some(&[2, 0]),
        preds,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let filtered_rows = batch_to_rows(&filtered);
    let expected_filtered: Vec<Vec<ScalarValue>> = expected
        .iter()
        .skip(80)
        .map(|r| vec![r[2].clone(), r[0].clone()])
        .collect();
    assert_eq!(filtered_rows, expected_filtered);

    // 3. Flat-only projection `[0]` from a nested file takes the flat fast path cleanly.
    let flat_only = read_parquet_batches(
        reader,
        Some(&[0]),
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(flat_only.iter().map(|b| b.len()).sum::<usize>(), 100);
}

#[test]
fn delta_binary_packed_byte_stream_split_and_data_page_v2_roundtrips() {
    let n = 300usize;
    let i32_vals: Vec<Option<i32>> = (0..n)
        .map(|i| {
            if i % 11 == 0 {
                None
            } else if i == 1 {
                Some(i32::MIN)
            } else if i == 2 {
                Some(i32::MAX)
            } else {
                Some(10_000 + (i as i32) * 7)
            }
        })
        .collect();
    let i64_vals: Vec<Option<i64>> = (0..n)
        .map(|i| {
            if i % 13 == 0 {
                None
            } else if i == 3 {
                Some(i64::MIN)
            } else if i == 4 {
                Some(i64::MAX)
            } else {
                Some(1_000_000_000 + (i as i64) * 13)
            }
        })
        .collect();
    let f32_vals: Vec<Option<f64>> = (0..n)
        .map(|i| {
            if i % 9 == 0 {
                None
            } else {
                Some(f64::from(((i as f32) - 100.0) * 0.25))
            }
        })
        .collect();
    let f64_vals: Vec<Option<f64>> = (0..n)
        .map(|i| {
            if i % 7 == 0 {
                None
            } else {
                Some((i as f64) * 0.125 - 20.5)
            }
        })
        .collect();
    let mut ts_data = Vec::with_capacity(n);
    for i in 0..n {
        ts_data.push(1_700_000_000_000_000i64 + (i as i64) * 1_000);
    }
    let ts_col = ColumnVector::new(
        LogicalType::Timestamp64 {
            unit: TimeUnit::Microsecond,
            tz_id: 1,
        },
        ColumnData::FlatI64(ts_data),
    );
    let batch = VectorBatch::dense(
        vec![
            make_i32_col(&i32_vals),
            make_i64_col(&i64_vals),
            make_f64_col(&f32_vals),
            make_f64_col(&f64_vals),
            ts_col,
        ],
        n,
        0,
    );
    let expected = batch_to_rows(core::slice::from_ref(&batch));

    for (v2, codec) in [
        (false, CompressionCodec::Uncompressed),
        (false, CompressionCodec::Snappy),
        (true, CompressionCodec::Uncompressed),
        (true, CompressionCodec::Snappy),
        (true, CompressionCodec::Zstd),
    ] {
        let bytes = write_batches(
            &["c_i32", "c_i64", "c_f32", "c_f64", "c_ts"],
            core::slice::from_ref(&batch),
            ParquetWriteOptions {
                compression: codec,
                data_page_v2: v2,
                delta_binary_packed: true,
                byte_stream_split: true,
                float32_columns: vec![2],
                page_rows: 100,
                row_group_rows: 180,
                ..ParquetWriteOptions::default()
            },
        );
        // Inspect the first data page of each column to verify actual emitted encoding & page type.
        let flen = u32::from_le_bytes(bytes[bytes.len() - 8..bytes.len() - 4].try_into().unwrap())
            as usize;
        let fm = CompactReader::new(&bytes[bytes.len() - 8 - flen..bytes.len() - 8])
            .read_file_metadata()
            .unwrap();
        let expected_encs = [
            Encoding::DeltaBinaryPacked,
            Encoding::DeltaBinaryPacked,
            Encoding::ByteStreamSplit,
            Encoding::ByteStreamSplit,
            Encoding::DeltaBinaryPacked,
        ];
        for (ci, &want_enc) in expected_encs.iter().enumerate() {
            let off = fm.row_groups[0].columns[ci]
                .meta_data
                .as_ref()
                .unwrap()
                .data_page_offset as usize;
            let hdr = CompactReader::new(&bytes[off..])
                .read_page_header()
                .unwrap();
            if v2 {
                assert_eq!(hdr.page_type, PageType::DataPageV2);
                assert_eq!(hdr.data_page_header_v2.unwrap().encoding, want_enc);
            } else {
                assert_eq!(hdr.page_type, PageType::DataPage);
                assert_eq!(hdr.data_page_header.unwrap().encoding, want_enc);
            }
        }

        let (_, got) = read_all_rows(bytes, false);
        assert_eq!(got, expected, "v2={v2} codec={codec:?}");
    }
}

#[test]
fn pure_rust_zstd_compresses_and_roundtrips() {
    let mut comp = Vec::new();
    let mut dec = Vec::new();

    // 1. Empty payload.
    super::write::compress_zstd_pure_rust_for_test(&[], &mut comp);
    crate::io::compress::decompress_zstd(&comp, 0, &mut dec, 1024).unwrap();
    assert!(dec.is_empty());

    // 2. Highly compressible repetitive payload must shrink dramatically (not raw uncompressed!).
    let repetitive: Vec<u8> = b"stury_parquet_zstd_compressible_pattern_0123456789_"
        .iter()
        .copied()
        .cycle()
        .take(32_768)
        .collect();
    super::write::compress_zstd_pure_rust_for_test(&repetitive, &mut comp);
    assert!(
        comp.len() * 8 < repetitive.len(),
        "expected pure-Rust Zstd to compress 32 KiB repetitive data tightly, got {} bytes",
        comp.len()
    );
    crate::io::compress::decompress_zstd(&comp, repetitive.len(), &mut dec, 64 * 1024).unwrap();
    assert_eq!(dec, repetitive);

    // 3. Mixed small & pseudo-random payloads.
    let mut prng = 0x9E37_79B9_7F4A_7C15u64;
    let random: Vec<u8> = (0..4096)
        .map(|_| {
            prng ^= prng << 13;
            prng ^= prng >> 7;
            prng ^= prng << 17;
            prng as u8
        })
        .collect();
    for payload in [&b"a"[..], &b"hello world"[..], random.as_slice()] {
        super::write::compress_zstd_pure_rust_for_test(payload, &mut comp);
        crate::io::compress::decompress_zstd(&comp, payload.len(), &mut dec, 64 * 1024).unwrap();
        assert_eq!(dec.as_slice(), payload);
    }
}

#[test]
fn legacy_two_level_parquet_list_reads_correctly() {
    use super::thrift::PhysicalType;
    use crate::model::columnar::encoding::{encode_rle_hybrid, write_uleb128, write_zigzag_i64};

    // Hand-build a minimal valid 2-level Parquet LIST file:
    //   schema { optional group nums (LIST) { repeated int64 element; } }
    // Rows:
    //   r0: [10, 20]  -> (def=2, rep=0, 10), (def=2, rep=1, 20)
    //   r1: []        -> (def=1, rep=0)
    //   r2: null      -> (def=0, rep=0)
    //   r3: [30]      -> (def=2, rep=0, 30)
    let reps = [0u32, 1, 0, 0, 0];
    let defs = [2u32, 2, 1, 0, 2];
    let vals = [10i64, 20, 30];

    let mut page_body = Vec::new();
    let mut rep_rle = Vec::new();
    encode_rle_hybrid(&reps, 1, &mut rep_rle);
    page_body.extend_from_slice(&(rep_rle.len() as u32).to_le_bytes());
    page_body.extend_from_slice(&rep_rle);
    let mut def_rle = Vec::new();
    encode_rle_hybrid(&defs, 2, &mut def_rle);
    page_body.extend_from_slice(&(def_rle.len() as u32).to_le_bytes());
    page_body.extend_from_slice(&def_rle);
    for v in vals {
        page_body.extend_from_slice(&v.to_le_bytes());
    }

    let fhdr = |buf: &mut Vec<u8>, last: &mut i16, id: i16, ct: u8| {
        let d = id - *last;
        if (1..=15).contains(&d) {
            buf.push(((d as u8) << 4) | ct);
        } else {
            buf.push(ct);
            write_zigzag_i64(i64::from(id), buf);
        }
        *last = id;
    };

    let mut page = Vec::new();
    {
        let mut l = 0;
        fhdr(&mut page, &mut l, 1, 5);
        write_zigzag_i64(0, &mut page); // DATA_PAGE
        fhdr(&mut page, &mut l, 2, 5);
        write_zigzag_i64(page_body.len() as i64, &mut page);
        fhdr(&mut page, &mut l, 3, 5);
        write_zigzag_i64(page_body.len() as i64, &mut page);
        fhdr(&mut page, &mut l, 5, 12);
        {
            let mut dl = 0;
            fhdr(&mut page, &mut dl, 1, 5);
            write_zigzag_i64(defs.len() as i64, &mut page);
            fhdr(&mut page, &mut dl, 2, 5);
            write_zigzag_i64(0, &mut page); // PLAIN
            fhdr(&mut page, &mut dl, 3, 5);
            write_zigzag_i64(3, &mut page); // RLE
            fhdr(&mut page, &mut dl, 4, 5);
            write_zigzag_i64(3, &mut page); // RLE
            page.push(0);
        }
        page.push(0);
    }
    page.extend_from_slice(&page_body);

    let mut file = Vec::from(&b"PAR1"[..]);
    let data_off = file.len() as i64;
    file.extend_from_slice(&page);

    let mut footer = Vec::new();
    {
        let mut l = 0;
        fhdr(&mut footer, &mut l, 1, 5);
        write_zigzag_i64(1, &mut footer);
        fhdr(&mut footer, &mut l, 2, 9);
        footer.push((3u8 << 4) | 12);
        // 0: root
        {
            let mut sl = 0;
            fhdr(&mut footer, &mut sl, 4, 8);
            write_uleb128(6, &mut footer);
            footer.extend_from_slice(b"schema");
            fhdr(&mut footer, &mut sl, 5, 5);
            write_zigzag_i64(1, &mut footer);
            footer.push(0);
        }
        // 1: optional group nums (LIST)
        {
            let mut sl = 0;
            fhdr(&mut footer, &mut sl, 3, 5);
            write_zigzag_i64(RepetitionType::Optional as i64, &mut footer);
            fhdr(&mut footer, &mut sl, 4, 8);
            write_uleb128(4, &mut footer);
            footer.extend_from_slice(b"nums");
            fhdr(&mut footer, &mut sl, 5, 5);
            write_zigzag_i64(1, &mut footer);
            fhdr(&mut footer, &mut sl, 6, 5);
            write_zigzag_i64(3, &mut footer); // ConvertedType::LIST
            footer.push(0);
        }
        // 2: repeated int64 element (2-level leaf directly under LIST)
        {
            let mut sl = 0;
            fhdr(&mut footer, &mut sl, 1, 5);
            write_zigzag_i64(PhysicalType::Int64 as i64, &mut footer);
            fhdr(&mut footer, &mut sl, 3, 5);
            write_zigzag_i64(RepetitionType::Repeated as i64, &mut footer);
            fhdr(&mut footer, &mut sl, 4, 8);
            write_uleb128(7, &mut footer);
            footer.extend_from_slice(b"element");
            footer.push(0);
        }
        fhdr(&mut footer, &mut l, 3, 6);
        write_zigzag_i64(4, &mut footer); // num_rows = 4
        fhdr(&mut footer, &mut l, 4, 9);
        footer.push((1u8 << 4) | 12);
        {
            let mut rl = 0;
            fhdr(&mut footer, &mut rl, 1, 9);
            footer.push((1u8 << 4) | 12);
            {
                let mut cl = 0;
                fhdr(&mut footer, &mut cl, 2, 6);
                write_zigzag_i64(data_off, &mut footer);
                fhdr(&mut footer, &mut cl, 3, 12);
                {
                    let mut ml = 0;
                    fhdr(&mut footer, &mut ml, 1, 5);
                    write_zigzag_i64(PhysicalType::Int64 as i64, &mut footer);
                    fhdr(&mut footer, &mut ml, 2, 9);
                    footer.push((1u8 << 4) | 5);
                    write_zigzag_i64(0, &mut footer);
                    fhdr(&mut footer, &mut ml, 3, 9);
                    footer.push((2u8 << 4) | 8);
                    write_uleb128(4, &mut footer);
                    footer.extend_from_slice(b"nums");
                    write_uleb128(7, &mut footer);
                    footer.extend_from_slice(b"element");
                    fhdr(&mut footer, &mut ml, 4, 5);
                    write_zigzag_i64(0, &mut footer);
                    fhdr(&mut footer, &mut ml, 5, 6);
                    write_zigzag_i64(defs.len() as i64, &mut footer);
                    fhdr(&mut footer, &mut ml, 6, 6);
                    write_zigzag_i64(page.len() as i64, &mut footer);
                    fhdr(&mut footer, &mut ml, 7, 6);
                    write_zigzag_i64(page.len() as i64, &mut footer);
                    fhdr(&mut footer, &mut ml, 9, 6);
                    write_zigzag_i64(data_off, &mut footer);
                    footer.push(0);
                }
                footer.push(0);
            }
            fhdr(&mut footer, &mut rl, 2, 6);
            write_zigzag_i64(page.len() as i64, &mut footer);
            fhdr(&mut footer, &mut rl, 3, 6);
            write_zigzag_i64(4, &mut footer);
            footer.push(0);
        }
        footer.push(0);
    }
    let flen = footer.len() as u32;
    file.extend_from_slice(&footer);
    file.extend_from_slice(&flen.to_le_bytes());
    file.extend_from_slice(b"PAR1");

    let (schema, rows) = read_all_rows(file, false);
    assert_eq!(
        schema,
        vec![LogicalType::List(Box::new(LogicalType::Int64))]
    );
    assert_eq!(
        rows,
        vec![
            vec![ScalarValue::List(vec![
                ScalarValue::Int64(10),
                ScalarValue::Int64(20)
            ])],
            vec![ScalarValue::List(vec![])],
            vec![ScalarValue::Null],
            vec![ScalarValue::List(vec![ScalarValue::Int64(30)])],
        ]
    );
}

#[test]
fn empty_and_all_null_pages_with_nested_v2_delta_and_bss() {
    let schema = vec![
        LogicalType::Int64,
        LogicalType::Float64,
        LogicalType::Struct(Arc::from([
            (Box::from("a"), LogicalType::Int32),
            (Box::from("b"), LogicalType::Utf8),
        ])),
        LogicalType::List(Box::new(LogicalType::Int64)),
        LogicalType::List(Box::new(LogicalType::Struct(Arc::from([
            (Box::from("key"), LogicalType::Utf8),
            (Box::from("value"), LogicalType::Int64),
        ])))),
    ];

    // 1. 0-row nested file.
    let mut empty_out = Vec::new();
    let mut w0 = ParquetBatchWriter::with_options(ParquetWriteOptions {
        map_columns: vec![4],
        data_page_v2: true,
        delta_binary_packed: true,
        byte_stream_split: true,
        ..ParquetWriteOptions::default()
    })
    .unwrap();
    w0.begin(&["i", "f", "st", "lst", "mp"], &schema, &mut empty_out)
        .unwrap();
    w0.finish(&mut empty_out).unwrap();
    let (got_schema, got_rows) = read_all_rows(empty_out, false);
    assert_eq!(got_schema, schema);
    assert!(got_rows.is_empty());

    // 2. All-null rows across multiple V2 pages with DELTA_BINARY_PACKED + BYTE_STREAM_SPLIT.
    let st_null = make_struct_col(
        vec![
            ("a", make_i32_col(&[None, None, None, None])),
            ("b", make_utf8_col(&[None, None, None, None])),
        ],
        &[0, 1, 2, 3],
    );
    let lst_null = make_list_col(vec![0, 0, 0, 0, 0], make_i64_col(&[]), &[0, 1, 2, 3]);
    let mp_entries = make_struct_col(
        vec![("key", make_utf8_col(&[])), ("value", make_i64_col(&[]))],
        &[],
    );
    let mp_null = make_list_col(vec![0, 0, 0, 0, 0], mp_entries, &[0, 1, 2, 3]);
    let batch = VectorBatch::dense(
        vec![
            make_i64_col(&[None, None, None, None]),
            make_f64_col(&[None, None, None, None]),
            st_null,
            lst_null,
            mp_null,
        ],
        4,
        0,
    );
    let expected = batch_to_rows(core::slice::from_ref(&batch));
    let bytes = write_batches(
        &["i", "f", "st", "lst", "mp"],
        core::slice::from_ref(&batch),
        ParquetWriteOptions {
            map_columns: vec![4],
            data_page_v2: true,
            delta_binary_packed: true,
            byte_stream_split: true,
            page_rows: 2,
            row_group_rows: 4,
            ..ParquetWriteOptions::default()
        },
    );
    let (_, got) = read_all_rows(bytes, true);
    assert_eq!(got, expected);
}
