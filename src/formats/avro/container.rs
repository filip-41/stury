//! Apache Avro 1.11.1 Object Container File (OCF) header, sync-marker verification, buffered
//! [`ReadAt`] cursor, and codec-dispatched block reader/writer.

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec::Vec;

use crate::host::{ByteRead, ByteWrite, CancelToken, IoError, ReadAt};
use crate::io::checksum::crc32_ieee;
use crate::io::compress::{
    Codec, OutputCodec, compress_block, compress_deflate_raw, decompress_bz2,
    decompress_deflate_raw, decompress_snappy, decompress_stream, decompress_xz,
};
use crate::model::MAX_SCALAR_LEN;
use crate::model::columnar::BudgetAccount;
use crate::model::wire::{write_uleb128, zigzag_decode_64, zigzag_encode_64};

use super::codec::min_encoded_size;
use super::schema::AvroSchema;
use super::{AVRO_MAGIC, AVRO_SYNC_SIZE, AvroCodec, AvroError, AvroReadOptions, ensure};

/// Maximum permitted header metadata entries (guard against metadata-map DoS).
const MAX_HEADER_META_ENTRIES: usize = 4096;
/// Maximum permitted raw OCF header metadata map bytes (`16 MiB`).
const MAX_HEADER_META_BYTES: usize = 16 * 1024 * 1024;
/// Read-ahead buffer size (`64 KiB`) eliminating per-byte `pread` syscalls on block headers.
const READ_AHEAD_BYTES: usize = 64 * 1024;

/// Parsed Apache Avro 1.11.1 OCF container header metadata.
#[derive(Debug, Clone)]
pub struct AvroFileMeta {
    /// Parsed Avro schema (`avro.schema`).
    pub schema: AvroSchema,
    /// Block compression codec (`avro.codec`, defaulting to [`AvroCodec::Null`]).
    pub codec: AvroCodec,
    /// 16-byte random sync marker stored at the end of the header and after every block.
    pub sync_marker: [u8; AVRO_SYNC_SIZE],
    /// All header metadata entries (preserving custom user keys for inspection).
    pub metadata: Vec<(String, Vec<u8>)>,
    /// Byte offset where the first data block begins.
    pub data_offset: u64,
}

/// RAII reservation helper charging temporary Avro buffers to an optional [`BudgetAccount`].
pub(crate) struct BudgetLease {
    acct: Option<Arc<dyn BudgetAccount>>,
    bytes: usize,
}

impl BudgetLease {
    #[inline]
    pub(crate) fn new(acct: Option<&Arc<dyn BudgetAccount>>) -> Self {
        Self {
            acct: acct.map(Arc::clone),
            bytes: 0,
        }
    }

    #[inline]
    pub(crate) fn grow(&mut self, add: usize) -> Result<(), AvroError> {
        if add == 0 {
            return Ok(());
        }
        if let Some(ref a) = self.acct {
            if !a.try_reserve(add) {
                return Err(AvroError::OutOfMemory);
            }
            self.bytes = self.bytes.saturating_add(add);
        }
        Ok(())
    }

    #[inline]
    pub(crate) fn ensure_hwm(&mut self, hwm: &mut usize, need: usize) -> Result<(), AvroError> {
        if need > *hwm {
            self.grow(need - *hwm)?;
            *hwm = need;
        }
        Ok(())
    }
}

impl Drop for BudgetLease {
    fn drop(&mut self) {
        if let Some(ref a) = self.acct
            && self.bytes > 0
        {
            a.release(self.bytes);
        }
    }
}

/// Reads an Avro zigzag `long` from a sequential [`ByteRead`] stream (at most 10 bytes).
fn read_stream_zigzag_i64(r: &mut dyn ByteRead) -> Result<Option<i64>, AvroError> {
    let mut raw = 0u64;
    let mut shift = 0u32;
    let mut first = true;
    loop {
        let mut byte = [0u8; 1];
        let n = r.read(&mut byte)?;
        if n == 0 {
            return if first {
                Ok(None)
            } else {
                Err(AvroError::Corrupt("truncated Avro varint"))
            };
        }
        first = false;
        let b = byte[0];
        if shift == 63 && (b & 0xFE) != 0 {
            return Err(AvroError::Corrupt("Avro varint64 overflow"));
        }
        raw |= u64::from(b & 0x7F) << shift;
        if (b & 0x80) == 0 {
            return Ok(Some(zigzag_decode_64(raw)));
        }
        shift += 7;
        if shift >= 70 {
            return Err(AvroError::Corrupt("Avro varint64 too long"));
        }
    }
}

fn read_stream_exact(r: &mut dyn ByteRead, dst: &mut [u8]) -> Result<(), AvroError> {
    let mut off = 0usize;
    while off < dst.len() {
        let n = r.read(&mut dst[off..])?;
        if n == 0 {
            return Err(AvroError::Corrupt("unexpected EOF in Avro OCF stream"));
        }
        off += n;
    }
    Ok(())
}

/// 64 KiB read-ahead buffered sequential reader over a [`ReadAt`], avoiding per-byte `pread`
/// syscalls while keeping bulk block payload reads direct when larger than the buffer.
pub(crate) struct ReadAtCursor<'a> {
    reader: &'a dyn ReadAt,
    file_pos: u64,
    len: u64,
    buf: Vec<u8>,
    buf_pos: usize,
    buf_end: usize,
}

impl<'a> ReadAtCursor<'a> {
    pub(crate) fn new(reader: &'a dyn ReadAt, start: u64) -> Self {
        Self {
            reader,
            file_pos: start,
            len: reader.len(),
            buf: Vec::new(),
            buf_pos: 0,
            buf_end: 0,
        }
    }

    pub(crate) fn with_state(
        reader: &'a dyn ReadAt,
        file_pos: u64,
        buf: Vec<u8>,
        buf_pos: usize,
        buf_end: usize,
    ) -> Self {
        Self {
            reader,
            file_pos,
            len: reader.len(),
            buf,
            buf_pos,
            buf_end,
        }
    }

    pub(crate) fn into_state(self) -> (Vec<u8>, u64, usize, usize) {
        (self.buf, self.file_pos, self.buf_pos, self.buf_end)
    }

    #[inline]
    pub(crate) const fn position(&self) -> u64 {
        self.file_pos + self.buf_pos as u64
    }

    #[inline]
    pub(crate) const fn remaining(&self) -> u64 {
        self.len.saturating_sub(self.position())
    }

    fn refill(&mut self) -> Result<usize, IoError> {
        let abs = self.position();
        let avail = self.len.saturating_sub(abs);
        if avail == 0 {
            self.file_pos = abs;
            self.buf_pos = 0;
            self.buf_end = 0;
            return Ok(0);
        }
        let want = (avail as usize).min(READ_AHEAD_BYTES);
        if self.buf.len() < want {
            self.buf
                .try_reserve(want - self.buf.len())
                .map_err(|_| IoError::OutOfMemory)?;
            self.buf.resize(want, 0);
        }
        self.reader.read_exact_at(abs, &mut self.buf[..want])?;
        self.file_pos = abs;
        self.buf_pos = 0;
        self.buf_end = want;
        Ok(want)
    }

    #[inline]
    pub(crate) fn read_zigzag_i64_fast(&mut self) -> Result<Option<i64>, AvroError> {
        let mut raw = 0u64;
        let mut shift = 0u32;
        let mut first = true;
        loop {
            if self.buf_pos >= self.buf_end && self.refill()? == 0 {
                return if first {
                    Ok(None)
                } else {
                    Err(AvroError::Corrupt("truncated Avro varint"))
                };
            }
            first = false;
            let b = self.buf[self.buf_pos];
            self.buf_pos += 1;
            if shift == 63 && (b & 0xFE) != 0 {
                return Err(AvroError::Corrupt("Avro varint64 overflow"));
            }
            raw |= u64::from(b & 0x7F) << shift;
            if (b & 0x80) == 0 {
                return Ok(Some(zigzag_decode_64(raw)));
            }
            shift += 7;
            if shift >= 70 {
                return Err(AvroError::Corrupt("Avro varint64 too long"));
            }
        }
    }

    /// Reads `len` bytes directly into `dst`, taking buffered bytes first and issuing at most
    /// ONE `read_exact_at` syscall for the remainder.
    pub(crate) fn read_exact_into(
        &mut self,
        dst: &mut Vec<u8>,
        len: usize,
        lease: &mut BudgetLease,
        hwm: &mut usize,
    ) -> Result<(), AvroError> {
        dst.clear();
        if len == 0 {
            return Ok(());
        }
        if (len as u64) > self.remaining() {
            return Err(AvroError::Corrupt("unexpected EOF in Avro OCF stream"));
        }
        lease.ensure_hwm(hwm, len)?;
        dst.try_reserve(len).map_err(|_| AvroError::OutOfMemory)?;
        let buffered = &self.buf[self.buf_pos..self.buf_end];
        let take_buf = buffered.len().min(len);
        dst.extend_from_slice(&buffered[..take_buf]);
        self.buf_pos += take_buf;
        let rem = len - take_buf;
        if rem > 0 {
            let abs = self.position();
            dst.resize(len, 0);
            self.reader.read_exact_at(abs, &mut dst[take_buf..len])?;
            self.file_pos = abs + rem as u64;
            self.buf_pos = 0;
            self.buf_end = 0;
        }
        Ok(())
    }

    /// Reads exact bytes into a fixed slice, refilling from the 64 KiB read-ahead buffer.
    pub(crate) fn read_exact_slice(&mut self, dst: &mut [u8]) -> Result<(), AvroError> {
        let mut off = 0usize;
        while off < dst.len() {
            let buffered = &self.buf[self.buf_pos..self.buf_end];
            if !buffered.is_empty() {
                let take = buffered.len().min(dst.len() - off);
                dst[off..off + take].copy_from_slice(&buffered[..take]);
                self.buf_pos += take;
                off += take;
            } else if dst.len() - off >= READ_AHEAD_BYTES {
                let abs = self.position();
                let rem = dst.len() - off;
                if (rem as u64) > self.len.saturating_sub(abs) {
                    return Err(AvroError::Corrupt("unexpected EOF in Avro OCF stream"));
                }
                self.reader.read_exact_at(abs, &mut dst[off..])?;
                self.file_pos = abs + rem as u64;
                self.buf_pos = 0;
                self.buf_end = 0;
                return Ok(());
            } else if self.refill()? == 0 {
                return Err(AvroError::Corrupt("unexpected EOF in Avro OCF stream"));
            }
        }
        Ok(())
    }

    /// Skips `len` bytes without issuing any I/O syscall for the skipped payload.
    pub(crate) fn skip_exact(&mut self, len: usize) -> Result<(), AvroError> {
        if (len as u64) > self.remaining() {
            return Err(AvroError::Corrupt("unexpected EOF in Avro OCF stream"));
        }
        let avail_buf = self.buf_end - self.buf_pos;
        if len <= avail_buf {
            self.buf_pos += len;
        } else {
            self.file_pos = self.position() + len as u64;
            self.buf_pos = 0;
            self.buf_end = 0;
        }
        Ok(())
    }
}

impl ByteRead for ReadAtCursor<'_> {
    fn read(&mut self, dst: &mut [u8]) -> Result<usize, IoError> {
        if dst.is_empty() {
            return Ok(0);
        }
        if self.buf_pos < self.buf_end {
            let take = (self.buf_end - self.buf_pos).min(dst.len());
            dst[..take].copy_from_slice(&self.buf[self.buf_pos..self.buf_pos + take]);
            self.buf_pos += take;
            return Ok(take);
        }
        if dst.len() >= READ_AHEAD_BYTES {
            let abs = self.position();
            let avail = self.len.saturating_sub(abs);
            if avail == 0 {
                return Ok(0);
            }
            let want = (dst.len() as u64).min(avail) as usize;
            self.reader.read_exact_at(abs, &mut dst[..want])?;
            self.file_pos = abs + want as u64;
            self.buf_pos = 0;
            self.buf_end = 0;
            return Ok(want);
        }
        let got = self.refill()?;
        if got == 0 {
            return Ok(0);
        }
        let take = got.min(dst.len());
        dst[..take].copy_from_slice(&self.buf[..take]);
        self.buf_pos = take;
        Ok(take)
    }
}

fn read_meta_bytes(
    r: &mut dyn ByteRead,
    meta_cap_left: &mut usize,
    lease: &mut BudgetLease,
    msg: &'static str,
) -> Result<Vec<u8>, AvroError> {
    let len = read_stream_zigzag_i64(r)?
        .ok_or(AvroError::Corrupt("unexpected EOF reading metadata length"))?;
    ensure(len >= 0, msg)?;
    let n = usize::try_from(len).map_err(|_| AvroError::OutOfMemory)?;
    if n > MAX_SCALAR_LEN || n > *meta_cap_left {
        return Err(AvroError::OutOfMemory);
    }
    *meta_cap_left -= n;
    lease.grow(n)?;
    let mut out = Vec::new();
    if n > 0 {
        read_stream_exact_bounded(r, &mut out, n)?;
    }
    Ok(out)
}

struct CountingRead<'a> {
    inner: &'a mut dyn ByteRead,
    count: u64,
}

impl ByteRead for CountingRead<'_> {
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        let n = self.inner.read(buf)?;
        self.count = self.count.saturating_add(n as u64);
        Ok(n)
    }
}

fn read_stream_exact_bounded(
    r: &mut dyn ByteRead,
    dst: &mut Vec<u8>,
    len: usize,
) -> Result<(), AvroError> {
    dst.clear();
    let mut chunk = [0u8; 16 * 1024];
    let mut rem = len;
    while rem > 0 {
        let want = rem.min(chunk.len());
        let n = r.read(&mut chunk[..want])?;
        if n == 0 {
            return Err(AvroError::Corrupt("unexpected EOF in Avro OCF stream"));
        }
        dst.try_reserve(n).map_err(|_| AvroError::OutOfMemory)?;
        dst.extend_from_slice(&chunk[..n]);
        rem -= n;
    }
    Ok(())
}

fn skip_stream_exact(r: &mut dyn ByteRead, len: usize) -> Result<(), AvroError> {
    let mut scratch = [0u8; 16 * 1024];
    let mut rem = len;
    while rem > 0 {
        let want = rem.min(scratch.len());
        let n = r.read(&mut scratch[..want])?;
        if n == 0 {
            return Err(AvroError::Corrupt("unexpected EOF in Avro OCF stream"));
        }
        rem -= n;
    }
    Ok(())
}

/// Parses an Avro 1.11.1 OCF header from a sequential [`ByteRead`].
pub(crate) fn parse_avro_header_stream(
    r: &mut dyn ByteRead,
    opts: &AvroReadOptions,
) -> Result<AvroFileMeta, AvroError> {
    let mut magic = [0u8; 4];
    read_stream_exact(r, &mut magic)?;
    ensure(
        &magic == AVRO_MAGIC,
        "invalid Avro OCF magic (expected Obj\\x01)",
    )?;

    let mut metadata: Vec<(String, Vec<u8>)> = Vec::new();
    let mut meta_cap_left = MAX_HEADER_META_BYTES;
    let mut lease = BudgetLease::new(opts.budget.as_ref());
    loop {
        let raw_count = read_stream_zigzag_i64(r)?
            .ok_or(AvroError::Corrupt("unexpected EOF in Avro header map"))?;
        if raw_count == 0 {
            break;
        }
        let (count, expected_bytes) = if raw_count < 0 {
            let abs = raw_count
                .checked_neg()
                .ok_or(AvroError::Corrupt("negative header map count overflow"))?;
            let block_bytes = read_stream_zigzag_i64(r)?.ok_or(AvroError::Corrupt(
                "unexpected EOF in header map block size",
            ))?;
            ensure(block_bytes >= 0, "negative header map block byte size")?;
            (abs, Some(block_bytes as u64))
        } else {
            (raw_count, None)
        };
        let n_entries = usize::try_from(count).map_err(|_| AvroError::OutOfMemory)?;
        if metadata.len().saturating_add(n_entries) > MAX_HEADER_META_ENTRIES {
            return Err(AvroError::OutOfMemory);
        }
        let mut cr = CountingRead { inner: r, count: 0 };
        for _ in 0..n_entries {
            let key_bytes = read_meta_bytes(
                &mut cr,
                &mut meta_cap_left,
                &mut lease,
                "negative metadata key length",
            )?;
            let key = String::from_utf8(key_bytes)
                .map_err(|_| AvroError::Corrupt("invalid UTF-8 in Avro header metadata key"))?;
            let val = read_meta_bytes(
                &mut cr,
                &mut meta_cap_left,
                &mut lease,
                "negative metadata value length",
            )?;
            metadata.push((key, val));
        }
        if let Some(exp) = expected_bytes {
            ensure(
                cr.count == exp,
                "Avro header map negative-count block byte size mismatch",
            )?;
        }
    }

    let mut sync_marker = [0u8; AVRO_SYNC_SIZE];
    read_stream_exact(r, &mut sync_marker)?;

    let schema_bytes = metadata
        .iter()
        .rev()
        .find(|(k, _)| k == "avro.schema")
        .map(|(_, v)| v.as_slice())
        .ok_or(AvroError::Corrupt("Avro OCF header missing avro.schema"))?;
    let schema_str = core::str::from_utf8(schema_bytes)
        .map_err(|_| AvroError::Corrupt("avro.schema is not valid UTF-8"))?;
    let schema = AvroSchema::parse(schema_str, opts.max_depth, opts.max_schema_nodes)?;

    let codec = match metadata.iter().rev().find(|(k, _)| k == "avro.codec") {
        Some((_, v)) => {
            let name = core::str::from_utf8(v)
                .map_err(|_| AvroError::Corrupt("avro.codec is not valid UTF-8"))?;
            AvroCodec::parse(name).ok_or(AvroError::Unsupported("unsupported avro.codec"))?
        }
        None => AvroCodec::Null,
    };

    Ok(AvroFileMeta {
        schema,
        codec,
        sync_marker,
        metadata,
        data_offset: 0,
    })
}

/// Parses an Avro 1.11.1 OCF header from a [`ReadAt`] reader without reading data blocks.
pub fn read_avro_header(
    reader: &dyn ReadAt,
    opts: &AvroReadOptions,
) -> Result<AvroFileMeta, AvroError> {
    let mut cur = ReadAtCursor::new(reader, 0);
    let mut meta = parse_avro_header_stream(&mut cur, opts)?;
    meta.data_offset = cur.position();
    Ok(meta)
}

/// Reads and decompresses the next OCF data block from `r`, accepting valid 0-row compressed
/// blocks (decompressed with `limit = 0` and CRC-verified) and charging `comp_buf` / `raw_buf`
/// high-water marks through `lease`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn read_next_block(
    r: &mut dyn ByteRead,
    meta: &AvroFileMeta,
    opts: &AvroReadOptions,
    cumulative: &mut usize,
    comp_buf: &mut Vec<u8>,
    comp_hwm: &mut usize,
    out: &mut Vec<u8>,
    raw_hwm: &mut usize,
    lease: &mut BudgetLease,
    cancel: &dyn CancelToken,
) -> Result<Option<usize>, AvroError> {
    if cancel.is_cancelled() {
        return Err(AvroError::Cancelled);
    }
    let Some(raw_count) = read_stream_zigzag_i64(r)? else {
        return Ok(None);
    };
    ensure(raw_count >= 0, "negative Avro block object count")?;
    let count = usize::try_from(raw_count).map_err(|_| AvroError::OutOfMemory)?;
    let raw_bytes = read_stream_zigzag_i64(r)?.ok_or(AvroError::Corrupt(
        "unexpected EOF reading block byte length",
    ))?;
    ensure(raw_bytes >= 0, "negative Avro block byte length")?;
    let comp_len = usize::try_from(raw_bytes).map_err(|_| AvroError::OutOfMemory)?;
    if comp_len > opts.max_block_bytes {
        return Err(AvroError::OutOfMemory);
    }
    let rem_budget = opts.max_cumulative_bytes.saturating_sub(*cumulative);
    let block_limit = if count == 0 {
        0
    } else {
        opts.max_block_bytes.min(rem_budget)
    };
    if count > 0 && block_limit == 0 && comp_len > 0 {
        return Err(AvroError::OutOfMemory);
    }

    lease.ensure_hwm(comp_hwm, comp_len)?;
    read_stream_exact_bounded(r, comp_buf, comp_len)?;

    let mut sync = [0u8; AVRO_SYNC_SIZE];
    read_stream_exact(r, &mut sync)?;
    ensure(
        sync == meta.sync_marker,
        "Avro OCF block sync marker mismatch",
    )?;

    if cancel.is_cancelled() {
        return Err(AvroError::Cancelled);
    }

    if count == 0 && comp_len == 0 {
        out.clear();
        return Ok(Some(0));
    }
    if comp_len == 0 && count > 0 && min_encoded_size(&meta.schema.root, 0, opts.max_depth) > 0 {
        return Err(AvroError::Corrupt(
            "empty Avro block payload with non-empty schema",
        ));
    }
    decompress_avro_block(meta.codec, comp_buf, block_limit, out)?;
    lease.ensure_hwm(raw_hwm, out.len())?;
    if count == 0 {
        ensure(out.is_empty(), "non-empty payload in zero-row Avro block")?;
        return Ok(Some(0));
    }
    *cumulative = cumulative
        .checked_add(out.len())
        .filter(|&total| total <= opts.max_cumulative_bytes)
        .ok_or(AvroError::OutOfMemory)?;
    Ok(Some(count))
}

#[inline]
fn read_slice_zigzag_i64(src: &[u8], pos: &mut usize) -> Result<Option<i64>, AvroError> {
    if *pos >= src.len() {
        return Ok(None);
    }
    let b0 = src[*pos];
    *pos += 1;
    if (b0 & 0x80) == 0 {
        return Ok(Some(zigzag_decode_64(u64::from(b0))));
    }
    let mut raw = u64::from(b0 & 0x7F);
    let mut shift = 7u32;
    loop {
        if *pos >= src.len() {
            return Err(AvroError::Corrupt("truncated Avro varint"));
        }
        let b = src[*pos];
        *pos += 1;
        if shift == 63 && (b & 0xFE) != 0 {
            return Err(AvroError::Corrupt("Avro varint64 overflow"));
        }
        raw |= u64::from(b & 0x7F) << shift;
        if (b & 0x80) == 0 {
            return Ok(Some(zigzag_decode_64(raw)));
        }
        shift += 7;
    }
}

/// Parsed block header/payload outcome from [`read_next_block_from_slice`].
pub(crate) type SliceBlockResult = Option<(usize, Option<(usize, usize)>)>;

/// Zero-copy block header/payload reader when `ReadAt::as_slice()` is available.
/// Returns `Ok(Some((count, Some((payload_start, payload_end)))))` for uncompressed `Null` blocks
/// (avoiding both `comp_buf` and `raw_buf` copies) or `Ok(Some((count, None)))` when decompressed
/// into `out`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn read_next_block_from_slice(
    full: &[u8],
    pos: &mut usize,
    meta: &AvroFileMeta,
    opts: &AvroReadOptions,
    skip_payload: bool,
    cumulative: &mut usize,
    out: &mut Vec<u8>,
    raw_hwm: &mut usize,
    lease: &mut BudgetLease,
    cancel: &dyn CancelToken,
) -> Result<SliceBlockResult, AvroError> {
    if cancel.is_cancelled() {
        return Err(AvroError::Cancelled);
    }
    let Some(raw_count) = read_slice_zigzag_i64(full, pos)? else {
        return Ok(None);
    };
    ensure(raw_count >= 0, "negative Avro block object count")?;
    let count = usize::try_from(raw_count).map_err(|_| AvroError::OutOfMemory)?;
    let raw_bytes = read_slice_zigzag_i64(full, pos)?.ok_or(AvroError::Corrupt(
        "unexpected EOF reading block byte length",
    ))?;
    ensure(raw_bytes >= 0, "negative Avro block byte length")?;
    let comp_len = usize::try_from(raw_bytes).map_err(|_| AvroError::OutOfMemory)?;
    if comp_len > opts.max_block_bytes {
        return Err(AvroError::OutOfMemory);
    }
    let p_start = *pos;
    let p_end = p_start
        .checked_add(comp_len)
        .filter(|&e| e <= full.len())
        .ok_or(AvroError::Corrupt("unexpected EOF in Avro OCF stream"))?;
    let sync_end = p_end
        .checked_add(AVRO_SYNC_SIZE)
        .filter(|&e| e <= full.len())
        .ok_or(AvroError::Corrupt("unexpected EOF in Avro OCF stream"))?;
    ensure(
        &full[p_end..sync_end] == meta.sync_marker.as_slice(),
        "Avro OCF block sync marker mismatch",
    )?;
    *pos = sync_end;

    if skip_payload {
        if comp_len == 0 && count > 0 && min_encoded_size(&meta.schema.root, 0, opts.max_depth) > 0
        {
            return Err(AvroError::Corrupt(
                "empty Avro block payload with non-empty schema",
            ));
        }
        return Ok(Some((count, None)));
    }

    let rem_budget = opts.max_cumulative_bytes.saturating_sub(*cumulative);
    let block_limit = if count == 0 {
        0
    } else {
        opts.max_block_bytes.min(rem_budget)
    };
    if count > 0 && block_limit == 0 && comp_len > 0 {
        return Err(AvroError::OutOfMemory);
    }
    if cancel.is_cancelled() {
        return Err(AvroError::Cancelled);
    }
    if count == 0 && comp_len == 0 {
        out.clear();
        return Ok(Some((0, None)));
    }
    if comp_len == 0 && count > 0 && min_encoded_size(&meta.schema.root, 0, opts.max_depth) > 0 {
        return Err(AvroError::Corrupt(
            "empty Avro block payload with non-empty schema",
        ));
    }
    if meta.codec == AvroCodec::Null {
        if comp_len > block_limit {
            return Err(AvroError::OutOfMemory);
        }
        *cumulative = cumulative
            .checked_add(comp_len)
            .filter(|&total| total <= opts.max_cumulative_bytes)
            .ok_or(AvroError::OutOfMemory)?;
        return Ok(Some((count, Some((p_start, p_end)))));
    }
    decompress_avro_block(meta.codec, &full[p_start..p_end], block_limit, out)?;
    lease.ensure_hwm(raw_hwm, out.len())?;
    if count == 0 {
        ensure(out.is_empty(), "non-empty payload in zero-row Avro block")?;
        return Ok(Some((0, None)));
    }
    *cumulative = cumulative
        .checked_add(out.len())
        .filter(|&total| total <= opts.max_cumulative_bytes)
        .ok_or(AvroError::OutOfMemory)?;
    Ok(Some((count, None)))
}

/// Fast-path block reader over a buffered [`ReadAtCursor`] issuing one `read_exact_at` per block
/// payload and charging `comp_buf` / `raw_buf` high-water marks through `lease`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn read_next_block_from_cursor(
    cur: &mut ReadAtCursor<'_>,
    meta: &AvroFileMeta,
    opts: &AvroReadOptions,
    cumulative: &mut usize,
    comp_buf: &mut Vec<u8>,
    comp_hwm: &mut usize,
    out: &mut Vec<u8>,
    raw_hwm: &mut usize,
    lease: &mut BudgetLease,
    cancel: &dyn CancelToken,
) -> Result<Option<usize>, AvroError> {
    if cancel.is_cancelled() {
        return Err(AvroError::Cancelled);
    }
    let Some(raw_count) = cur.read_zigzag_i64_fast()? else {
        return Ok(None);
    };
    ensure(raw_count >= 0, "negative Avro block object count")?;
    let count = usize::try_from(raw_count).map_err(|_| AvroError::OutOfMemory)?;
    let raw_bytes = cur.read_zigzag_i64_fast()?.ok_or(AvroError::Corrupt(
        "unexpected EOF reading block byte length",
    ))?;
    ensure(raw_bytes >= 0, "negative Avro block byte length")?;
    let comp_len = usize::try_from(raw_bytes).map_err(|_| AvroError::OutOfMemory)?;
    if comp_len > opts.max_block_bytes {
        return Err(AvroError::OutOfMemory);
    }
    let rem_budget = opts.max_cumulative_bytes.saturating_sub(*cumulative);
    let block_limit = if count == 0 {
        0
    } else {
        opts.max_block_bytes.min(rem_budget)
    };
    if count > 0 && block_limit == 0 && comp_len > 0 {
        return Err(AvroError::OutOfMemory);
    }

    cur.read_exact_into(comp_buf, comp_len, lease, comp_hwm)?;
    let mut sync = [0u8; AVRO_SYNC_SIZE];
    cur.read_exact_slice(&mut sync)?;
    ensure(
        sync == meta.sync_marker,
        "Avro OCF block sync marker mismatch",
    )?;

    if cancel.is_cancelled() {
        return Err(AvroError::Cancelled);
    }

    if count == 0 && comp_len == 0 {
        out.clear();
        return Ok(Some(0));
    }
    if comp_len == 0 && count > 0 && min_encoded_size(&meta.schema.root, 0, opts.max_depth) > 0 {
        return Err(AvroError::Corrupt(
            "empty Avro block payload with non-empty schema",
        ));
    }
    decompress_avro_block(meta.codec, comp_buf, block_limit, out)?;
    lease.ensure_hwm(raw_hwm, out.len())?;
    if count == 0 {
        ensure(out.is_empty(), "non-empty payload in zero-row Avro block")?;
        return Ok(Some(0));
    }
    *cumulative = cumulative
        .checked_add(out.len())
        .filter(|&total| total <= opts.max_cumulative_bytes)
        .ok_or(AvroError::OutOfMemory)?;
    Ok(Some(count))
}

/// Scans the next OCF block header, skips its compressed payload without decompressing, and
/// verifies the trailing 16-byte sync marker (fast path for `inspect` and `COUNT(*)`).
pub(crate) fn skip_and_verify_next_block(
    r: &mut dyn ByteRead,
    meta: &AvroFileMeta,
    opts: &AvroReadOptions,
    cancel: &dyn CancelToken,
) -> Result<Option<usize>, AvroError> {
    if cancel.is_cancelled() {
        return Err(AvroError::Cancelled);
    }
    let Some(raw_count) = read_stream_zigzag_i64(r)? else {
        return Ok(None);
    };
    ensure(raw_count >= 0, "negative Avro block object count")?;
    let count = usize::try_from(raw_count).map_err(|_| AvroError::OutOfMemory)?;
    let raw_bytes = read_stream_zigzag_i64(r)?.ok_or(AvroError::Corrupt(
        "unexpected EOF reading block byte length",
    ))?;
    ensure(raw_bytes >= 0, "negative Avro block byte length")?;
    let comp_len = usize::try_from(raw_bytes).map_err(|_| AvroError::OutOfMemory)?;
    if comp_len > opts.max_block_bytes {
        return Err(AvroError::OutOfMemory);
    }
    if comp_len == 0 && count > 0 && min_encoded_size(&meta.schema.root, 0, opts.max_depth) > 0 {
        return Err(AvroError::Corrupt(
            "empty Avro block payload with non-empty schema",
        ));
    }
    skip_stream_exact(r, comp_len)?;
    let mut sync = [0u8; AVRO_SYNC_SIZE];
    read_stream_exact(r, &mut sync)?;
    ensure(
        sync == meta.sync_marker,
        "Avro OCF block sync marker mismatch",
    )?;
    Ok(Some(count))
}

/// Buffered `ReadAtCursor` fast-skip for `proj.is_empty()` (`COUNT(*)`) queries.
pub(crate) fn skip_and_verify_next_block_cursor(
    cur: &mut ReadAtCursor<'_>,
    meta: &AvroFileMeta,
    opts: &AvroReadOptions,
    cancel: &dyn CancelToken,
) -> Result<Option<usize>, AvroError> {
    if cancel.is_cancelled() {
        return Err(AvroError::Cancelled);
    }
    let Some(raw_count) = cur.read_zigzag_i64_fast()? else {
        return Ok(None);
    };
    ensure(raw_count >= 0, "negative Avro block object count")?;
    let count = usize::try_from(raw_count).map_err(|_| AvroError::OutOfMemory)?;
    let raw_bytes = cur.read_zigzag_i64_fast()?.ok_or(AvroError::Corrupt(
        "unexpected EOF reading block byte length",
    ))?;
    ensure(raw_bytes >= 0, "negative Avro block byte length")?;
    let comp_len = usize::try_from(raw_bytes).map_err(|_| AvroError::OutOfMemory)?;
    if comp_len > opts.max_block_bytes {
        return Err(AvroError::OutOfMemory);
    }
    if comp_len == 0 && count > 0 && min_encoded_size(&meta.schema.root, 0, opts.max_depth) > 0 {
        return Err(AvroError::Corrupt(
            "empty Avro block payload with non-empty schema",
        ));
    }
    cur.skip_exact(comp_len)?;
    let mut sync = [0u8; AVRO_SYNC_SIZE];
    cur.read_exact_slice(&mut sync)?;
    ensure(
        sync == meta.sync_marker,
        "Avro OCF block sync marker mismatch",
    )?;
    Ok(Some(count))
}

fn decompress_avro_block(
    codec: AvroCodec,
    comp: &[u8],
    limit: usize,
    out: &mut Vec<u8>,
) -> Result<(), AvroError> {
    out.clear();
    match codec {
        AvroCodec::Null => {
            if comp.len() > limit {
                return Err(AvroError::OutOfMemory);
            }
            out.try_reserve(comp.len())
                .map_err(|_| AvroError::OutOfMemory)?;
            out.extend_from_slice(comp);
            Ok(())
        }
        AvroCodec::Deflate => {
            if comp.is_empty() {
                return Err(AvroError::Corrupt("empty Avro deflate block payload"));
            }
            decompress_deflate_raw(comp, out, limit)?;
            Ok(())
        }
        AvroCodec::Snappy => {
            if comp.len() < 4 {
                return Err(AvroError::Corrupt(
                    "Avro snappy block shorter than 4-byte CRC-32 trailer",
                ));
            }
            let (payload, crc_bytes) = comp.split_at(comp.len() - 4);
            let expected_crc =
                u32::from_be_bytes([crc_bytes[0], crc_bytes[1], crc_bytes[2], crc_bytes[3]]);
            decompress_snappy(payload, out, limit)?;
            let actual_crc = crc32_ieee(out);
            ensure(
                actual_crc == expected_crc,
                "Avro snappy block CRC-32 checksum mismatch",
            )?;
            Ok(())
        }
        AvroCodec::Zstandard => {
            if comp.is_empty() {
                return Err(AvroError::Corrupt("empty Avro zstandard block payload"));
            }
            decompress_stream(OutputCodec::Zstd, comp, out, limit)?;
            Ok(())
        }
        AvroCodec::Bzip2 => {
            if comp.is_empty() {
                return Err(AvroError::Corrupt("empty Avro bzip2 block payload"));
            }
            decompress_bz2(comp, out, limit)?;
            Ok(())
        }
        AvroCodec::Xz => {
            if comp.is_empty() {
                return Err(AvroError::Corrupt("empty Avro xz block payload"));
            }
            decompress_xz(comp, out, limit)?;
            Ok(())
        }
    }
}

/// Compresses an uncompressed Avro datum block using `codec`.
pub(crate) fn compress_avro_block(
    codec: AvroCodec,
    raw: &[u8],
    out: &mut Vec<u8>,
) -> Result<(), AvroError> {
    out.clear();
    match codec {
        AvroCodec::Null => {
            out.try_reserve(raw.len())
                .map_err(|_| AvroError::OutOfMemory)?;
            out.extend_from_slice(raw);
            Ok(())
        }
        AvroCodec::Deflate => {
            compress_deflate_raw(raw, 6, out)?;
            Ok(())
        }
        AvroCodec::Snappy => {
            compress_block(Codec::Snappy, raw, out)?;
            let crc = crc32_ieee(raw);
            out.extend_from_slice(&crc.to_be_bytes());
            Ok(())
        }
        AvroCodec::Zstandard => {
            #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
            {
                crate::io::compress::append_zstd_level(raw, 3, out)?;
                Ok(())
            }
            #[cfg(all(
                feature = "io-zstd",
                not(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))
            ))]
            {
                crate::io::compress::compress_zstd_pure_rust(raw, out);
                Ok(())
            }
            #[cfg(not(feature = "io-zstd"))]
            {
                let _ = raw;
                Err(AvroError::Unsupported(
                    "Avro zstandard codec requires the `io-zstd` feature",
                ))
            }
        }
        AvroCodec::Bzip2 | AvroCodec::Xz => Err(AvroError::Unsupported(
            "Avro writer supports null, deflate, snappy, and zstandard codecs",
        )),
    }
}

/// Writes an Avro OCF file header (`Obj\x01`, metadata map, 16-byte sync marker).
pub(crate) fn write_avro_header(
    schema_json: &str,
    codec: AvroCodec,
    sync_marker: &[u8; AVRO_SYNC_SIZE],
    out: &mut dyn ByteWrite,
) -> Result<u64, AvroError> {
    let mut buf = Vec::with_capacity(schema_json.len() + 64);
    buf.extend_from_slice(AVRO_MAGIC);
    // 2 entries: avro.schema + avro.codec
    super::codec::write_zigzag_i64(2, &mut buf);
    super::codec::write_bytes(b"avro.schema", &mut buf);
    super::codec::write_bytes(schema_json.as_bytes(), &mut buf);
    super::codec::write_bytes(b"avro.codec", &mut buf);
    super::codec::write_bytes(codec.as_str().as_bytes(), &mut buf);
    // Map terminator
    buf.push(0);
    buf.extend_from_slice(sync_marker);
    out.write_all(&buf)?;
    Ok(buf.len() as u64)
}

/// Writes a single Avro OCF data block (count, compressed len, payload, sync marker).
pub(crate) fn write_avro_block(
    codec: AvroCodec,
    object_count: usize,
    raw_payload: &[u8],
    sync_marker: &[u8; AVRO_SYNC_SIZE],
    comp_buf: &mut Vec<u8>,
    out: &mut dyn ByteWrite,
) -> Result<u64, AvroError> {
    if object_count == 0 {
        return Ok(0);
    }
    compress_avro_block(codec, raw_payload, comp_buf)?;
    let mut hdr = Vec::with_capacity(20);
    write_uleb128(&mut hdr, zigzag_encode_64(object_count as i64));
    write_uleb128(&mut hdr, zigzag_encode_64(comp_buf.len() as i64));
    out.write_all(&hdr)?;
    out.write_all(comp_buf)?;
    out.write_all(sync_marker)?;
    Ok((hdr.len() + comp_buf.len() + AVRO_SYNC_SIZE) as u64)
}
