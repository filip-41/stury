#![no_main]

use std::sync::Arc;

use libfuzzer_sys::fuzz_target;
use stury::formats::avro::{
    AvroCodec, AvroFileSource, AvroReadOptions, AvroStreamReader, AvroWriteOptions, read_avro_file,
    read_avro_header, write_avro_file,
};
use stury::host::{NeverCancel, OwnedReadAt, ReadAt};
use stury::model::columnar::{ColumnData, ColumnVector, LogicalType, ValidityBitmap, VectorBatch};
use stury_fuzz::{batch_row_count, fuzz_read_at, select_projection_bits};

const MAX_FUZZ_INPUT: usize = 65_536;

fuzz_target!(|data: &[u8]| {
    if data.len() < 2 || data.len() > MAX_FUZZ_INPUT {
        return;
    }
    let mode = data[0];
    let proj_bits = data[1];
    let bytes = &data[2..];

    let opts = AvroReadOptions {
        max_block_bytes: 256 * 1024,
        max_cumulative_bytes: 512 * 1024,
        max_depth: 32,
        max_schema_nodes: 512,
        ..Default::default()
    };

    // 1. Streaming reader over raw bytes.
    if let Ok(mut sr) = AvroStreamReader::try_new(bytes, opts.clone()) {
        let _ = sr.logical_schema();
        while let Ok(Some(_)) = sr.next_batch_with_cancel(&NeverCancel) {}
    }

    // 2. Random-access reader (both slice-backed and non-slice ReadAt).
    let reader = fuzz_read_at(bytes, (mode & 1) != 0);
    if let Ok(meta) = read_avro_header(reader.as_ref(), &opts) {
        let mut proj_opts = opts.clone();
        proj_opts.projection =
            select_projection_bits(meta.schema.columns().len(), proj_bits, false);
        let _ = AvroFileSource::new(Arc::clone(&reader), proj_opts.clone());
        let _ = read_avro_file(Arc::clone(&reader), proj_opts, &NeverCancel);
    }

    // 3. Structured write -> read roundtrip across codecs.
    if (mode & 0x0E) == 0 && bytes.len() >= 8 {
        let codec = match mode >> 4 {
            0..=3 => AvroCodec::Null,
            4..=7 => AvroCodec::Deflate,
            8..=11 => AvroCodec::Snappy,
            _ => AvroCodec::Zstandard,
        };
        let rows = ((bytes[0] as usize) % 24).max(1);
        let mut ints = Vec::with_capacity(rows);
        let mut valid = ValidityBitmap::all_valid(rows);
        for i in 0..rows {
            let b = bytes[i % bytes.len()];
            if b == 0 {
                valid.set_null(i);
            }
            ints.push(i64::from(b as i8) * 31);
        }
        let schema = [LogicalType::Int64];
        let names = ["v"];
        let batch = VectorBatch::dense(
            vec![ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(ints),
                Some(valid),
            )],
            rows,
            0,
        );
        let wopts = AvroWriteOptions {
            codec,
            rows_per_block: 12,
            ..Default::default()
        };
        if let Ok(encoded) = write_avro_file(&names, &schema, &[batch], wopts) {
            let rt_reader: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(encoded));
            let (_meta, batches) =
                read_avro_file(rt_reader, opts, &NeverCancel).expect("Avro roundtrip read");
            assert_eq!(batch_row_count(&batches), rows);
        }
    }
});
