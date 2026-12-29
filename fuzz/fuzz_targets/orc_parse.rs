#![no_main]

use std::sync::Arc;

use libfuzzer_sys::fuzz_target;
use stury::formats::orc::{
    OrcBatchWriter, OrcCodec, OrcSource, OrcWriteOptions, has_orc_magic_and_tail, read_orc_batches,
    read_orc_source_batches,
};
use stury::host::{InlineExecutor, IoError, NeverCancel, OwnedReadAt, ReadAt};
use stury::model::columnar::{ColumnData, ColumnVector, LogicalType, ValidityBitmap, VectorBatch};
use stury::model::write::FormatBatchWriter;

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

    let _ = has_orc_magic_and_tail(bytes);

    let reader: Arc<dyn ReadAt> = if (mode & 1) == 0 {
        Arc::new(OwnedReadAt::from_vec(bytes.to_vec()))
    } else {
        Arc::new(NonSliceReadAt(bytes.to_vec()))
    };

    // 1. Raw untrusted ORC parsing.
    if let Ok(src) = OrcSource::new(Arc::clone(&reader), None, Vec::new(), None) {
        let _ = read_orc_source_batches(&src, &InlineExecutor, &NeverCancel);
        let ncols = src.logical_schema().len();
        if ncols > 0 && (proj_bits & 0x80) != 0 {
            let proj: Vec<usize> = (0..ncols.min(7))
                .filter(|&i| (proj_bits & (1u8 << i)) != 0)
                .collect();
            if !proj.is_empty() {
                let _ = read_orc_batches(
                    Arc::clone(&reader),
                    Some(proj),
                    Vec::new(),
                    &InlineExecutor,
                    &NeverCancel,
                );
            }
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
        let mut out = Vec::new();
        let wopts = OrcWriteOptions {
            codec,
            stripe_rows: 16,
            ..Default::default()
        };
        if let Ok(mut w) = OrcBatchWriter::with_options(wopts)
            && w.begin(&names, &schema, &mut out).is_ok()
            && w.write_batch(&batch, &mut out).is_ok()
            && w.finish(&mut out).is_ok()
        {
            let rt_reader: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(out));
            let rt = read_orc_batches(rt_reader, None, Vec::new(), &InlineExecutor, &NeverCancel)
                .expect("ORC roundtrip read must succeed");
            let total: usize = rt.iter().map(VectorBatch::len).sum();
            assert_eq!(total, rows);
            if rows > 0 && !rt.is_empty() && !rt[0].columns.is_empty() {
                let _ = rt[0].columns[0].slice_row_scalar(0);
            }
        }
    }
});
