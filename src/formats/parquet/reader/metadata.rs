//! Parquet footer parsing, flat schema resolution, Page Index loading, and coalesced `ReadAt`
//! byte-range fetching.

use alloc::sync::Arc;
use alloc::vec::Vec;

use crate::host::ReadAt;
use crate::model::columnar::{BudgetAccount, TrackedBuf};

use super::super::ParquetError;
use super::super::prune::RowRange;
use super::super::thrift::{
    ColumnChunk, ColumnIndex, ColumnMetaData, CompactReader, FileMetaData, OffsetIndex,
    PageLocation,
};

/// Single-read tail window size for footer parsing (64 KiB).
const FOOTER_TAIL_BYTES: usize = 65_536;
/// Safety ceiling on Parquet Thrift footer size (64 MiB).
const MAX_FOOTER_BYTES: usize = 64 * 1024 * 1024;
/// Maximum byte gap between adjacent page ranges merged into one coalesced `ReadAt` call (64 KiB).
const COALESCE_GAP_BYTES: u64 = 64 * 1024;

#[derive(Debug)]
pub(super) struct FetchedSpan {
    pub(super) start: u64,
    pub(super) data: TrackedBuf,
}

pub(super) struct MorselBytes<'a> {
    pub(super) full: Option<&'a [u8]>,
    pub(super) spans: &'a [FetchedSpan],
}

fn checked_tail<'a>(
    buf: &'a [u8],
    rel: u64,
    min_len: usize,
    err: &'static str,
) -> Result<&'a [u8], ParquetError> {
    let start = usize::try_from(rel).map_err(|_| ParquetError::Corrupt(err))?;
    let end = start
        .checked_add(min_len)
        .ok_or(ParquetError::Corrupt(err))?;
    if end > buf.len() {
        return Err(ParquetError::Corrupt(err));
    }
    Ok(&buf[start..])
}

impl<'a> MorselBytes<'a> {
    pub(super) fn slice_at(&self, offset: u64, min_len: usize) -> Result<&'a [u8], ParquetError> {
        if let Some(full) = self.full {
            return checked_tail(full, offset, min_len, "page slice out of file bounds");
        }
        let idx = self
            .spans
            .partition_point(|s| s.start <= offset)
            .checked_sub(1)
            .ok_or(ParquetError::Corrupt("offset not in fetched spans"))?;
        let span = &self.spans[idx];
        checked_tail(
            span.data.as_slice(),
            offset - span.start,
            min_len,
            "page exceeds fetched span",
        )
    }

    pub(super) fn exact_at(&self, offset: u64, len: usize) -> Result<&'a [u8], ParquetError> {
        Ok(&self.slice_at(offset, len)?[..len])
    }
}

fn parse_footer_len(tail: &[u8], file_len: u64) -> Result<usize, ParquetError> {
    let n = tail.len();
    let len = u32::from_le_bytes(tail[n - 8..n - 4].try_into().unwrap()) as usize;
    if len > MAX_FOOTER_BYTES || (len as u64) + 12 > file_len {
        return Err(ParquetError::Corrupt("invalid Parquet footer length"));
    }
    Ok(len)
}

pub(super) fn read_footer(
    reader: &dyn ReadAt,
    projection: Option<&[usize]>,
    need_stats: bool,
) -> Result<FileMetaData, ParquetError> {
    let file_len = reader.len();
    if file_len < 12 {
        return Err(ParquetError::Corrupt(
            "file shorter than 12-byte Parquet minimum",
        ));
    }
    if let Some(full) = reader.as_slice() {
        if &full[..4] != b"PAR1" || &full[full.len() - 4..] != b"PAR1" {
            return Err(ParquetError::Corrupt("missing PAR1 magic bytes"));
        }
        let footer_len = parse_footer_len(full, file_len)?;
        return CompactReader::new(&full[full.len() - 8 - footer_len..full.len() - 8])
            .read_file_metadata_projected(projection, need_stats);
    }

    let tail_len = file_len.min(FOOTER_TAIL_BYTES as u64) as usize;
    let tail_off = file_len - tail_len as u64;
    let tail = read_exact_vec(reader, tail_off, tail_len)?;
    if &tail[tail_len - 4..] != b"PAR1" {
        return Err(ParquetError::Corrupt("missing trailing PAR1 magic"));
    }
    let mut head = [0u8; 4];
    if tail_off == 0 {
        head.copy_from_slice(&tail[..4]);
    } else {
        reader.read_exact_at(0, &mut head)?;
    }
    if &head != b"PAR1" {
        return Err(ParquetError::Corrupt("missing leading PAR1 magic"));
    }

    let footer_len = parse_footer_len(&tail, file_len)?;
    if footer_len <= tail_len - 8 {
        CompactReader::new(&tail[tail_len - 8 - footer_len..tail_len - 8])
            .read_file_metadata_projected(projection, need_stats)
    } else {
        let full_footer = read_exact_vec(reader, file_len - 8 - footer_len as u64, footer_len)?;
        CompactReader::new(&full_footer).read_file_metadata_projected(projection, need_stats)
    }
}

fn read_exact_vec(reader: &dyn ReadAt, offset: u64, len: usize) -> Result<Vec<u8>, ParquetError> {
    if len > MAX_FOOTER_BYTES {
        return Err(ParquetError::OutOfMemory);
    }
    let mut buf = Vec::new();
    buf.try_reserve_exact(len)
        .map_err(|_| ParquetError::OutOfMemory)?;
    buf.resize(len, 0);
    reader.read_exact_at(offset, &mut buf)?;
    Ok(buf)
}

fn read_thrift_at<T>(
    reader: &dyn ReadAt,
    offset: i64,
    len: i32,
    parse: impl FnOnce(&[u8]) -> Result<T, ParquetError>,
) -> Result<Option<T>, ParquetError> {
    if offset <= 0 || len <= 0 {
        return Ok(None);
    }
    let (off_u64, len_usize) = (offset as u64, len as usize);
    if let Some(full) = reader.as_slice() {
        let start =
            usize::try_from(off_u64).map_err(|_| ParquetError::Corrupt("index offset overflow"))?;
        let end = start
            .checked_add(len_usize)
            .ok_or(ParquetError::Corrupt("index range overflow"))?;
        let slice = full
            .get(start..end)
            .ok_or(ParquetError::Corrupt("index slice out of bounds"))?;
        return parse(slice).map(Some);
    }
    let buf = read_exact_vec(reader, off_u64, len_usize)?;
    parse(&buf).map(Some)
}

fn validate_offset_index(
    oi: &OffsetIndex,
    file_len: u64,
    chunk_bounds: Option<(u64, u64)>,
) -> Result<(), ParquetError> {
    let mut prev_end = 4u64;
    let mut prev_row: Option<u64> = None;
    for loc in &oi.page_locations {
        let off = pos_u64(loc.offset, "negative OffsetIndex page offset")?;
        let sz = u64::try_from(loc.compressed_page_size)
            .ok()
            .filter(|&n| n > 0)
            .ok_or(ParquetError::Corrupt(
                "invalid OffsetIndex compressed_page_size",
            ))?;
        let end = off
            .checked_add(sz)
            .filter(|&e| e <= file_len)
            .ok_or(ParquetError::Corrupt("OffsetIndex page out of file bounds"))?;
        if off < prev_end {
            return Err(ParquetError::Corrupt(
                "OffsetIndex page locations must be monotonic and non-overlapping",
            ));
        }
        if let Some((c_start, c_end)) = chunk_bounds
            && (off < c_start || end > c_end)
        {
            return Err(ParquetError::Corrupt(
                "OffsetIndex page location outside column chunk bounds",
            ));
        }
        let first_row = pos_u64(loc.first_row_index, "negative OffsetIndex first_row_index")?;
        if let Some(pr) = prev_row
            && first_row < pr
        {
            return Err(ParquetError::Corrupt(
                "OffsetIndex first_row_index must be monotonic",
            ));
        }
        prev_end = end;
        prev_row = Some(first_row);
    }
    Ok(())
}

pub(super) fn load_offset_index(
    reader: &dyn ReadAt,
    chunk: &ColumnChunk,
) -> Result<Option<OffsetIndex>, ParquetError> {
    let (Some(off), Some(len)) = (chunk.offset_index_offset, chunk.offset_index_length) else {
        return Ok(None);
    };
    let Some(oi) = read_thrift_at(reader, off, len, |b| {
        CompactReader::new(b).read_offset_index()
    })?
    else {
        return Ok(None);
    };
    let bounds = chunk
        .meta_data
        .as_ref()
        .map(column_chunk_bounds)
        .transpose()?;
    validate_offset_index(&oi, reader.len(), bounds)?;
    Ok(Some(oi))
}

pub(super) fn load_page_indexes(
    reader: &dyn ReadAt,
    chunk: &ColumnChunk,
) -> Result<Option<(ColumnIndex, OffsetIndex)>, ParquetError> {
    let (Some(ci_off), Some(ci_len)) = (chunk.column_index_offset, chunk.column_index_length)
    else {
        return Ok(None);
    };
    let Some(oi) = load_offset_index(reader, chunk)? else {
        return Ok(None);
    };
    let Some(ci) = read_thrift_at(reader, ci_off, ci_len, |b| {
        CompactReader::new(b).read_column_index()
    })?
    else {
        return Ok(None);
    };
    Ok(Some((ci, oi)))
}

pub(super) fn column_chunk_bounds(meta: &ColumnMetaData) -> Result<(u64, u64), ParquetError> {
    let data_off = u64::try_from(meta.data_page_offset)
        .map_err(|_| ParquetError::Corrupt("negative data_page_offset"))?;
    let start = match meta.dictionary_page_offset {
        Some(d) if d > 0 && (d as u64) < data_off => d as u64,
        _ => data_off,
    };
    let sz = u64::try_from(meta.total_compressed_size)
        .map_err(|_| ParquetError::Corrupt("negative total_compressed_size"))?;
    let end = start
        .checked_add(sz)
        .ok_or(ParquetError::Corrupt("column chunk end overflow"))?;
    Ok((start, end))
}

#[inline]
pub(super) fn pos_u64(v: i64, msg: &'static str) -> Result<u64, ParquetError> {
    u64::try_from(v).map_err(|_| ParquetError::Corrupt(msg))
}

pub(super) fn for_each_offset_page(
    oi: &OffsetIndex,
    rg_rows: u64,
    row_ranges: &[RowRange],
    require_zero_start: bool,
    mut f: impl FnMut(&PageLocation, u64, u64) -> Result<(), ParquetError>,
) -> Result<(), ParquetError> {
    let locs = &oi.page_locations;
    if require_zero_start && !locs.is_empty() && locs[0].first_row_index != 0 {
        return Err(ParquetError::Corrupt(
            "OffsetIndex first page must start at row 0",
        ));
    }
    for (p, loc) in locs.iter().enumerate() {
        let p_start = pos_u64(loc.first_row_index, "negative first_row_index")?;
        let p_end = locs.get(p + 1).map_or(Ok(rg_rows), |n| {
            pos_u64(n.first_row_index, "negative first_row_index")
        })?;
        if p_start > p_end || p_end > rg_rows {
            return Err(ParquetError::Corrupt(
                "OffsetIndex page row range out of bounds",
            ));
        }
        if ranges_overlap(row_ranges, p_start, p_end) {
            f(loc, p_start, p_end)?;
        }
    }
    Ok(())
}

pub(super) fn ranges_overlap(ranges: &[RowRange], start: u64, end: u64) -> bool {
    ranges.iter().any(|r| r.start < end && start < r.end)
}

pub(super) fn fetch_coalesced_ranges(
    reader: &dyn ReadAt,
    ranges: &mut [(u64, u64)],
    max_page_bytes: usize,
    budget: &Option<Arc<dyn BudgetAccount>>,
) -> Result<Vec<FetchedSpan>, ParquetError> {
    if ranges.is_empty() {
        return Ok(Vec::new());
    }
    let file_len = reader.len();
    for &(_, e) in ranges.iter() {
        if e > file_len {
            return Err(ParquetError::Corrupt(
                "coalesced fetch range exceeds file length",
            ));
        }
    }
    let max_span = max_page_bytes.max(16 * 1024 * 1024) as u64;

    crate::model::sort_by_cold(ranges, &mut |a, b| a.cmp(b));
    let mut merged: Vec<(u64, u64)> = Vec::new();
    for &(s, e) in ranges.iter() {
        if s >= e {
            continue;
        }
        if let Some(last) = merged.last_mut()
            && s <= last.1.saturating_add(COALESCE_GAP_BYTES)
            && e.max(last.1).saturating_sub(last.0) <= max_span
        {
            last.1 = last.1.max(e);
        } else {
            merged.push((s, e));
        }
    }

    let mut spans = Vec::with_capacity(merged.len());
    for (s, e) in merged {
        let span_u64 = e - s;
        if span_u64 > max_span {
            return Err(ParquetError::OutOfMemory);
        }
        let len = usize::try_from(span_u64).map_err(|_| ParquetError::OutOfMemory)?;
        if let Some(acct) = budget
            && !acct.try_reserve(len)
        {
            return Err(ParquetError::OutOfMemory);
        }
        let res: Result<Vec<u8>, ParquetError> = (|| {
            let mut data = Vec::new();
            data.try_reserve_exact(len)
                .map_err(|_| ParquetError::OutOfMemory)?;
            data.resize(len, 0);
            reader.read_exact_at(s, &mut data)?;
            Ok(data)
        })();
        let data = match res {
            Ok(d) => d,
            Err(err) => {
                if let Some(acct) = budget {
                    acct.release(len);
                }
                return Err(err);
            }
        };
        let tracked = match budget {
            Some(acct) => TrackedBuf::with_budget(data, len, Arc::clone(acct)),
            None => TrackedBuf::new(data),
        };
        spans.push(FetchedSpan {
            start: s,
            data: tracked,
        });
    }
    Ok(spans)
}

#[cfg(test)]
mod tests {
    use alloc::vec;

    use super::*;
    use crate::host::OwnedReadAt;

    #[test]
    fn coalesced_fetch_rejects_range_past_file_end() {
        let reader = OwnedReadAt::from_vec(vec![0u8; 64]);
        let mut ranges = vec![(0u64, 128u64)];
        let err = fetch_coalesced_ranges(&reader, &mut ranges, 1024 * 1024, &None).unwrap_err();
        assert!(matches!(err, ParquetError::Corrupt(_)));
    }
}
