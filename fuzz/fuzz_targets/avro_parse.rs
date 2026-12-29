#![no_main]

use std::sync::Arc;

use libfuzzer_sys::fuzz_target;
use stury::formats::avro::{
    AvroCodec, AvroFileSource, AvroReadOptions, AvroStreamReader, AvroWriteOptions, read_avro_file,
    read_avro_header, write_avro_file,
};
use stury::host::{IoError, NeverCancel, OwnedReadAt, ReadAt};
use stury::model::columnar::{ColumnData, ColumnVector, LogicalType, ValidityBitmap, VectorBatch};

const MAX_FUZZ_INPUT: usize = 65_536;

struct NonSliceReadAt(Vec<u8>);

impl ReadAt for NonSliceReadAt {
    fn len(&self) -> u64 {
        self.0.len() as u64
    }

    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
        let end = start.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
        let slice = self.0.get(start..end).ok_or(IoError::UnexpectedEof)?;
        buf.copy_from_slice(slice);
        Ok(())
    }
}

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
    let reader: Arc<dyn ReadAt> = if (mode & 1) == 0 {
        Arc::new(OwnedReadAt::from_vec(bytes.to_vec()))
    } else {
        Arc::new(NonSliceReadAt(bytes.to_vec()))
    };
    if let Ok(meta) = read_avro_header(reader.as_ref(), &opts) {
        let ncols = meta.schema.columns().len();
        let mut proj_opts = opts.clone();
        if ncols > 0 && (proj_bits & 0x80) != 0 {
            let proj: Vec<usize> = (0..ncols.min(7))
                .filter(|&i| (proj_bits & (1u8 << i)) != 0)
                .collect();
            if !proj.is_empty() {
                proj_opts.projection = Some(proj);
            }
        }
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
            let total: usize = batches.iter().map(VectorBatch::len).sum();
            assert_eq!(total, rows);
        }
    }
});
