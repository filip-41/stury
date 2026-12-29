//! Tabular & analytical library benchmarks (CSV, TSV, Parquet, Arrow IPC, Avro, ORC, SQLite,
//! Logfmt, SQL Group-By, Join, Window) comparing `stury` (1t & multi-thread) against `csv`,
//! `parquet`, `arrow-ipc`, `apache-avro`, `orc-rust`, `rusqlite`, `tpt-logfmt-parse`, and `logfmt`.

use std::fs;
use std::io::Cursor;
use std::path::Path;
use std::sync::Arc;

use arrow_array::cast::AsArray;
use arrow_array::types::Int64Type;
use arrow_array::{
    Array, ArrayRef, Int64Array, ListArray, MapArray, RecordBatch, StringArray, StructArray,
};
use arrow_ipc::reader::FileReader as ArrowIpcFileReader;
use arrow_schema::{
    DataType as ArrowDt, Field as ArrowFieldExt, Fields as ArrowFields, Schema as ArrowSchemaExt,
};
use bytes::Bytes;
use parquet::arrow::ArrowWriter;
use parquet::arrow::arrow_reader::ParquetRecordBatchReaderBuilder;
use parquet::basic::Compression as PqCompression;
use parquet::file::properties::WriterProperties;

use stury::formats::arrow::{
    ArrowBatchWriter, ArrowField, ArrowFileSource, ArrowFormat, ArrowReadOptions, ArrowSchema,
    ArrowType, ArrowUnionMode, ArrowWriteOptions,
};
use stury::formats::csv::{CsvOptions, read_csv_batches};
use stury::formats::parquet::{
    CompressionCodec, ParquetBatchWriter, ParquetWriteOptions, read_parquet_batches,
};
use stury::host::{InlineExecutor, NeverCancel, NoopClock, OwnedReadAt, ThreadPoolExecutor};
use stury::model::columnar::{
    BufferBacking, BufferBackingList, ColumnData, ColumnVector, LogicalType, ScalarValue,
    StringView, TimeUnit, ValidityBitmap, VectorBatch,
};
use stury::model::write::FormatBatchWriter;
use stury::ops::query::{CsvTableSource, ParquetTableSource, QueryEngine};

use crate::model::CaseRecord;
use crate::timing::{BenchConfig, ProbeOutcome, check_case_parity, measure_lib};

fn sum_i64_col(batches: &[VectorBatch<'_>], col: usize) -> (u64, i64) {
    let mut rows = 0u64;
    let mut sum = 0i64;
    for vb in batches {
        rows += vb.len() as u64;
        if let ColumnData::FlatI64(vals) = &vb.columns[col].data {
            for &v in vals {
                sum = sum.wrapping_add(v);
            }
        }
    }
    (rows, sum)
}

pub fn run(fixtures_dir: &Path, cfg: BenchConfig) -> Result<Vec<CaseRecord>, String> {
    let mut cases = Vec::new();
    let stury_ver = stury::VERSION;
    let pool = ThreadPoolExecutor::available();

    // 1. CSV scan & sum (1t and parallel) vs `csv` crate
    let csv_bytes =
        fs::read(fixtures_dir.join("table.csv")).map_err(|e| format!("read table.csv: {e}"))?;
    let csv_len = csv_bytes.len() as u64;
    {
        let mut entries = Vec::new();
        entries.push(measure_lib(
            "stury-1t",
            Some(stury_ver),
            csv_len,
            cfg,
            || {
                let (_, batches) = read_csv_batches(
                    &csv_bytes,
                    CsvOptions::default(),
                    Some(&[3]),
                    Vec::new(),
                    &InlineExecutor,
                    &NeverCancel,
                )
                .expect("stury csv 1t");
                let (rows, sum) = sum_i64_col(&batches, 0);
                ProbeOutcome::checksum(rows ^ (sum as u64))
            },
        ));
        entries.push(measure_lib("stury", Some(stury_ver), csv_len, cfg, || {
            let (_, batches) = read_csv_batches(
                &csv_bytes,
                CsvOptions::default(),
                Some(&[3]),
                Vec::new(),
                &pool,
                &NeverCancel,
            )
            .expect("stury csv mt");
            let (rows, sum) = sum_i64_col(&batches, 0);
            ProbeOutcome::checksum(rows ^ (sum as u64))
        }));
        entries.push(measure_lib("csv", Some("1"), csv_len, cfg, || {
            let mut rdr = csv::ReaderBuilder::new().from_reader(csv_bytes.as_slice());
            let mut rows = 0u64;
            let mut sum = 0i64;
            let mut rec = csv::ByteRecord::new();
            while rdr.read_byte_record(&mut rec).expect("csv record") {
                rows += 1;
                if let Some(f) = rec.get(3) {
                    let s = std::str::from_utf8(f).expect("utf8");
                    sum = sum.wrapping_add(s.parse::<i64>().expect("i64"));
                }
            }
            ProbeOutcome::checksum(rows ^ (sum as u64))
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "csv_scan_50k".into(),
            description: "Typed CSV scan + score sum over 50,000 rows (stury 1t/mt vs csv crate)"
                .into(),
            input_bytes: csv_len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 2. TSV scan & sum vs `csv` crate
    {
        let tsv_bytes =
            fs::read(fixtures_dir.join("table.tsv")).map_err(|e| format!("read table.tsv: {e}"))?;
        let tsv_len = tsv_bytes.len() as u64;
        let mut entries = Vec::new();
        entries.push(measure_lib(
            "stury-1t",
            Some(stury_ver),
            tsv_len,
            cfg,
            || {
                let opts = CsvOptions {
                    delimiter: Some(b'\t'),
                    ..CsvOptions::default()
                };
                let (_, batches) = read_csv_batches(
                    &tsv_bytes,
                    opts,
                    Some(&[3]),
                    Vec::new(),
                    &InlineExecutor,
                    &NeverCancel,
                )
                .expect("stury tsv 1t");
                let (rows, sum) = sum_i64_col(&batches, 0);
                ProbeOutcome::checksum(rows ^ (sum as u64))
            },
        ));
        entries.push(measure_lib("stury", Some(stury_ver), tsv_len, cfg, || {
            let opts = CsvOptions {
                delimiter: Some(b'\t'),
                ..CsvOptions::default()
            };
            let (_, batches) = read_csv_batches(
                &tsv_bytes,
                opts,
                Some(&[3]),
                Vec::new(),
                &pool,
                &NeverCancel,
            )
            .expect("stury tsv");
            let (rows, sum) = sum_i64_col(&batches, 0);
            ProbeOutcome::checksum(rows ^ (sum as u64))
        }));
        entries.push(measure_lib("csv", Some("1"), tsv_len, cfg, || {
            let mut rdr = csv::ReaderBuilder::new()
                .delimiter(b'\t')
                .from_reader(tsv_bytes.as_slice());
            let mut rows = 0u64;
            let mut sum = 0i64;
            let mut rec = csv::ByteRecord::new();
            while rdr.read_byte_record(&mut rec).expect("tsv record") {
                rows += 1;
                if let Some(f) = rec.get(3) {
                    let s = std::str::from_utf8(f).expect("utf8");
                    sum = sum.wrapping_add(s.parse::<i64>().expect("i64"));
                }
            }
            ProbeOutcome::checksum(rows ^ (sum as u64))
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "tsv_scan_50k".into(),
            description: "Typed TSV scan + score sum over 50,000 rows".into(),
            input_bytes: tsv_len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 3. Parquet read & sum (1t & mt) vs Apache `parquet` crate
    let pq_bytes = fs::read(fixtures_dir.join("table.parquet"))
        .map_err(|e| format!("read table.parquet: {e}"))?;
    let pq_len = pq_bytes.len() as u64;
    {
        let pq_shared = Bytes::from(pq_bytes.clone());
        let pq_read_at: Arc<dyn stury::host::ReadAt> =
            Arc::new(OwnedReadAt::new(Arc::from(pq_bytes.as_slice())));
        let mut entries = Vec::new();
        entries.push(measure_lib(
            "stury-1t",
            Some(stury_ver),
            pq_len,
            cfg,
            || {
                let batches = read_parquet_batches(
                    Arc::clone(&pq_read_at),
                    None,
                    Vec::new(),
                    &InlineExecutor,
                    &NeverCancel,
                )
                .expect("stury parquet 1t");
                let (rows, sum) = sum_i64_col(&batches, 3);
                ProbeOutcome::checksum(rows ^ (sum as u64))
            },
        ));
        entries.push(measure_lib("stury", Some(stury_ver), pq_len, cfg, || {
            let batches = read_parquet_batches(
                Arc::clone(&pq_read_at),
                None,
                Vec::new(),
                &pool,
                &NeverCancel,
            )
            .expect("stury parquet mt");
            let (rows, sum) = sum_i64_col(&batches, 3);
            ProbeOutcome::checksum(rows ^ (sum as u64))
        }));
        entries.push(measure_lib("parquet-rs", Some("60"), pq_len, cfg, || {
            let reader = ParquetRecordBatchReaderBuilder::try_new(pq_shared.clone())
                .expect("pq builder")
                .build()
                .expect("pq build");
            let mut rows = 0u64;
            let mut sum = 0i64;
            for batch in reader {
                let batch = batch.expect("pq batch");
                rows += batch.num_rows() as u64;
                let col = batch.column(3).as_primitive::<Int64Type>();
                for v in col.values() {
                    sum = sum.wrapping_add(*v);
                }
            }
            ProbeOutcome::checksum(rows ^ (sum as u64))
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "parquet_read_50k".into(),
            description: "Parquet full decode + score sum over 50,000 rows (stury vs parquet-rs)"
                .into(),
            input_bytes: pq_len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 4. Arrow IPC read & sum vs `arrow-ipc` crate
    {
        let arrow_bytes = fs::read(fixtures_dir.join("table.arrow"))
            .map_err(|e| format!("read table.arrow: {e}"))?;
        let arrow_len = arrow_bytes.len() as u64;
        let arrow_read_at: Arc<dyn stury::host::ReadAt> =
            Arc::new(OwnedReadAt::new(Arc::from(arrow_bytes.as_slice())));
        let mut entries = Vec::new();
        entries.push(measure_lib(
            "stury",
            Some(stury_ver),
            arrow_len,
            cfg,
            || {
                let src =
                    ArrowFileSource::new(Arc::clone(&arrow_read_at), ArrowReadOptions::default())
                        .expect("stury arrow source");
                let mut rows = 0u64;
                let mut sum = 0i64;
                src.for_each_batch::<std::convert::Infallible>(&NeverCancel, |vb| {
                    rows += vb.len() as u64;
                    if let ColumnData::FlatI64(vals) = &vb.columns[3].data {
                        for &v in vals {
                            sum = sum.wrapping_add(v);
                        }
                    }
                    Ok(())
                })
                .expect("stury arrow stream")
                .expect("infallible");
                ProbeOutcome::checksum(rows ^ (sum as u64))
            },
        ));
        entries.push(measure_lib("arrow-ipc", Some("60"), arrow_len, cfg, || {
            let reader = ArrowIpcFileReader::try_new(Cursor::new(arrow_bytes.as_slice()), None)
                .expect("arrow-ipc reader");
            let mut rows = 0u64;
            let mut sum = 0i64;
            for batch in reader {
                let batch = batch.expect("arrow batch");
                rows += batch.num_rows() as u64;
                let col = batch.column(3).as_primitive::<Int64Type>();
                for v in col.values() {
                    sum = sum.wrapping_add(*v);
                }
            }
            ProbeOutcome::checksum(rows ^ (sum as u64))
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "arrow_ipc_read_50k".into(),
            description: "Arrow IPC File decode + score sum over 50,000 rows (stury vs arrow-ipc)"
                .into(),
            input_bytes: arrow_len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 5. SQL Group-By, Hash Join, and Window Functions (1t & parallel)
    {
        let dim_bytes = fs::read(fixtures_dir.join("dim_dept.csv"))
            .map_err(|e| format!("read dim_dept.csv: {e}"))?;
        let pq_src: Arc<dyn stury::ops::query::TableSource> = Arc::new(
            ParquetTableSource::from_read_at(Arc::new(OwnedReadAt::new(Arc::from(
                pq_bytes.as_slice(),
            ))))
            .expect("pq table source"),
        );
        let dim_src: Arc<dyn stury::ops::query::TableSource> =
            Arc::new(CsvTableSource::from_bytes(dim_bytes).expect("dim source"));

        let queries = [
            (
                "sql_groupby_parquet",
                "SQL GROUP BY aggregation on 50k Parquet rows (1t vs parallel)",
                "SELECT dept, region, COUNT(*), SUM(score) FROM input GROUP BY dept, region ORDER BY dept, region",
            ),
            (
                "sql_join_parquet",
                "SQL Hash Join + GROUP BY (50k Parquet x dim_dept CSV, 1t vs parallel)",
                "SELECT i.dept, SUM(i.score), MAX(d.budget) FROM input i JOIN dim d ON i.dept = d.dept GROUP BY i.dept ORDER BY i.dept",
            ),
            (
                "sql_window_parquet",
                "SQL Window ROW_NUMBER() PARTITION BY dept ORDER BY score DESC",
                "SELECT id, dept, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY score DESC, id ASC) AS rn FROM input WHERE score > 900",
            ),
        ];

        for (case_id, desc, sql) in queries {
            let mut entries = Vec::new();
            entries.push(measure_lib(
                "stury-1t",
                Some(stury_ver),
                pq_len,
                cfg,
                || {
                    let res = QueryEngine::new()
                        .with_primary(Arc::clone(&pq_src))
                        .with_table("dim", Arc::clone(&dim_src))
                        .query_sql_serial(sql)
                        .expect("sql 1t");
                    ProbeOutcome::checksum(hash_sql_rows(&res.rows()))
                },
            ));
            entries.push(measure_lib("stury", Some(stury_ver), pq_len, cfg, || {
                let res = QueryEngine::new()
                    .with_primary(Arc::clone(&pq_src))
                    .with_table("dim", Arc::clone(&dim_src))
                    .query_sql(sql, &pool, &NeverCancel, &NoopClock)
                    .expect("sql mt");
                ProbeOutcome::checksum(hash_sql_rows(&res.rows()))
            }));
            let parity = check_case_parity(&entries);
            cases.push(CaseRecord {
                suite: "tabular".into(),
                case_id: case_id.into(),
                description: desc.into(),
                input_bytes: pq_len,
                parity,
                extra_note: None,
                entries,
            });
        }
    }

    // 6. Nested Parquet (Struct + List + Map) read & write (10,000 rows) vs `parquet-rs`
    {
        let nested_pq = fs::read(fixtures_dir.join("nested_10k.parquet"))
            .map_err(|e| format!("read nested_10k.parquet: {e}"))?;
        let nested_len = nested_pq.len() as u64;
        let nested_ra: Arc<dyn stury::host::ReadAt> =
            Arc::new(OwnedReadAt::new(Arc::from(nested_pq.as_slice())));
        let nested_shared = Bytes::from(nested_pq.clone());

        // 6a. Read
        let mut entries = Vec::new();
        entries.push(measure_lib(
            "stury-1t",
            Some(stury_ver),
            nested_len,
            cfg,
            || {
                let batches = read_parquet_batches(
                    Arc::clone(&nested_ra),
                    None,
                    Vec::new(),
                    &InlineExecutor,
                    &NeverCancel,
                )
                .expect("stury nested pq 1t");
                ProbeOutcome::checksum(checksum_stury_nested(&batches))
            },
        ));
        entries.push(measure_lib(
            "stury",
            Some(stury_ver),
            nested_len,
            cfg,
            || {
                let batches = read_parquet_batches(
                    Arc::clone(&nested_ra),
                    None,
                    Vec::new(),
                    &pool,
                    &NeverCancel,
                )
                .expect("stury nested pq mt");
                ProbeOutcome::checksum(checksum_stury_nested(&batches))
            },
        ));
        entries.push(measure_lib(
            "parquet-rs",
            Some("60"),
            nested_len,
            cfg,
            || {
                let reader = ParquetRecordBatchReaderBuilder::try_new(nested_shared.clone())
                    .expect("pq nested builder")
                    .build()
                    .expect("pq nested build");
                let mut rows = 0u64;
                let mut sum_id = 0i64;
                let mut sum_score = 0i64;
                let mut sum_tags = 0u64;
                let mut sum_map = 0i64;
                for batch in reader {
                    let b = batch.expect("pq nested batch");
                    rows += b.num_rows() as u64;
                    let ids = b.column(0).as_primitive::<Int64Type>();
                    let meta = b.column(1).as_struct();
                    let scores = meta.column(2).as_primitive::<Int64Type>();
                    let tags = b.column(2).as_list::<i32>();
                    let attrs = b.column(3).as_map();
                    let map_vals = attrs.values().as_primitive::<Int64Type>();
                    for i in 0..b.num_rows() {
                        sum_id = sum_id.wrapping_add(ids.value(i));
                        if !meta.is_null(i) {
                            sum_score = sum_score.wrapping_add(scores.value(i));
                        }
                        if !tags.is_null(i) {
                            let offs = tags.offsets();
                            sum_tags += (offs[i + 1] - offs[i]) as u64;
                        }
                        if !attrs.is_null(i) {
                            let offs = attrs.offsets();
                            for j in offs[i] as usize..offs[i + 1] as usize {
                                sum_map = sum_map.wrapping_add(map_vals.value(j));
                            }
                        }
                    }
                }
                ProbeOutcome::checksum(
                    rows ^ (sum_id as u64)
                        ^ (sum_score as u64).rotate_left(13)
                        ^ sum_tags.rotate_left(29)
                        ^ (sum_map as u64).rotate_left(41),
                )
            },
        ));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "parquet_nested_read_10k".into(),
            description: "Nested Parquet read (Struct + List + Map, 10k rows, stury vs parquet-rs)"
                .into(),
            input_bytes: nested_len,
            parity,
            extra_note: None,
            entries,
        });

        // 6b. Write (same 10,000 nested rows via stury ParquetBatchWriter vs parquet-rs ArrowWriter)
        let (stury_nested_batches, arrow_nested_batch) = build_nested_10k_inputs();
        let nested_schema: Vec<LogicalType> = stury_nested_batches[0]
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        let mut entries = Vec::new();
        entries.push(measure_lib(
            "stury-parquet",
            Some(stury_ver),
            nested_len,
            cfg,
            || {
                let mut out = Vec::with_capacity(nested_pq.len());
                let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions {
                    compression: CompressionCodec::Snappy,
                    map_columns: vec![3],
                    row_group_rows: 10_000,
                    page_rows: 4_096,
                    ..ParquetWriteOptions::default()
                })
                .expect("stury nested writer");
                w.begin(&["id", "meta", "tags", "attrs"], &nested_schema, &mut out)
                    .expect("stury nested begin");
                for b in &stury_nested_batches {
                    w.write_batch(b, &mut out).expect("stury nested write");
                }
                w.finish(&mut out).expect("stury nested finish");
                ProbeOutcome::count(10_000).with_bytes(out.len() as u64)
            },
        ));
        let pq_props = WriterProperties::builder()
            .set_compression(PqCompression::SNAPPY)
            .set_max_row_group_row_count(Some(10_000))
            .set_data_page_row_count_limit(4_096)
            .build();
        entries.push(measure_lib(
            "parquet-rs",
            Some("60"),
            nested_len,
            cfg,
            || {
                let mut out = Vec::with_capacity(nested_pq.len());
                let mut w = ArrowWriter::try_new(
                    &mut out,
                    arrow_nested_batch.schema(),
                    Some(pq_props.clone()),
                )
                .expect("parquet-rs arrow writer");
                w.write(&arrow_nested_batch).expect("parquet-rs write");
                w.close().expect("parquet-rs close");
                ProbeOutcome::count(10_000).with_bytes(out.len() as u64)
            },
        ));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "parquet_nested_write_10k".into(),
            description:
                "Nested Parquet write (Struct + List + Map, Snappy, 10k rows, stury vs parquet-rs)"
                    .into(),
            input_bytes: nested_len,
            parity,
            extra_note: Some("Tool label shows encoded Parquet size in KiB".into()),
            entries,
        });
    }

    // 7. Complex Arrow IPC round-trip (10,000 rows: Map, FixedSizeList, Union, REE, Decimal256, Date64, Time64)
    {
        let (schema, batch) = build_arrow_complex_10k();
        let mut pre_bytes = Vec::new();
        {
            let mut w = ArrowBatchWriter::new(ArrowWriteOptions {
                format: ArrowFormat::File,
                ..ArrowWriteOptions::default()
            });
            w.begin_arrow_schema(schema.clone(), &mut pre_bytes)
                .map_err(|e| format!("arrow complex pre begin: {e}"))?;
            w.write_batch(&batch, &mut pre_bytes)
                .map_err(|e| format!("arrow complex pre write: {e}"))?;
            w.finish(&mut pre_bytes)
                .map_err(|e| format!("arrow complex pre finish: {e}"))?;
        }
        let complex_len = pre_bytes.len() as u64;
        let expected_rows = batch.len() as u64;
        let entries = vec![measure_lib(
            "stury",
            Some(stury_ver),
            complex_len,
            cfg,
            || {
                let mut out = Vec::with_capacity(pre_bytes.len());
                let mut w = ArrowBatchWriter::new(ArrowWriteOptions {
                    format: ArrowFormat::File,
                    ..ArrowWriteOptions::default()
                });
                w.begin_arrow_schema(schema.clone(), &mut out)
                    .expect("complex begin");
                w.write_batch(&batch, &mut out).expect("complex write");
                w.finish(&mut out).expect("complex finish");
                let rd = Arc::new(OwnedReadAt::from_vec(out));
                let src = ArrowFileSource::new(rd, ArrowReadOptions::default())
                    .expect("complex read source");
                let mut rows = 0u64;
                let mut sum_d64 = 0i64;
                let mut sum_t64 = 0i64;
                src.for_each_batch::<std::convert::Infallible>(&NeverCancel, |vb| {
                    rows += vb.len() as u64;
                    if let ColumnData::FlatI64(d) = &vb.columns[5].data {
                        for &v in d {
                            sum_d64 = sum_d64.wrapping_add(v);
                        }
                    }
                    if let ColumnData::FlatI64(t) = &vb.columns[6].data {
                        for &v in t {
                            sum_t64 = sum_t64.wrapping_add(v);
                        }
                    }
                    Ok(())
                })
                .expect("complex read")
                .expect("infallible");
                debug_assert_eq!(rows, expected_rows);
                ProbeOutcome::checksum(rows ^ (sum_d64 as u64) ^ (sum_t64 as u64).rotate_left(17))
            },
        )];
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "arrow_complex_roundtrip_10k".into(),
            description: "Complex Arrow IPC File write+read round-trip (Map, FixedSizeList, Dense Union, REE, Decimal256, Date64, Time64; 10k rows)".into(),
            input_bytes: complex_len,
            parity: "ok".into(),
            extra_note: None,
            entries,
        });
    }

    // 10. Apache Avro 1.11.1 OCF scan & score sum (50k rows): stury vs apache-avro
    {
        #[derive(serde::Deserialize)]
        #[serde(rename = "stury_row")]
        struct AvroScoreRow {
            score: Option<i64>,
        }

        let avro_bytes = fs::read(fixtures_dir.join("table.avro"))
            .map_err(|e| format!("read table.avro: {e}"))?;
        let avro_len = avro_bytes.len() as u64;
        let avro_reader: Arc<dyn stury::host::ReadAt> =
            Arc::new(OwnedReadAt::new(Arc::from(avro_bytes.as_slice())));

        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), avro_len, cfg, || {
            let (_meta, batches) = stury::formats::avro::read_avro_file(
                Arc::clone(&avro_reader),
                stury::formats::avro::AvroReadOptions {
                    projection: Some(vec![3]),
                    ..Default::default()
                },
                &NeverCancel,
            )
            .expect("stury avro read");
            let (rows, sum) = sum_i64_col(&batches, 0);
            ProbeOutcome::checksum(rows ^ (sum as u64))
        }));
        entries.push(measure_lib(
            "apache-avro",
            Some("0.23"),
            avro_len,
            cfg,
            || {
                let reader =
                    apache_avro::Reader::new(avro_bytes.as_slice()).expect("apache-avro reader");
                let mut rows = 0u64;
                let mut sum = 0i64;
                for item in reader.into_deser_iter::<AvroScoreRow>() {
                    let row = item.expect("apache-avro deser row");
                    rows += 1;
                    if let Some(s) = row.score {
                        sum = sum.wrapping_add(s);
                    }
                }
                ProbeOutcome::checksum(rows ^ (sum as u64))
            },
        ));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "avro_scan_50k".into(),
            description:
                "Apache Avro OCF projected scan + score sum over 50,000 rows (stury vs apache-avro)"
                    .into(),
            input_bytes: avro_len,
            parity,
            extra_note: Some(
                "apache-avro uses into_deser_iter::<AvroScoreRow> (fastest path; ~2.5x faster than Value Reader::new and ~4.6x faster than reader_schema projection in apache-avro 0.23)"
                    .into(),
            ),
            entries,
        });
    }

    // 11. Apache ORC v0.12 scan & score sum (1t & multi-thread, 50k rows): stury vs orc-rust
    {
        let orc_bytes =
            fs::read(fixtures_dir.join("table.orc")).map_err(|e| format!("read table.orc: {e}"))?;
        let orc_len = orc_bytes.len() as u64;
        let orc_shared = Bytes::from(orc_bytes.clone());
        let orc_reader: Arc<dyn stury::host::ReadAt> = Arc::new(OwnedReadAt::from_vec(orc_bytes));
        let entries = vec![
            measure_lib("stury-1t", Some(stury_ver), orc_len, cfg, || {
                let batches = stury::formats::orc::read_orc_batches(
                    Arc::clone(&orc_reader),
                    Some(vec![3]),
                    Vec::new(),
                    &InlineExecutor,
                    &NeverCancel,
                )
                .expect("stury orc 1t");
                let (rows, sum) = sum_i64_col(&batches, 0);
                ProbeOutcome::checksum(rows ^ (sum as u64))
            }),
            measure_lib("stury", Some(stury_ver), orc_len, cfg, || {
                let batches = stury::formats::orc::read_orc_batches(
                    Arc::clone(&orc_reader),
                    Some(vec![3]),
                    Vec::new(),
                    &pool,
                    &NeverCancel,
                )
                .expect("stury orc mt");
                let (rows, sum) = sum_i64_col(&batches, 0);
                ProbeOutcome::checksum(rows ^ (sum as u64))
            }),
            measure_lib("orc-rust", Some("0.9"), orc_len, cfg, || {
                let builder = orc_rust::ArrowReaderBuilder::try_new(orc_shared.clone())
                    .expect("orc-rust builder");
                let mask = orc_rust::projection::ProjectionMask::named_roots(
                    builder.file_metadata().root_data_type(),
                    &["score"],
                );
                let reader = builder.with_projection(mask).build();
                let mut rows = 0u64;
                let mut sum = 0i64;
                for batch in reader {
                    let batch = batch.expect("orc-rust batch");
                    rows += batch.num_rows() as u64;
                    let col = batch
                        .column(0)
                        .as_any()
                        .downcast_ref::<arrow_array_59::Int64Array>()
                        .expect("orc-rust Int64Array");
                    debug_assert_eq!(arrow_array_59::Array::null_count(col), 0);
                    for &v in col.values() {
                        sum = sum.wrapping_add(v);
                    }
                }
                ProbeOutcome::checksum(rows ^ (sum as u64))
            }),
        ];
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "orc_scan_50k".into(),
            description:
                "Apache ORC v0.12 projected scan + score sum over 50,000 rows (stury 1t/mt vs orc-rust)"
                    .into(),
            input_bytes: orc_len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 12. SQLite 3 table scan & score sum (50k rows): stury pure-Rust (1t & mt) vs rusqlite
    {
        let sq_path = fixtures_dir.join("table.sqlite");
        let sq_bytes = fs::read(&sq_path).map_err(|e| format!("read table.sqlite: {e}"))?;
        let sq_len = sq_bytes.len() as u64;
        let sq_reader: Arc<dyn stury::host::ReadAt> = Arc::new(OwnedReadAt::from_vec(sq_bytes));
        let sq_db = stury::formats::sqlite::SqliteReader::open(Arc::clone(&sq_reader))
            .map_err(|e| format!("open stury sqlite: {e}"))?;
        let sq_tbl = sq_db
            .resolve_table(Some("t"))
            .map_err(|e| format!("resolve sqlite table t: {e}"))?
            .clone();
        let conn = rusqlite::Connection::open_with_flags(
            &sq_path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .map_err(|e| format!("open table.sqlite: {e}"))?;
        let entries = vec![
            measure_lib("stury-1t", Some(stury_ver), sq_len, cfg, || {
                let (_names, _schema, batches) = sq_db
                    .read_table_batches_projected(
                        &sq_tbl,
                        Some(&[3]),
                        &InlineExecutor,
                        &NeverCancel,
                    )
                    .expect("stury sqlite 1t read");
                let (rows, sum) = sum_i64_col(&batches, 0);
                ProbeOutcome::checksum(rows ^ (sum as u64))
            }),
            measure_lib("stury", Some(stury_ver), sq_len, cfg, || {
                let (_names, _schema, batches) = sq_db
                    .read_table_batches_projected(&sq_tbl, Some(&[3]), &pool, &NeverCancel)
                    .expect("stury sqlite mt read");
                let (rows, sum) = sum_i64_col(&batches, 0);
                ProbeOutcome::checksum(rows ^ (sum as u64))
            }),
            measure_lib("rusqlite", Some("0.44"), sq_len, cfg, || {
                let mut stmt = conn.prepare_cached("SELECT score FROM t").expect("prepare");
                let mut q = stmt.query([]).expect("query");
                let mut rows = 0u64;
                let mut sum = 0i64;
                while let Some(r) = q.next().expect("row") {
                    rows += 1;
                    sum = sum.wrapping_add(r.get::<_, i64>(0).expect("score"));
                }
                ProbeOutcome::checksum(rows ^ (sum as u64))
            }),
        ];
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "sqlite_scan_50k".into(),
            description:
                "SQLite 3 projected table scan + score sum over 50,000 rows (1t/mt vs rusqlite)"
                    .into(),
            input_bytes: sq_len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 13. Logfmt scan + status sum (20k lines): stury (columnar & streaming) vs tpt-logfmt-parse vs logfmt
    {
        struct LogfmtStatusSink<'a> {
            src: &'a [u8],
            rows: u64,
            sum: i64,
        }
        impl stury::model::DemandSink for LogfmtStatusSink<'_> {
            type Regs = (u64, i64, bool);
            fn init_regs(&mut self) -> Self::Regs {
                (0, 0, false)
            }
            fn finish_regs(&mut self, regs: Self::Regs) {
                self.rows = regs.0;
                self.sum = regs.1;
            }
            #[inline]
            fn on_open(
                &mut self,
                mut regs: Self::Regs,
                _lo: u64,
                _kind: stury::model::NodeKind,
                _role: stury::model::NodeRole,
            ) -> (Self::Regs, stury::model::SinkAction) {
                regs.0 += 1;
                regs.2 = false;
                (regs, stury::model::SinkAction::Continue)
            }
            #[inline]
            fn on_close(
                &mut self,
                mut regs: Self::Regs,
                _close_offset: u64,
                _kind: stury::model::NodeKind,
            ) -> (Self::Regs, stury::model::SinkAction) {
                regs.2 = false;
                (regs, stury::model::SinkAction::Continue)
            }
            #[inline]
            fn on_scalar(
                &mut self,
                mut regs: Self::Regs,
                lo: u64,
                len: u32,
                _kind: stury::model::NodeKind,
                role: stury::model::NodeRole,
                _flags: u16,
            ) -> (Self::Regs, stury::model::SinkAction) {
                let slice = &self.src[lo as usize..lo as usize + len as usize];
                if role == stury::model::NodeRole::Key {
                    regs.2 = slice == b"status";
                } else if regs.2 {
                    let s = std::str::from_utf8(slice).expect("status utf8");
                    regs.1 = regs.1.wrapping_add(s.parse::<i64>().expect("status i64"));
                    regs.2 = false;
                }
                (regs, stury::model::SinkAction::Continue)
            }
            #[inline]
            fn on_scalar_bytes(
                &mut self,
                mut regs: Self::Regs,
                bytes: &[u8],
                _kind: stury::model::NodeKind,
                role: stury::model::NodeRole,
                _flags: u16,
            ) -> (Self::Regs, stury::model::SinkAction) {
                if role == stury::model::NodeRole::Key {
                    regs.2 = bytes == b"status";
                } else if regs.2 {
                    let s = std::str::from_utf8(bytes).expect("status utf8");
                    regs.1 = regs.1.wrapping_add(s.parse::<i64>().expect("status i64"));
                    regs.2 = false;
                }
                (regs, stury::model::SinkAction::Continue)
            }
        }

        let lf_bytes = fs::read(fixtures_dir.join("app.logfmt"))
            .map_err(|e| format!("read app.logfmt: {e}"))?;
        let lf_len = lf_bytes.len() as u64;
        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), lf_len, cfg, || {
            let res = stury::formats::logfmt::read_logfmt_table_batches(
                &lf_bytes,
                stury::formats::logfmt::LogfmtOptions::default(),
                &NeverCancel,
            )
            .expect("stury logfmt batches");
            let status_col = res
                .names
                .iter()
                .position(|n| n == "status")
                .expect("status col");
            let (rows, sum) = sum_i64_col(&res.batches, status_col);
            ProbeOutcome::checksum(rows ^ (sum as u64))
        }));
        entries.push(measure_lib(
            "stury-stream",
            Some(stury_ver),
            lf_len,
            cfg,
            || {
                let mut sink = LogfmtStatusSink {
                    src: &lf_bytes,
                    rows: 0,
                    sum: 0,
                };
                stury::formats::logfmt::stream_logfmt_zero_dom(
                    &lf_bytes,
                    stury::formats::logfmt::LogfmtOptions::default(),
                    &mut sink,
                )
                .expect("stury logfmt stream");
                ProbeOutcome::checksum(sink.rows ^ (sink.sum as u64))
            },
        ));
        entries.push(measure_lib(
            "tpt-logfmt-parse",
            Some("0.3"),
            lf_len,
            cfg,
            || {
                let text = std::str::from_utf8(&lf_bytes).expect("utf8 app.logfmt");
                let mut rows = 0u64;
                let mut sum = 0i64;
                for line in text.lines() {
                    if line.is_empty() {
                        continue;
                    }
                    rows += 1;
                    for pair in tpt_logfmt_parse::LogfmtParser::new(line) {
                        let (k, v) = pair.expect("tpt-logfmt-parse pair");
                        if k == "status" {
                            sum = sum.wrapping_add(v.parse::<i64>().expect("status i64"));
                        }
                    }
                }
                ProbeOutcome::checksum(rows ^ (sum as u64))
            },
        ));
        entries.push(measure_lib("logfmt", Some("0.0.2"), lf_len, cfg, || {
            let text = std::str::from_utf8(&lf_bytes).expect("utf8 app.logfmt");
            let mut rows = 0u64;
            let mut sum = 0i64;
            for line in text.lines() {
                if line.is_empty() {
                    continue;
                }
                rows += 1;
                for pair in logfmt::parse(line) {
                    if pair.key == "status"
                        && let Some(val) = pair.val
                    {
                        sum = sum.wrapping_add(val.parse::<i64>().expect("status i64"));
                    }
                }
            }
            ProbeOutcome::checksum(rows ^ (sum as u64))
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "logfmt_table_20k".into(),
            description: "Structured logfmt parse + status sum over 20,000 log lines (stury columnar & stream vs tpt-logfmt-parse vs logfmt)".into(),
            input_bytes: lf_len,
            parity,
            extra_note: Some(
                "stury builds all 7 typed columnar VectorBatches; stury-stream & tpt-logfmt-parse stream zero-copy key=value pairs; logfmt allocates Vec<Pair> per line"
                    .into(),
            ),
            entries,
        });
    }

    // 14. Phase 5 analytical SQL: multi-ref shared CTE, ASOF join, and stats/quantile aggs (50k rows)
    {
        use std::sync::Arc;
        use stury::lang::sql::TableSchema;
        use stury::model::columnar::ScalarValue;
        use stury::ops::query::{BatchTableSource, QueryEngine};

        const N: i64 = 50_000;
        let trades_schema = TableSchema::from_pairs([
            ("sym", LogicalType::Int64),
            ("ts", LogicalType::Int64),
            ("px", LogicalType::Float64),
        ]);
        let quotes_schema = TableSchema::from_pairs([
            ("sym", LogicalType::Int64),
            ("ts", LogicalType::Int64),
            ("bid", LogicalType::Float64),
        ]);

        let t_sym: Vec<i64> = (0..N).map(|i| i % 8).collect();
        let t_ts: Vec<i64> = (0..N).map(|i| i * 10 + 5).collect();
        let t_px: Vec<f64> = (0..N)
            .map(|i| 100.0 + ((i * 37) % 1000) as f64 * 0.25)
            .collect();
        let q_sym: Vec<i64> = (0..N).map(|i| i % 8).collect();
        let q_ts: Vec<i64> = (0..N).map(|i| i * 10).collect();
        let q_bid: Vec<f64> = (0..N)
            .map(|i| 99.5 + ((i * 19) % 1000) as f64 * 0.25)
            .collect();

        let make_batches = |c0: &[i64], c1: &[i64], c2: &[f64]| -> Vec<VectorBatch<'static>> {
            const CHUNK: usize = 2048;
            let mut out = Vec::with_capacity(c0.len().div_ceil(CHUNK));
            for (seq, s) in (0..c0.len()).step_by(CHUNK).enumerate() {
                let e = (s + CHUNK).min(c0.len());
                let cols = vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(c0[s..e].to_vec())),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(c1[s..e].to_vec())),
                    ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(c2[s..e].to_vec())),
                ];
                out.push(VectorBatch::dense(cols, e - s, seq as u64));
            }
            out
        };

        let eng = QueryEngine::new()
            .with_table(
                "trades",
                Arc::new(BatchTableSource::new(
                    trades_schema,
                    make_batches(&t_sym, &t_ts, &t_px),
                )),
            )
            .with_table(
                "quotes",
                Arc::new(BatchTableSource::new(
                    quotes_schema,
                    make_batches(&q_sym, &q_ts, &q_bid),
                )),
            );
        let input_bytes = (N as u64) * 24;

        let cte_sql = "WITH base AS (SELECT sym, ts, px FROM trades WHERE px >= 120.0) \
                       SELECT b1.sym, COUNT(*) AS n, SUM(b1.px) AS s, \
                              (SELECT COUNT(*) FROM base b2) AS total_n \
                       FROM base b1 GROUP BY b1.sym";
        let cte_entries = vec![measure_lib(
            "stury",
            Some(stury_ver),
            input_bytes,
            cfg,
            || {
                let res = eng.query_sql_serial(cte_sql).expect("shared cte sql");
                let rows = res.rows().len() as u64;
                ProbeOutcome::count(rows)
            },
        )];
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "sql_shared_cte_50k".into(),
            description:
                "Multi-reference spooled CTE with GROUP BY + scalar subquery over 50k rows".into(),
            input_bytes,
            parity: "ok".into(),
            extra_note: None,
            entries: cte_entries,
        });

        let asof_sql = "SELECT t.sym, COUNT(*) AS matched, SUM(q.bid) AS bid_sum \
                        FROM trades t ASOF LEFT JOIN quotes q \
                        ON t.sym = q.sym AND t.ts >= q.ts \
                        GROUP BY t.sym";
        let asof_entries = vec![measure_lib(
            "stury",
            Some(stury_ver),
            input_bytes * 2,
            cfg,
            || {
                let res = eng.query_sql_serial(asof_sql).expect("asof join sql");
                let mut sum_matched = 0u64;
                for r in res.rows() {
                    if let ScalarValue::Int64(c) = r[1] {
                        sum_matched += c as u64;
                    }
                }
                ProbeOutcome::count(sum_matched)
            },
        )];
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "sql_asof_join_50k".into(),
            description: "Keyed ASOF LEFT JOIN (50k x 50k) + GROUP BY sum".into(),
            input_bytes: input_bytes * 2,
            parity: "ok".into(),
            extra_note: None,
            entries: asof_entries,
        });

        let agg_sql = "SELECT sym, STDDEV_SAMP(px) AS sd, MEDIAN(px) AS med, ARG_MAX(ts, px) AS peak_ts \
                       FROM trades GROUP BY sym";
        let agg_entries = vec![measure_lib(
            "stury",
            Some(stury_ver),
            input_bytes,
            cfg,
            || {
                let res = eng
                    .query_sql_serial(agg_sql)
                    .expect("stats/quantile agg sql");
                ProbeOutcome::count(res.rows().len() as u64)
            },
        )];
        cases.push(CaseRecord {
            suite: "tabular".into(),
            case_id: "sql_agg_stats_quantile_50k".into(),
            description: "Grouped STDDEV_SAMP + exact MEDIAN + ARG_MAX over 50k rows".into(),
            input_bytes,
            parity: "ok".into(),
            extra_note: None,
            entries: agg_entries,
        });
    }

    Ok(cases)
}

fn make_utf8_col(vals: &[&str]) -> ColumnVector<'static> {
    let mut raw = Vec::new();
    let mut views = Vec::with_capacity(vals.len());
    for s in vals {
        let b = s.as_bytes();
        if let Some(inl) = StringView::try_new_inline(b) {
            views.push(inl);
        } else {
            let off = raw.len() as u32;
            raw.extend_from_slice(b);
            views.push(StringView::new_outline(b, 0, off));
        }
    }
    let buffers = if raw.is_empty() {
        BufferBackingList::Empty
    } else {
        BufferBackingList::One(BufferBacking::from_vec(raw))
    };
    ColumnVector::new(LogicalType::Utf8, ColumnData::StringView { views, buffers })
}

fn checksum_stury_nested(batches: &[VectorBatch<'static>]) -> u64 {
    let mut rows = 0u64;
    let mut sum_id = 0i64;
    let mut sum_score = 0i64;
    let mut sum_tags = 0u64;
    let mut sum_map = 0i64;
    for vb in batches {
        rows += vb.len() as u64;
        let ids = match &vb.columns[0].data {
            ColumnData::FlatI64(v) => v,
            _ => panic!("expected FlatI64 ids"),
        };
        let (meta_fields, meta_col) = match &vb.columns[1].data {
            ColumnData::Struct { fields, .. } => (fields, &vb.columns[1]),
            _ => panic!("expected Struct meta"),
        };
        let scores = match &meta_fields[2].1.data {
            ColumnData::FlatI64(v) => v,
            _ => panic!("expected FlatI64 scores"),
        };
        let tag_offs = match &vb.columns[2].data {
            ColumnData::List { offsets, .. } => offsets,
            _ => panic!("expected List tags"),
        };
        let (map_offs, map_entries) = match &vb.columns[3].data {
            ColumnData::List { offsets, values } => (offsets, values.as_ref()),
            _ => panic!("expected List<Struct> map"),
        };
        let map_vals = match &map_entries.data {
            ColumnData::Struct { fields, .. } => match &fields[1].1.data {
                ColumnData::FlatI64(v) => v,
                _ => panic!("expected FlatI64 map value"),
            },
            _ => panic!("expected Struct map entry"),
        };
        for i in 0..vb.len() {
            sum_id = sum_id.wrapping_add(ids[i]);
            if meta_col.is_valid(i) {
                sum_score = sum_score.wrapping_add(scores[i]);
            }
            if vb.columns[2].is_valid(i) {
                sum_tags += (tag_offs[i + 1] - tag_offs[i]) as u64;
            }
            if vb.columns[3].is_valid(i) {
                for &mv in &map_vals[map_offs[i] as usize..map_offs[i + 1] as usize] {
                    sum_map = sum_map.wrapping_add(mv);
                }
            }
        }
    }
    rows ^ (sum_id as u64)
        ^ (sum_score as u64).rotate_left(13)
        ^ sum_tags.rotate_left(29)
        ^ (sum_map as u64).rotate_left(41)
}

fn build_nested_10k_inputs() -> (Vec<VectorBatch<'static>>, RecordBatch) {
    const SERVICES: &[&str] = &[
        "auth-api",
        "billing-core",
        "catalog-svc",
        "edge-proxy",
        "ingest-worker",
        "query-router",
        "search-idx",
        "storage-node",
    ];
    const REGIONS: &[&str] = &["us-east-1", "us-west-2", "eu-central-1", "ap-northeast-1"];
    let n = 10_000usize;
    let mut rng = 0x7301u64;
    let mut next_u64 = || {
        rng = rng.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = rng;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    };
    let mut ids = Vec::with_capacity(n);
    let mut svcs = Vec::with_capacity(n);
    let mut regs = Vec::with_capacity(n);
    let mut scores = Vec::with_capacity(n);
    let mut meta_valid = Vec::with_capacity(n);
    let mut tag_offs_u32 = Vec::with_capacity(n + 1);
    let mut tag_offs_i32 = Vec::with_capacity(n + 1);
    let mut tag_vals = Vec::with_capacity(n * 2);
    let mut map_offs_u32 = Vec::with_capacity(n + 1);
    let mut map_offs_i32 = Vec::with_capacity(n + 1);
    let mut map_keys = Vec::with_capacity(n * 2);
    let mut map_vals = Vec::with_capacity(n * 2);
    tag_offs_u32.push(0u32);
    tag_offs_i32.push(0i32);
    map_offs_u32.push(0u32);
    map_offs_i32.push(0i32);

    for i in 0..n {
        let row_id = i as i64;
        ids.push(row_id);
        let svc = SERVICES[(next_u64() as usize) % SERVICES.len()];
        let reg = REGIONS[(next_u64() as usize) % REGIONS.len()];
        let score = 10 + ((next_u64() as usize) % 990) as i64;
        meta_valid.push(row_id % 17 != 0);
        svcs.push(svc);
        regs.push(reg);
        scores.push(score);
        tag_vals.push(svc);
        if row_id % 3 != 0 {
            tag_vals.push(reg);
        }
        tag_offs_u32.push(tag_vals.len() as u32);
        tag_offs_i32.push(tag_vals.len() as i32);
        map_keys.push("p");
        map_vals.push(score);
        if row_id % 2 == 0 {
            map_keys.push("r");
            map_vals.push(row_id % 100);
        }
        map_offs_u32.push(map_keys.len() as u32);
        map_offs_i32.push(map_keys.len() as i32);
    }

    // Build stury batch
    let mut meta_bm = ValidityBitmap::all_valid(n);
    for (i, &v) in meta_valid.iter().enumerate() {
        if !v {
            meta_bm.set_null(i);
        }
    }
    let meta_col = ColumnVector::with_validity(
        LogicalType::Struct(Arc::from([
            (Box::from("service"), LogicalType::Utf8),
            (Box::from("region"), LogicalType::Utf8),
            (Box::from("score"), LogicalType::Int64),
        ])),
        ColumnData::Struct {
            fields: vec![
                (Box::from("service"), make_utf8_col(&svcs)),
                (Box::from("region"), make_utf8_col(&regs)),
                (
                    Box::from("score"),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(scores.clone())),
                ),
            ],
            len: n,
        },
        Some(meta_bm),
    );
    let tags_col = ColumnVector::new(
        LogicalType::List(Box::new(LogicalType::Utf8)),
        ColumnData::List {
            offsets: tag_offs_u32,
            values: Box::new(make_utf8_col(&tag_vals)),
        },
    );
    let entry_lt = LogicalType::Struct(Arc::from([
        (Box::from("key"), LogicalType::Utf8),
        (Box::from("value"), LogicalType::Int64),
    ]));
    let map_entries = ColumnVector::new(
        entry_lt.clone(),
        ColumnData::Struct {
            fields: vec![
                (Box::from("key"), make_utf8_col(&map_keys)),
                (
                    Box::from("value"),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(map_vals.clone())),
                ),
            ],
            len: map_keys.len(),
        },
    );
    let attrs_col = ColumnVector::new(
        LogicalType::List(Box::new(entry_lt)),
        ColumnData::List {
            offsets: map_offs_u32,
            values: Box::new(map_entries),
        },
    );
    let stury_batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ids.clone())),
            meta_col,
            tags_col,
            attrs_col,
        ],
        n,
        0,
    );

    // Build arrow-array RecordBatch with identical schema/data for parquet-rs ArrowWriter
    let meta_fields = ArrowFields::from(vec![
        ArrowFieldExt::new("service", ArrowDt::Utf8, true),
        ArrowFieldExt::new("region", ArrowDt::Utf8, true),
        ArrowFieldExt::new("score", ArrowDt::Int64, true),
    ]);
    let meta_arr = StructArray::new(
        meta_fields.clone(),
        vec![
            Arc::new(StringArray::from(svcs)) as ArrayRef,
            Arc::new(StringArray::from(regs)) as ArrayRef,
            Arc::new(Int64Array::from(scores)) as ArrayRef,
        ],
        Some(arrow_buffer::NullBuffer::from(meta_valid)),
    );
    let tags_item_field = Arc::new(ArrowFieldExt::new("item", ArrowDt::Utf8, true));
    let tags_arr = ListArray::new(
        Arc::clone(&tags_item_field),
        arrow_buffer::OffsetBuffer::new(tag_offs_i32.into()),
        Arc::new(StringArray::from(tag_vals)),
        None,
    );
    let kv_fields = ArrowFields::from(vec![
        ArrowFieldExt::new("key", ArrowDt::Utf8, false),
        ArrowFieldExt::new("value", ArrowDt::Int64, true),
    ]);
    let entries_field = Arc::new(ArrowFieldExt::new(
        "entries",
        ArrowDt::Struct(kv_fields.clone()),
        false,
    ));
    let kv_struct = StructArray::new(
        kv_fields,
        vec![
            Arc::new(StringArray::from(map_keys)) as ArrayRef,
            Arc::new(Int64Array::from(map_vals)) as ArrayRef,
        ],
        None,
    );
    let attrs_arr = MapArray::new(
        Arc::clone(&entries_field),
        arrow_buffer::OffsetBuffer::new(map_offs_i32.into()),
        kv_struct,
        None,
        false,
    );
    let arrow_schema = Arc::new(ArrowSchemaExt::new(vec![
        ArrowFieldExt::new("id", ArrowDt::Int64, false),
        ArrowFieldExt::new("meta", ArrowDt::Struct(meta_fields), true),
        ArrowFieldExt::new("tags", ArrowDt::List(tags_item_field), true),
        ArrowFieldExt::new("attrs", ArrowDt::Map(entries_field, false), true),
    ]));
    let arrow_batch = RecordBatch::try_new(
        arrow_schema,
        vec![
            Arc::new(Int64Array::from(ids)) as ArrayRef,
            Arc::new(meta_arr) as ArrayRef,
            Arc::new(tags_arr) as ArrayRef,
            Arc::new(attrs_arr) as ArrayRef,
        ],
    )
    .expect("arrow nested batch");

    (vec![stury_batch], arrow_batch)
}

fn build_arrow_complex_10k() -> (ArrowSchema, VectorBatch<'static>) {
    let field = |name: &str, data_type: ArrowType| ArrowField {
        name: name.to_owned(),
        data_type,
        nullable: true,
        dictionary: None,
    };
    let n = 10_000usize;
    let map_entries_field = field(
        "entries",
        ArrowType::Struct(vec![
            field("key", ArrowType::Utf8),
            field("value", ArrowType::Int64),
        ]),
    );
    let schema = ArrowSchema {
        fields: vec![
            field(
                "attrs",
                ArrowType::Map {
                    entries: Box::new(map_entries_field),
                    keys_sorted: false,
                },
            ),
            field(
                "vec3",
                ArrowType::FixedSizeList(Box::new(field("item", ArrowType::Int32)), 3),
            ),
            field(
                "u_dense",
                ArrowType::Union {
                    mode: ArrowUnionMode::Dense,
                    type_ids: vec![1, 5, 9],
                    fields: vec![
                        field("i", ArrowType::Int32),
                        field("s", ArrowType::Utf8),
                        field("f", ArrowType::Float64),
                    ],
                },
            ),
            field(
                "ree_tag",
                ArrowType::RunEndEncoded {
                    run_ends: Box::new(field("run_ends", ArrowType::Int32)),
                    values: Box::new(field("values", ArrowType::Utf8)),
                },
            ),
            field(
                "dec256",
                ArrowType::Decimal256 {
                    precision: 76,
                    scale: 10,
                },
            ),
            field("d64", ArrowType::Date64),
            field("t64", ArrowType::Time64(TimeUnit::Microsecond)),
        ],
        big_endian: false,
    };

    // 0: Map<Utf8, Int64> (1 entry per row)
    let mut map_offs = Vec::with_capacity(n + 1);
    let mut map_keys = Vec::with_capacity(n);
    let mut map_vals = Vec::with_capacity(n);
    map_offs.push(0u32);
    for i in 0..n {
        map_keys.push("k");
        map_vals.push(i as i64 * 7);
        map_offs.push((i + 1) as u32);
    }
    let entry_lt = LogicalType::Struct(Arc::from([
        (Box::from("key"), LogicalType::Utf8),
        (Box::from("value"), LogicalType::Int64),
    ]));
    let c_map = ColumnVector::new(
        LogicalType::List(Box::new(entry_lt.clone())),
        ColumnData::List {
            offsets: map_offs,
            values: Box::new(ColumnVector::new(
                entry_lt,
                ColumnData::Struct {
                    fields: vec![
                        (Box::from("key"), make_utf8_col(&map_keys)),
                        (
                            Box::from("value"),
                            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(map_vals)),
                        ),
                    ],
                    len: n,
                },
            )),
        },
    );

    // 1: FixedSizeList<Int32, 3>
    let mut fsl_offs = Vec::with_capacity(n + 1);
    let mut fsl_vals = Vec::with_capacity(n * 3);
    fsl_offs.push(0u32);
    for i in 0..n {
        fsl_vals.push(i as i32);
        fsl_vals.push(i as i32 + 1);
        fsl_vals.push(i as i32 + 2);
        fsl_offs.push(((i + 1) * 3) as u32);
    }
    let c_fsl = ColumnVector::new(
        LogicalType::List(Box::new(LogicalType::Int32)),
        ColumnData::List {
            offsets: fsl_offs,
            values: Box::new(ColumnVector::new(
                LogicalType::Int32,
                ColumnData::FlatI32(fsl_vals),
            )),
        },
    );

    // 2: Dense Union via VariantColumn
    let u_scalars: Vec<ScalarValue> = (0..n)
        .map(|i| match i % 3 {
            0 => ScalarValue::Int32(i as i32),
            1 => ScalarValue::Utf8(format!("u{i}")),
            _ => ScalarValue::Float64(i as f64 * 0.25),
        })
        .collect();
    let c_union =
        ColumnVector::try_from_scalars(LogicalType::Variant, &u_scalars).expect("union variant");

    // 3: RunEndEncoded<Int32, Utf8> (runs of 50 identical tags)
    const TAGS: &[&str] = &["alpha", "beta", "gamma", "delta"];
    let ree_vals: Vec<&str> = (0..n).map(|i| TAGS[(i / 50) % TAGS.len()]).collect();
    let c_ree = make_utf8_col(&ree_vals);

    // 4: Decimal256(76, 10)
    let dec_vals: Vec<&str> = (0..n)
        .map(|i| match i % 3 {
            0 => "123.4500000000",
            1 => "12345678901234567890123456789012345678901234567890.1234567890",
            _ => "-98765432109876543210987654321098765432109876543210.0000000001",
        })
        .collect();
    let c_dec256 = make_utf8_col(&dec_vals);

    // 5: Date64 (ms since epoch)
    let d64: Vec<i64> = (0..n)
        .map(|i| 1_700_000_000_000i64 + i as i64 * 86_400_000)
        .collect();
    let c_d64 = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(d64));

    // 6: Time64 (microseconds since midnight)
    let t64: Vec<i64> = (0..n)
        .map(|i| (i as i64 * 1_000) % 86_400_000_000)
        .collect();
    let c_t64 = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(t64));

    let batch = VectorBatch::dense(
        vec![c_map, c_fsl, c_union, c_ree, c_dec256, c_d64, c_t64],
        n,
        0,
    );
    (schema, batch)
}

fn hash_sql_rows(rows: &[Vec<ScalarValue>]) -> u64 {
    // Order-independent multiset digest so parallel SQL queries without an outer ORDER BY
    // match single-threaded runs while still detecting any value or row-count difference.
    let mut sum = 0u64;
    let mut xor = 0u64;
    for r in rows {
        let mut rh = 0x517C_C1B7_2722_0A95u64;
        for v in r {
            let vh = match v {
                ScalarValue::Null => 1,
                ScalarValue::Bool(b) => u64::from(*b) + 2,
                ScalarValue::Int64(n) => (*n as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15),
                ScalarValue::UInt64(n) => n.wrapping_mul(0xBF58_476D_1CE4_E5B9),
                ScalarValue::Float64(f) => f.to_bits(),
                ScalarValue::Utf8(s) => {
                    let mut sh = s.len() as u64;
                    for &b in s.as_bytes() {
                        sh = sh.wrapping_mul(0x1000_0000_01B3).wrapping_add(u64::from(b));
                    }
                    sh
                }
                other => format!("{other:?}").len() as u64,
            };
            rh = rh.wrapping_mul(0x9E37_79B9_7F4A_7C15) ^ vh.rotate_left(17);
        }
        rh ^= rh >> 30;
        rh = rh.wrapping_mul(0xBF58_476D_1CE4_E5B9);
        rh ^= rh >> 27;
        sum = sum.wrapping_add(rh);
        xor ^= rh;
    }
    sum ^ xor.rotate_left(31) ^ ((rows.len() as u64).wrapping_mul(0x94D0_49BB_1331_11EB))
}
