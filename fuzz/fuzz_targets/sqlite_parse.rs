#![no_main]

use std::sync::Arc;

use libfuzzer_sys::fuzz_target;
use stury::formats::sqlite::{SqliteReader, read_sqlite_batches, read_sqlite_batches_projected};
use stury::host::{InlineExecutor, IoError, NeverCancel, OwnedReadAt, ReadAt};

const MAX_FUZZ_INPUT: usize = 65_536;
const MAX_SCAN_ROWS: usize = 256;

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

    // Alternate between zero-copy OwnedReadAt and a non-slice ReadAt implementation so both
    // page-borrow and copy paths are exercised.
    if (mode & 1) == 0 {
        let reader = OwnedReadAt::from_vec(bytes.to_vec());
        if let Ok(db) = SqliteReader::open(reader) {
            let _ = db.validate(&NeverCancel);
            let _ = db.indexes();
            if let Some(table) = db.tables().iter().find(|t| !t.is_virtual) {
                let _ = db.scan_table(table, None, Some(MAX_SCAN_ROWS), &NeverCancel, |_| Ok(true));
                let proj = select_projection(table.columns.len(), proj_bits);
                let _ = db.read_table_batches_projected(
                    table,
                    proj.as_deref(),
                    &InlineExecutor,
                    &NeverCancel,
                );
            }
        }
    } else {
        let reader: Arc<dyn ReadAt> = Arc::new(NonSliceReadAt(bytes.to_vec()));
        if let Ok(db) = SqliteReader::open(Arc::clone(&reader)) {
            let _ = db.validate(&NeverCancel);
            if db.resolve_table(None).is_ok() {
                let _ = read_sqlite_batches_projected(
                    Arc::clone(&reader),
                    None,
                    select_projection(
                        db.resolve_table(None).map_or(0, |t| t.columns.len()),
                        proj_bits,
                    )
                    .as_deref(),
                    &InlineExecutor,
                    &NeverCancel,
                );
                let _ = read_sqlite_batches(Arc::clone(&reader), None, &NeverCancel);
            }
        }
    }
});

fn select_projection(col_count: usize, bits: u8) -> Option<Vec<usize>> {
    if col_count == 0 || (bits & 0x80) == 0 {
        return None;
    }
    let mut proj = Vec::new();
    for i in 0..col_count.min(7) {
        if (bits & (1u8 << i)) != 0 {
            proj.push(i);
        }
    }
    if proj.is_empty() {
        proj.push(0);
    }
    Some(proj)
}
