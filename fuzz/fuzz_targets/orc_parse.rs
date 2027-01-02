#![no_main]

use std::sync::Arc;

use libfuzzer_sys::fuzz_target;
use stury::formats::orc::{
    OrcBatchWriter, OrcCodec, OrcSource, OrcWriteOptions, has_orc_magic_and_tail, read_orc_batches,
};
use stury::host::{InlineExecutor, NeverCancel, OwnedReadAt, ReadAt};
use stury::model::columnar::{ColumnData, ColumnVector, LogicalType, ValidityBitmap, VectorBatch};
use stury_fuzz::{batch_row_count, fuzz_read_at, select_projection_bits, write_and_finish_batches};

const MAX_FUZZ_INPUT: usize = 65_536;

fuzz_target!(|data: &[u8]| {
    if data.len() < 2 || data.len() > MAX_FUZZ_INPUT {
        return;
    }
    let mode = data[0];
    let proj_bits = data[1];
    let bytes = &data[2..];

    let _ = has_orc_magic_and_tail(bytes);

    let reader = fuzz_read_at(bytes, (mode & 1) != 0);

    // 1. Raw untrusted ORC parsing.
    if let Ok(src) = OrcSource::new(
        Arc::clone(&reader),
        None,
        stury::formats::orc::OrcReadOptions {
            projection: None,
            predicates: Vec::new(),
            dynamic_filter: None,
            ..Default::default()
        },
    ) {
        let _ = read_orc_batches(&src, &InlineExecutor, &NeverCancel);
        if let Some(proj) = select_projection_bits(src.logical_schema().len(), proj_bits, false) {
            let _ = stury::formats::orc::OrcSource::new(
                Arc::clone(&reader),
                None,
                stury::formats::orc::OrcReadOptions {
                    projection: Some(proj),
                    predicates: Vec::new(),
                    ..Default::default()
                },
            )
            .and_then(|__s| {
                stury::formats::orc::read_orc_batches(&__s, &InlineExecutor, &NeverCancel)
            });
        }
    }

    // 2. Structured write -> read roundtrip across supported codecs.
    if (mode & 0x0E) == 0 && bytes.len() >= 12 {
        let codec = match mode >> 4 {
            0..=3 => OrcCodec::None,
            4..=7 => OrcCodec::Zlib,
            8..=11 => OrcCodec::Snappy,
            12..=13 => OrcCodec::Lz4,
            _ => OrcCodec::Zstd,
        };
        let rows = ((bytes[0] as usize) % 24).max(1);
        let mut ints = Vec::with_capacity(rows);
        let mut floats = Vec::with_capacity(rows);
        let mut bools = Vec::with_capacity(rows);
        let mut valid = ValidityBitmap::all_valid(rows);
        for i in 0..rows {
            let b = bytes[i % bytes.len()];
            if b == 0 {
                valid.set_null(i);
            }
            ints.push(i64::from(b as i8) * 17);
            floats.push(f64::from(b) * 0.25);
            bools.push(b & 1);
        }
        let schema = [LogicalType::Int64, LogicalType::Float64, LogicalType::Bool];
        let names = ["id", "score", "flag"];
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(ints),
                    Some(valid.clone()),
                ),
                ColumnVector::with_validity(
                    LogicalType::Float64,
                    ColumnData::FlatF64(floats),
                    Some(valid.clone()),
                ),
                ColumnVector::with_validity(
                    LogicalType::Bool,
                    ColumnData::FlatBool(bools),
                    Some(valid),
                ),
            ],
            rows,
            0,
        );
        let wopts = OrcWriteOptions {
            codec,
            stripe_rows: 16,
            ..Default::default()
        };
        if let Ok(mut w) = OrcBatchWriter::new(wopts)
            && let Some(out) = write_and_finish_batches(&mut w, &names, &schema, &[&batch])
        {
            let rt_reader: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(out));
            let rt = stury::formats::orc::OrcSource::new(
                rt_reader,
                None,
                stury::formats::orc::OrcReadOptions {
                    projection: None,
                    predicates: Vec::new(),
                    ..Default::default()
                },
            )
            .and_then(|__s| {
                stury::formats::orc::read_orc_batches(&__s, &InlineExecutor, &NeverCancel)
            })
            .expect("ORC roundtrip read must succeed");
            assert_eq!(batch_row_count(&rt), rows);
            if rows > 0 && !rt.is_empty() && !rt[0].columns.is_empty() {
                let _ = rt[0].columns[0].slice_row_scalar(0);
            }
        }
    }
});
