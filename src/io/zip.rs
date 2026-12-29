//! Streaming ZIP & ZIP64 archive reader and writer (`no_std + alloc`, `#![forbid(unsafe_code)]`).
//!
//! Supports `STORED (0)` and `DEFLATE (8)` (via `zlib-rs` on native targets and `miniz_oxide` on
//! WebAssembly / Miri), verifies CRC-32 via [`crate::io::checksum`], enforces cumulative
//! decompression-bomb budgets and zip-slip path validation, and supports verbatim raw-entry
//! passthrough for surgical archive writeback.

#![forbid(unsafe_code)]
#![cfg_attr(not(feature = "fmt-sheet"), allow(dead_code))]

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::string::{String, ToString};
use alloc::vec;
use alloc::vec::Vec;
use core::cell::Cell;
use core::fmt;
use core::ops::ControlFlow;

use crate::host::{ByteWrite, IoError};
use crate::io::checksum::Crc32;
pub use crate::io::checksum::crc32_ieee;
use crate::io::compress::{CompressError, compress_deflate_raw};

const SIG_LFH: u32 = 0x0403_4B50;
const SIG_DATA_DESC: u32 = 0x0807_4B50;
const SIG_CDFH: u32 = 0x0201_4B50;
const SIG_EOCD: u32 = 0x0605_4B50;
const SIG_EOCD64: u32 = 0x0606_4B50;
const SIG_LOC64: u32 = 0x0706_4B50;
const EXTRA_ZIP64: u16 = 0x0001;
const FLAG_ENCRYPTED: u16 = 1 << 0;
const FLAG_DATA_DESC: u16 = 1 << 3;
const FLAG_UTF8: u16 = 1 << 11;
const OLE2_MAGIC: [u8; 8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];

/// Compression method `STORED` (uncompressed).
pub const METHOD_STORE: u16 = 0;
/// Compression method `DEFLATE` (RFC 1951 raw deflate).
pub const METHOD_DEFLATE: u16 = 8;

/// Error returned while reading or writing a ZIP / ZIP64 archive.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub(crate) enum ZipError {
    /// Malformed, truncated, checksum-failing, overlapping, or zip-slip archive.
    Invalid(&'static str),
    /// Entry count or cumulative decompression-bomb budget exceeded.
    LimitExceeded(&'static str),
    /// Valid ZIP feature outside the supported subset (e.g. encrypted or multi-disk archives).
    Unsupported(&'static str),
    /// Heap allocation failed.
    OutOfMemory,
    /// Underlying [`ByteWrite`] I/O failure during streaming archive writes.
    Io(IoError),
}

impl fmt::Display for ZipError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Invalid(m) => write!(f, "invalid ZIP archive: {m}"),
            Self::LimitExceeded(m) => write!(f, "ZIP safety limit exceeded: {m}"),
            Self::Unsupported(m) => write!(f, "unsupported ZIP feature: {m}"),
            Self::OutOfMemory => f.write_str("ZIP allocation failed"),
            Self::Io(e) => write!(f, "ZIP I/O error: {e}"),
        }
    }
}

impl From<IoError> for ZipError {
    #[inline]
    fn from(err: IoError) -> Self {
        match err {
            IoError::OutOfMemory => Self::OutOfMemory,
            other => Self::Io(other),
        }
    }
}

impl core::error::Error for ZipError {}

/// Safety limits enforced when opening and reading a [`ZipArchive`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ZipLimits {
    /// Cumulative maximum uncompressed bytes allowed across all read entries.
    pub max_uncompressed_bytes: usize,
    /// Maximum number of entries allowed in the archive.
    pub max_entries: usize,
}

impl Default for ZipLimits {
    fn default() -> Self {
        Self {
            max_uncompressed_bytes: 256 * 1024 * 1024,
            max_entries: 4096,
        }
    }
}

/// Metadata and raw compressed payload span of one validated ZIP archive member.
#[derive(Debug, Clone, Default)]
pub struct ZipEntry {
    /// Validated UTF-8 archive entry name (relative, forward-slash separated).
    pub name: String,
    /// Version made by (Central Directory).
    pub version_made_by: u16,
    /// Version needed to extract.
    pub version_needed: u16,
    /// General purpose bit flags.
    pub flags: u16,
    /// Compression method (`0` = STORED, `8` = DEFLATE).
    pub method: u16,
    /// MS-DOS modification time.
    pub mod_time: u16,
    /// MS-DOS modification date.
    pub mod_date: u16,
    /// IEEE 802.3 CRC-32 of uncompressed payload.
    pub crc32: u32,
    /// Internal file attributes.
    pub internal_attrs: u16,
    /// External file attributes.
    pub external_attrs: u32,
    /// Compressed byte size.
    pub comp_size: u64,
    /// Declared uncompressed byte size.
    pub uncomp_size: u64,
    /// Byte offset of the Local File Header in the source archive.
    pub(crate) local_offset: u64,
    /// Byte offset of compressed payload start in the source archive.
    pub(crate) data_offset: u64,
    /// Exclusive byte offset of compressed payload end in the source archive.
    pub(crate) data_end: u64,
    /// Preserved non-ZIP64 extra field bytes from Local File Header.
    pub lfh_extra: Vec<u8>,
    /// Preserved non-ZIP64 extra field bytes from Central Directory header.
    pub cd_extra: Vec<u8>,
}

/// Outcome of streaming a ZIP entry via [`ZipArchive::stream_entry_with_carry`].
pub(crate) enum StreamOutcome {
    /// Entry was fully streamed, size-checked, and CRC-32 verified.
    Completed,
    /// Callback requested early stop or carry buffer reached its cap; contains already inflated
    /// bytes when the backend decoded the full entry upfront.
    Aborted(Option<Vec<u8>>),
}

/// Validated zero-copy ZIP / ZIP64 archive reader with cumulative decompression-bomb accounting.
pub struct ZipArchive<'a> {
    src: &'a [u8],
    entries: Vec<ZipEntry>,
    max_uncompressed_bytes: usize,
    cumulative_inflated: Cell<usize>,
}

impl<'a> ZipArchive<'a> {
    /// Opens and validates a ZIP or ZIP64 archive in `src` under `limits`.
    pub(crate) fn open(src: &'a [u8], limits: ZipLimits) -> Result<Self, ZipError> {
        if src.starts_with(&OLE2_MAGIC) {
            return Err(ZipError::Unsupported(
                "encrypted OOXML or legacy binary OLE2 (.xls) file is not supported",
            ));
        }
        if src.len() < 22 {
            return Err(ZipError::Invalid("archive shorter than EOCD record"));
        }
        let (entries_total, cd_size, cd_offset) = locate_central_directory(src)?;
        if entries_total > limits.max_entries as u64 {
            return Err(ZipError::LimitExceeded(
                "ZIP entry count exceeds max_entries limit",
            ));
        }
        let cd_off = to_usize(cd_offset, "CD offset overflow")?;
        let cd_end = bound(
            cd_off,
            to_usize(cd_size, "CD size overflow")?,
            src.len(),
            "CD OOB",
        )?;
        let count = entries_total as usize;
        let mut entries = Vec::new();
        entries
            .try_reserve(count.min(256))
            .map_err(|_| ZipError::OutOfMemory)?;
        let (mut seen_names, mut spans, mut pos) = (BTreeSet::new(), BTreeMap::new(), cd_off);
        for _ in 0..count {
            if cd_end - pos < 46 || rd_u32(src, pos) != SIG_CDFH {
                return Err(ZipError::Invalid("corrupt central directory header"));
            }
            let (version_made_by, version_needed, flags, method) = (
                rd_u16(src, pos + 4),
                rd_u16(src, pos + 6),
                rd_u16(src, pos + 8),
                rd_u16(src, pos + 10),
            );
            let (crc32, mut comp_size, mut uncomp_size) = (
                rd_u32(src, pos + 16),
                u64::from(rd_u32(src, pos + 20)),
                u64::from(rd_u32(src, pos + 24)),
            );
            let (name_len, extra_len, comment_len) = (
                usize::from(rd_u16(src, pos + 28)),
                usize::from(rd_u16(src, pos + 30)),
                usize::from(rd_u16(src, pos + 32)),
            );
            let (mut disk_start, internal_attrs, external_attrs, mut local_offset) = (
                u32::from(rd_u16(src, pos + 34)),
                rd_u16(src, pos + 36),
                rd_u32(src, pos + 38),
                u64::from(rd_u32(src, pos + 42)),
            );
            let name_start = pos + 46;
            if name_len + extra_len + comment_len > cd_end - name_start {
                return Err(ZipError::Invalid("CD entry out of bounds"));
            }
            let (extra_start, comment_start) =
                (name_start + name_len, name_start + name_len + extra_len);
            let name = core::str::from_utf8(&src[name_start..extra_start])
                .map_err(|_| ZipError::Invalid("ZIP entry name is not valid UTF-8"))?;
            validate_zip_entry_path(name)?;
            if matches!(version_made_by >> 8, 3 | 19) {
                let ftype = (external_attrs >> 16) & 0o170000;
                if !matches!(ftype, 0 | 0o100000 | 0o040000) {
                    return Err(ZipError::Invalid("unsupported Unix special ZIP entry mode"));
                }
            }
            if (flags & FLAG_ENCRYPTED) != 0 {
                return Err(ZipError::Unsupported("encrypted ZIP entries unsupported"));
            }
            let cd_extra_raw = &src[extra_start..comment_start];
            if [uncomp_size, comp_size, local_offset].contains(&0xFFFF_FFFF) || disk_start == 0xFFFF
            {
                parse_cd_zip64_extra(
                    cd_extra_raw,
                    &mut uncomp_size,
                    &mut comp_size,
                    &mut local_offset,
                    &mut disk_start,
                )?;
            }
            if disk_start != 0 {
                return Err(ZipError::Unsupported("multi-disk ZIP archives unsupported"));
            }
            if name.ends_with('/')
                && (uncomp_size != 0 || (method == METHOD_STORE && comp_size != 0))
            {
                return Err(ZipError::Invalid("directory ZIP entry must be empty"));
            }
            let lfh_off = to_usize(local_offset, "LFH offset overflow")?;
            let lfh_hdr_end = bound(lfh_off, 30, cd_off, "invalid LFH")?;
            if rd_u32(src, lfh_off) != SIG_LFH {
                return Err(ZipError::Invalid("invalid local file header signature"));
            }
            let lfh_extra_start = bound(
                lfh_hdr_end,
                usize::from(rd_u16(src, lfh_off + 26)),
                cd_off,
                "LFH OOB",
            )?;
            let data_off = bound(
                lfh_extra_start,
                usize::from(rd_u16(src, lfh_off + 28)),
                cd_off,
                "LFH OOB",
            )?;
            let data_end = bound(
                data_off,
                to_usize(comp_size, "comp_size overflow")?,
                cd_off,
                "entry OOB",
            )?;
            let data_end_u64 = data_end as u64;
            if spans
                .range(..=local_offset)
                .next_back()
                .is_some_and(|(_, &prev_end)| prev_end > local_offset)
                || spans
                    .range(local_offset..)
                    .next()
                    .is_some_and(|(&next_start, _)| data_end_u64 > next_start)
            {
                return Err(ZipError::Invalid("overlapping ZIP entries detected"));
            }
            let lfh_flags = rd_u16(src, lfh_off + 6);
            if (lfh_flags & FLAG_ENCRYPTED) != 0 {
                return Err(ZipError::Unsupported("encrypted ZIP entries unsupported"));
            }
            if (lfh_flags & FLAG_DATA_DESC) != (flags & FLAG_DATA_DESC) {
                return Err(ZipError::Invalid("LFH/CD data descriptor flag mismatch"));
            }
            if rd_u16(src, lfh_off + 8) != method {
                return Err(ZipError::Invalid("LFH/CD compression method mismatch"));
            }
            if &src[lfh_hdr_end..lfh_extra_start] != name.as_bytes() {
                return Err(ZipError::Invalid("LFH/CD entry name mismatch"));
            }
            let lfh_extra_raw = &src[lfh_extra_start..data_off];
            if (flags & FLAG_DATA_DESC) == 0 {
                let lfh_crc = rd_u32(src, lfh_off + 14);
                let (mut lfh_comp, mut lfh_uncomp) = (
                    u64::from(rd_u32(src, lfh_off + 18)),
                    u64::from(rd_u32(src, lfh_off + 22)),
                );
                if lfh_comp == 0xFFFF_FFFF || lfh_uncomp == 0xFFFF_FFFF {
                    parse_lfh_zip64_extra(lfh_extra_raw, &mut lfh_uncomp, &mut lfh_comp)?;
                }
                if lfh_crc != crc32 || lfh_comp != comp_size || lfh_uncomp != uncomp_size {
                    return Err(ZipError::Invalid("LFH/CD metadata mismatch"));
                }
            }
            if !seen_names.insert(name.to_ascii_lowercase()) {
                return Err(ZipError::Invalid("duplicate or case-colliding ZIP entry"));
            }
            spans.insert(local_offset, data_end_u64);
            let mut owned_name = String::new();
            owned_name
                .try_reserve(name.len())
                .map_err(|_| ZipError::OutOfMemory)?;
            owned_name.push_str(name);
            let lfh_extra = strip_zip64_extra(lfh_extra_raw)?;
            let cd_extra = strip_zip64_extra(cd_extra_raw)?;
            entries.try_reserve(1).map_err(|_| ZipError::OutOfMemory)?;
            entries.push(ZipEntry {
                name: owned_name,
                version_made_by,
                version_needed,
                flags,
                method,
                mod_time: rd_u16(src, pos + 12),
                mod_date: rd_u16(src, pos + 14),
                crc32,
                internal_attrs,
                external_attrs,
                comp_size,
                uncomp_size,
                local_offset,
                data_offset: data_off as u64,
                data_end: data_end_u64,
                lfh_extra,
                cd_extra,
            });
            pos = comment_start + comment_len;
        }
        if pos != cd_end {
            return Err(ZipError::Invalid("central directory size mismatch"));
        }
        Ok(Self {
            src,
            entries,
            max_uncompressed_bytes: limits.max_uncompressed_bytes,
            cumulative_inflated: Cell::new(0),
        })
    }

    /// Returns all entries in Central Directory order.
    #[inline]
    #[must_use]
    pub fn entries(&self) -> &[ZipEntry] {
        &self.entries
    }

    /// Finds an entry by exact path (or ASCII case-insensitive fallback).
    #[must_use]
    pub fn find_entry(&self, name: &str) -> Option<&ZipEntry> {
        let trimmed = name.trim_start_matches('/');
        self.entries.iter().find(|e| e.name == trimmed).or_else(|| {
            self.entries
                .iter()
                .find(|e| e.name.eq_ignore_ascii_case(trimmed))
        })
    }

    /// Returns the raw (possibly compressed) bytes of `entry` straight from the archive.
    #[inline]
    #[must_use]
    pub fn raw_entry_bytes(&self, entry: &ZipEntry) -> &'a [u8] {
        let (Ok(s), Ok(e)) = (
            usize::try_from(entry.data_offset),
            usize::try_from(entry.data_end),
        ) else {
            return &[];
        };
        self.src.get(s..e).unwrap_or(&[])
    }

    /// Reads, decompresses (if deflated), verifies CRC-32, and enforces the cumulative budget.
    pub(crate) fn read_entry(&self, entry: &ZipEntry) -> Result<Vec<u8>, ZipError> {
        self.read_entry_bounded(entry, self.max_uncompressed_bytes)
    }

    fn check_budget(&self, entry: &ZipEntry, budget_cap: usize) -> Result<(), ZipError> {
        let cap = self.max_uncompressed_bytes.min(budget_cap);
        let used = self.cumulative_inflated.get();
        if used > cap || entry.uncomp_size > (cap - used) as u64 {
            return Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"));
        }
        Ok(())
    }

    #[cfg(any(target_family = "wasm", miri, test))]
    fn inflate_entry_miniz(
        &self,
        entry: &ZipEntry,
        budget_cap: usize,
    ) -> Result<Vec<u8>, ZipError> {
        self.check_budget(entry, budget_cap)?;
        let already = self.cumulative_inflated.get();
        // `check_budget` guarantees `entry.uncomp_size <= cap - used <= usize::MAX`.
        let entry_uncomp = entry.uncomp_size as usize;
        let raw = self.raw_entry_bytes(entry);
        let mut out = Vec::new();
        if let Err(err) =
            crate::io::compress::decompress_deflate_raw_portable_exact(raw, &mut out, entry_uncomp)
        {
            return match err {
                CompressError::OutOfMemory => {
                    self.cumulative_inflated
                        .set(already.saturating_add(out.len()));
                    Err(ZipError::OutOfMemory)
                }
                CompressError::Corrupt(msg @ "DEFLATE exceeded declared size") => {
                    self.cumulative_inflated
                        .set(already.saturating_add(out.len().saturating_add(1).max(raw.len())));
                    Err(ZipError::Invalid(msg))
                }
                other => {
                    self.cumulative_inflated
                        .set(already.saturating_add(out.len().max(raw.len())));
                    let msg = match other {
                        CompressError::Corrupt(msg) => msg,
                        _ => "raw DEFLATE failed",
                    };
                    Err(ZipError::Invalid(msg))
                }
            };
        }
        if out.len() as u64 != entry.uncomp_size {
            self.cumulative_inflated
                .set(already.saturating_add(out.len().max(raw.len())));
            return Err(ZipError::Invalid("ZIP entry size mismatches header"));
        }
        if crc32_ieee(&out) != entry.crc32 {
            self.cumulative_inflated
                .set(already.saturating_add(out.len().max(raw.len())));
            return Err(ZipError::Invalid("ZIP entry CRC-32 mismatch"));
        }
        self.cumulative_inflated
            .set(already.saturating_add(out.len()));
        Ok(out)
    }

    /// Streams an entry's uncompressed bytes into `on_buf(buf, is_eof)`, carrying unconsumed
    /// trailing bytes up to `max_carry` across 64 KiB inflate chunks while verifying budget and
    /// CRC-32. Returning `ControlFlow::Break(())` aborts streaming immediately.
    pub(crate) fn stream_entry_with_carry<E, F>(
        &self,
        entry: &ZipEntry,
        budget_cap: usize,
        max_carry: usize,
        mut on_buf: F,
    ) -> Result<StreamOutcome, E>
    where
        E: From<ZipError>,
        F: FnMut(&[u8], bool) -> Result<ControlFlow<(), usize>, E>,
    {
        #[cfg(any(target_family = "wasm", miri))]
        let _ = max_carry;
        #[cfg(any(target_family = "wasm", miri))]
        if entry.method == METHOD_DEFLATE {
            let out = self.inflate_entry_miniz(entry, budget_cap)?;
            return Ok(match on_buf(&out, true)? {
                ControlFlow::Continue(_) => StreamOutcome::Completed,
                ControlFlow::Break(()) => StreamOutcome::Aborted(Some(out)),
            });
        }
        self.check_budget(entry, budget_cap)?;
        let raw = self.raw_entry_bytes(entry);
        let charge_extra = |extra: usize| {
            self.cumulative_inflated
                .set(self.cumulative_inflated.get().saturating_add(extra));
        };
        let (total, crc, tail) = match entry.method {
            METHOD_STORE => {
                if raw.len() as u64 != entry.uncomp_size {
                    return Err(ZipError::Invalid("STORED entry size mismatches header").into());
                }
                charge_extra(raw.len());
                (raw.len(), crc32_ieee(raw), Vec::new())
            }
            #[cfg(all(not(target_family = "wasm"), not(miri)))]
            METHOD_DEFLATE => {
                // `check_budget` guarantees `entry.uncomp_size <= cap - used <= usize::MAX`.
                let cap = entry.uncomp_size as usize;
                let mut inf = zlib_rs::Inflate::new(false, 15);
                let mut buf = vec![0u8; 65_536.min(cap.max(1)).min(max_carry.max(1))];
                let (mut in_pos, mut total, mut carry, mut crc) = (0, 0, 0, Crc32::new());
                loop {
                    if carry == buf.len() && total < cap {
                        if carry >= max_carry {
                            return Ok(StreamOutcome::Aborted(None));
                        }
                        let nl = buf.len().saturating_mul(2).min(cap).min(max_carry);
                        buf.try_reserve(nl - buf.len())
                            .map_err(|_| ZipError::OutOfMemory)?;
                        buf.resize(nl, 0);
                    }
                    let (bi, bo) = (inf.total_in(), inf.total_out());
                    let avail = (cap - total).min(buf.len() - carry);
                    let mut probe = [0u8; 1];
                    let (dst, probing) = if avail == 0 {
                        (&mut probe[..], true)
                    } else {
                        (&mut buf[carry..carry + avail], false)
                    };
                    let status =
                        match inf.decompress(&raw[in_pos..], dst, zlib_rs::InflateFlush::NoFlush) {
                            Ok(s) => s,
                            Err(_) => {
                                let prod = (inf.total_out() - bo) as usize;
                                charge_extra(prod.max(raw.len().saturating_sub(total)));
                                return Err(ZipError::Invalid("raw DEFLATE failed").into());
                            }
                        };
                    let (prod, cons) = (
                        (inf.total_out() - bo) as usize,
                        (inf.total_in() - bi) as usize,
                    );
                    in_pos += cons;
                    if prod > 0 {
                        if probing {
                            charge_extra(prod.max(raw.len().saturating_sub(total)));
                            return Err(ZipError::Invalid("DEFLATE exceeded declared size").into());
                        }
                        charge_extra(prod);
                        crc.update(&buf[carry..carry + prod]);
                        total += prod;
                        let filled = carry + prod;
                        match on_buf(&buf[..filled], false)? {
                            ControlFlow::Continue(u) => {
                                let used = u.min(filled);
                                carry = filled - used;
                                if carry > 0 && used > 0 {
                                    buf.copy_within(used..filled, 0);
                                }
                            }
                            ControlFlow::Break(()) => return Ok(StreamOutcome::Aborted(None)),
                        }
                    }
                    if status == zlib_rs::Status::StreamEnd {
                        if in_pos != raw.len() {
                            charge_extra(raw.len().saturating_sub(total));
                            return Err(
                                ZipError::Invalid("trailing bytes after DEFLATE stream").into()
                            );
                        }
                        break;
                    }
                    if (prod == 0 && cons == 0)
                        || (status == zlib_rs::Status::BufError && in_pos >= raw.len())
                    {
                        charge_extra(raw.len().saturating_sub(total));
                        return Err(ZipError::Invalid("truncated DEFLATE").into());
                    }
                }
                if total as u64 != entry.uncomp_size {
                    charge_extra(raw.len().saturating_sub(total));
                    return Err(ZipError::Invalid("ZIP entry size mismatches header").into());
                }
                buf.truncate(carry);
                (total, crc.finalize(), buf)
            }
            _ => return Err(ZipError::Unsupported("unsupported ZIP compression method").into()),
        };
        if crc != entry.crc32 {
            if entry.method == METHOD_DEFLATE {
                charge_extra(raw.len().saturating_sub(total));
            }
            return Err(ZipError::Invalid("ZIP entry CRC-32 mismatch").into());
        }
        let final_buf = if entry.method == METHOD_STORE {
            raw
        } else {
            &tail
        };
        Ok(match on_buf(final_buf, true)? {
            ControlFlow::Continue(_) => StreamOutcome::Completed,
            ControlFlow::Break(()) => StreamOutcome::Aborted(None),
        })
    }

    /// Reads `entry` under an explicit cumulative budget cap (clamped to `self`'s open limit).
    pub(crate) fn read_entry_bounded(
        &self,
        entry: &ZipEntry,
        budget_cap: usize,
    ) -> Result<Vec<u8>, ZipError> {
        #[cfg(any(target_family = "wasm", miri))]
        if entry.method == METHOD_DEFLATE {
            return self.inflate_entry_miniz(entry, budget_cap);
        }
        let mut out = Vec::new();
        let _ =
            self.stream_entry_with_carry::<ZipError, _>(entry, budget_cap, 65_536, |ch, _| {
                out.try_reserve(ch.len())
                    .map_err(|_| ZipError::OutOfMemory)?;
                out.extend_from_slice(ch);
                Ok(ControlFlow::Continue(ch.len()))
            })?;
        Ok(out)
    }

    /// Reads an entry by path name, returning `Ok(None)` if absent.
    pub(crate) fn read_entry_by_name(&self, name: &str) -> Result<Option<Vec<u8>>, ZipError> {
        self.read_entry_by_name_bounded(name, self.max_uncompressed_bytes)
    }

    /// Reads an entry by path name under an explicit cumulative budget cap.
    pub(crate) fn read_entry_by_name_bounded(
        &self,
        name: &str,
        budget_cap: usize,
    ) -> Result<Option<Vec<u8>>, ZipError> {
        self.find_entry(name)
            .map(|e| self.read_entry_bounded(e, budget_cap))
            .transpose()
    }
}

fn validate_zip_entry_path(name: &str) -> Result<(), ZipError> {
    let b = name.as_bytes();
    if b.is_empty() || b.contains(&0) || b.contains(&b'\\') || b[0] == b'/' {
        return Err(ZipError::Invalid("invalid or unsafe ZIP entry path"));
    }
    let path = name.strip_suffix('/').unwrap_or(name);
    if (b.len() >= 2 && b[1] == b':' && b[0].is_ascii_alphabetic())
        || path
            .split('/')
            .any(|c| c.is_empty() || c == "." || c == "..")
    {
        return Err(ZipError::Invalid("unsafe drive or traversal ZIP path"));
    }
    Ok(())
}

fn locate_central_directory(src: &[u8]) -> Result<(u64, u64, u64), ZipError> {
    let min_pos = src.len().saturating_sub(22 + 65_535);
    for p in (min_pos..=src.len() - 22).rev() {
        if rd_u32(src, p) != SIG_EOCD || usize::from(rd_u16(src, p + 20)) != src.len() - p - 22 {
            continue;
        }
        let [disk, cd_disk, ent_d, ent_t] = [4, 6, 8, 10].map(|o| rd_u16(src, p + o));
        let (cd_size, cd_off) = (rd_u32(src, p + 12), rd_u32(src, p + 16));
        if [disk, cd_disk, ent_d, ent_t].contains(&0xFFFF)
            || cd_size == 0xFFFF_FFFF
            || cd_off == 0xFFFF_FFFF
        {
            if p < 20 || rd_u32(src, p - 20) != SIG_LOC64 {
                continue;
            }
            let (loc_disk, eocd64_off, total_disks) =
                (rd_u32(src, p - 16), rd_u64(src, p - 12), rd_u32(src, p - 4));
            let loc_pos = (p - 20) as u64;
            if loc_disk != 0 || total_disks > 1 || eocd64_off > loc_pos || loc_pos - eocd64_off < 56
            {
                continue;
            }
            let e64 = eocd64_off as usize;
            let rec_size = rd_u64(src, e64 + 4);
            let [e_ent, e_sz, e_off] = [32, 40, 48].map(|o| rd_u64(src, e64 + o));
            if rd_u32(src, e64) == SIG_EOCD64
                && rec_size >= 44
                && rec_size <= loc_pos - eocd64_off - 12
                && rd_u32(src, e64 + 16) == 0
                && rd_u32(src, e64 + 20) == 0
                && rd_u64(src, e64 + 24) == e_ent
                && e_off.checked_add(e_sz).is_some_and(|e| e <= eocd64_off)
            {
                return Ok((e_ent, e_sz, e_off));
            }
            continue;
        }
        if disk == 0
            && cd_disk == 0
            && ent_d == ent_t
            && u64::from(cd_off)
                .checked_add(u64::from(cd_size))
                .is_some_and(|e| e <= p as u64)
        {
            return Ok((u64::from(ent_t), u64::from(cd_size), u64::from(cd_off)));
        }
    }
    Err(ZipError::Invalid("missing valid ZIP EOCD record"))
}

fn next_extra_field(extra: &[u8], pos: &mut usize) -> Option<(u16, usize, usize)> {
    if *pos + 4 > extra.len() {
        return None;
    }
    let (id, sz, data_off) = (
        rd_u16(extra, *pos),
        usize::from(rd_u16(extra, *pos + 2)),
        *pos + 4,
    );
    if sz > extra.len() - data_off {
        return None;
    }
    *pos = data_off + sz;
    Some((id, data_off, sz))
}

fn parse_cd_zip64_extra(
    extra: &[u8],
    uncomp: &mut u64,
    comp: &mut u64,
    local_off: &mut u64,
    disk_start: &mut u32,
) -> Result<(), ZipError> {
    let (nu, nc, no, nd) = (
        *uncomp == 0xFFFF_FFFF,
        *comp == 0xFFFF_FFFF,
        *local_off == 0xFFFF_FFFF,
        *disk_start == 0xFFFF,
    );
    let need = (usize::from(nu) + usize::from(nc) + usize::from(no)) * 8 + usize::from(nd) * 4;
    let mut pos = 0usize;
    while let Some((id, mut c, sz)) = next_extra_field(extra, &mut pos) {
        if id == EXTRA_ZIP64 {
            if sz < need {
                return Err(ZipError::Invalid("truncated ZIP64 extra field"));
            }
            for (flag, dst) in [(nu, uncomp), (nc, comp), (no, local_off)] {
                if flag {
                    *dst = rd_u64(extra, c);
                    c += 8;
                }
            }
            if nd {
                *disk_start = rd_u32(extra, c);
            }
            return Ok(());
        }
    }
    Err(ZipError::Invalid("missing ZIP64 extra field"))
}

fn parse_lfh_zip64_extra(extra: &[u8], uncomp: &mut u64, comp: &mut u64) -> Result<(), ZipError> {
    let mut pos = 0usize;
    while let Some((id, c, sz)) = next_extra_field(extra, &mut pos) {
        if id == EXTRA_ZIP64 {
            if sz < 16 {
                return Err(ZipError::Invalid("truncated LFH ZIP64 extra field"));
            }
            let (z64_uncomp, z64_comp) = (rd_u64(extra, c), rd_u64(extra, c + 8));
            if !((*uncomp == 0xFFFF_FFFF || *uncomp == z64_uncomp)
                && (*comp == 0xFFFF_FFFF || *comp == z64_comp))
            {
                return Err(ZipError::Invalid("conflicting LFH ZIP64 extra field"));
            }
            *uncomp = z64_uncomp;
            *comp = z64_comp;
            return Ok(());
        }
    }
    Err(ZipError::Invalid("missing LFH ZIP64 extra field"))
}

fn strip_zip64_extra(extra: &[u8]) -> Result<Vec<u8>, ZipError> {
    let (mut out, mut pos) = (Vec::new(), 0usize);
    while let Some((id, data_off, sz)) = next_extra_field(extra, &mut pos) {
        if id != EXTRA_ZIP64 {
            let chunk = &extra[data_off - 4..data_off + sz];
            out.try_reserve(chunk.len())
                .map_err(|_| ZipError::OutOfMemory)?;
            out.extend_from_slice(chunk);
        }
    }
    Ok(out)
}

fn deflate_raw(src: &[u8]) -> Result<Vec<u8>, ZipError> {
    let mut out = Vec::new();
    compress_deflate_raw(src, 6, &mut out).map_err(|e| match e {
        CompressError::OutOfMemory => ZipError::OutOfMemory,
        _ => ZipError::Invalid("raw DEFLATE compression failed"),
    })?;
    Ok(out)
}

struct StreamDeflater {
    #[cfg(all(not(target_family = "wasm"), not(miri)))]
    inner: zlib_rs::Deflate,
    #[cfg(any(target_family = "wasm", miri))]
    inner: alloc::boxed::Box<miniz_oxide::deflate::core::CompressorOxide>,
    out_buf: Vec<u8>,
}

impl StreamDeflater {
    fn new() -> Self {
        Self {
            #[cfg(all(not(target_family = "wasm"), not(miri)))]
            inner: zlib_rs::Deflate::new(6, false, 15),
            #[cfg(any(target_family = "wasm", miri))]
            inner: {
                let flags =
                    miniz_oxide::deflate::core::create_comp_flags_from_zip_params(6, -15, 0);
                alloc::boxed::Box::new(miniz_oxide::deflate::core::CompressorOxide::new(flags))
            },
            out_buf: vec![0u8; 32 * 1024],
        }
    }

    fn pump(
        &mut self,
        mut input: &[u8],
        finish: bool,
        mut on_out: impl FnMut(&[u8]) -> Result<(), ZipError>,
    ) -> Result<(), ZipError> {
        #[cfg(all(not(target_family = "wasm"), not(miri)))]
        {
            let flush = if finish {
                zlib_rs::DeflateFlush::Finish
            } else {
                zlib_rs::DeflateFlush::NoFlush
            };
            loop {
                let (bi, bo) = (self.inner.total_in(), self.inner.total_out());
                let status = self
                    .inner
                    .compress(input, &mut self.out_buf, flush)
                    .map_err(|_| ZipError::Invalid("streaming DEFLATE failed"))?;
                let cons = (self.inner.total_in() - bi) as usize;
                let prod = (self.inner.total_out() - bo) as usize;
                input = &input[cons..];
                if prod > 0 {
                    on_out(&self.out_buf[..prod])?;
                }
                if status == zlib_rs::Status::StreamEnd
                    || (!finish && input.is_empty() && prod < self.out_buf.len())
                {
                    break;
                }
                if prod == 0 && cons == 0 {
                    return Err(ZipError::Invalid("streaming DEFLATE stalled"));
                }
            }
        }
        #[cfg(any(target_family = "wasm", miri))]
        {
            let flush = if finish {
                miniz_oxide::MZFlush::Finish
            } else {
                miniz_oxide::MZFlush::None
            };
            loop {
                let res = miniz_oxide::deflate::stream::deflate(
                    &mut self.inner,
                    input,
                    &mut self.out_buf,
                    flush,
                );
                input = &input[res.bytes_consumed..];
                if res.bytes_written > 0 {
                    on_out(&self.out_buf[..res.bytes_written])?;
                }
                match res.status {
                    Ok(miniz_oxide::MZStatus::StreamEnd) => break,
                    Ok(miniz_oxide::MZStatus::Ok) => {
                        if !finish && input.is_empty() && res.bytes_written < self.out_buf.len() {
                            break;
                        }
                        if res.bytes_consumed == 0 && res.bytes_written == 0 {
                            return Err(ZipError::Invalid("streaming DEFLATE stalled"));
                        }
                    }
                    Err(miniz_oxide::MZError::Buf) if !finish && input.is_empty() => break,
                    Ok(miniz_oxide::MZStatus::NeedDict) | Err(_) => {
                        return Err(ZipError::Invalid("streaming DEFLATE failed"));
                    }
                }
            }
        }
        Ok(())
    }
}

struct ActiveStreamEntry {
    meta: ZipEntry,
    crc: Crc32,
    deflater: StreamDeflater,
}

macro_rules! push_le {
    ($dst:expr, $($v:expr),+ $(,)?) => {{
        $( $dst.extend_from_slice(&($v).to_le_bytes()); )+
    }};
}

fn encode_central_dir(
    entries: &[ZipEntry],
    cd_offset: u64,
    out: &mut Vec<u8>,
) -> Result<(), ZipError> {
    let start = out.len();
    for e in entries {
        let z64 = [e.uncomp_size, e.comp_size, e.local_offset];
        let zcnt = z64.iter().filter(|&&v| v >= 0xFFFF_FFFF).count() as u16;
        let mut cd_extra = e.cd_extra.clone();
        if zcnt > 0 {
            push_le!(&mut cd_extra, EXTRA_ZIP64, zcnt * 8);
            for v in z64.into_iter().filter(|&v| v >= 0xFFFF_FFFF) {
                push_le!(&mut cd_extra, v);
            }
        }
        let ver = if zcnt > 0 {
            e.version_needed.max(45)
        } else {
            e.version_needed
        };
        let name_len = to_u16(e.name.len(), "name > 65535")?;
        let extra_len = to_u16(cd_extra.len(), "extra > 65535")?;
        push_le!(out, SIG_CDFH, e.version_made_by);
        push_common_hdr(
            out,
            e,
            ver,
            e.comp_size.min(0xFFFF_FFFF) as u32,
            e.uncomp_size.min(0xFFFF_FFFF) as u32,
            name_len,
            extra_len,
        );
        push_le!(
            out,
            0u32,
            e.internal_attrs,
            e.external_attrs,
            e.local_offset.min(0xFFFF_FFFF) as u32
        );
        out.extend_from_slice(e.name.as_bytes());
        out.extend_from_slice(&cd_extra);
    }
    let (cd_size, count) = ((out.len() - start) as u64, entries.len() as u64);
    if count >= 0xFFFF || cd_size >= 0xFFFF_FFFF || cd_offset >= 0xFFFF_FFFF {
        let e64 = cd_offset.saturating_add(cd_size);
        push_le!(
            out,
            SIG_EOCD64,
            44u64,
            45u32 | (45 << 16),
            0u64,
            count,
            count,
            cd_size,
            cd_offset,
            SIG_LOC64,
            0u32,
            e64,
            1u32
        );
    }
    let c16 = count.min(0xFFFF) as u16;
    push_le!(
        out,
        SIG_EOCD,
        0u32,
        c16,
        c16,
        cd_size.min(0xFFFF_FFFF) as u32,
        cd_offset.min(0xFFFF_FFFF) as u32,
        0u16
    );
    Ok(())
}

fn encode_lfh(e: &mut ZipEntry, lfh_extra_base: &[u8], out: &mut Vec<u8>) -> Result<(), ZipError> {
    let name_len = to_u16(e.name.len(), "ZIP entry name > 65535")?;
    let need_z64 = (e.flags & FLAG_DATA_DESC) == 0
        && (e.comp_size >= 0xFFFF_FFFF || e.uncomp_size >= 0xFFFF_FFFF);
    let extra_total = lfh_extra_base
        .len()
        .checked_add(if need_z64 { 20 } else { 0 })
        .ok_or(ZipError::Invalid("ZIP local extra > 65535"))?;
    let lfh_extra_len = to_u16(extra_total, "ZIP local extra > 65535")?;
    let mut lfh_extra = Vec::with_capacity(extra_total);
    lfh_extra.extend_from_slice(lfh_extra_base);
    if need_z64 {
        push_le!(
            &mut lfh_extra,
            EXTRA_ZIP64,
            16u16,
            e.uncomp_size,
            e.comp_size
        );
    }
    e.version_needed = e.version_needed.max(if need_z64 { 45 } else { 20 });

    push_le!(out, SIG_LFH);
    let lim = |v: u64| if need_z64 { 0xFFFF_FFFF } else { v as u32 };
    let (crc, comp32, uncomp32) = if (e.flags & FLAG_DATA_DESC) != 0 {
        (0u32, 0u32, 0u32)
    } else {
        (e.crc32, lim(e.comp_size), lim(e.uncomp_size))
    };
    push_le!(
        out,
        e.version_needed,
        e.flags,
        e.method,
        e.mod_time,
        e.mod_date,
        crc,
        comp32,
        uncomp32,
        name_len,
        lfh_extra_len
    );
    out.extend_from_slice(e.name.as_bytes());
    out.extend_from_slice(&lfh_extra);
    Ok(())
}

fn encode_data_descriptor(e: &ZipEntry) -> [u8; 16] {
    debug_assert!(
        e.comp_size < 0xFFFF_FFFF && e.uncomp_size < 0xFFFF_FFFF,
        "non-ZIP64 data descriptor requires 32-bit entry sizes"
    );
    let mut out = [0u8; 16];
    out[0..4].copy_from_slice(&SIG_DATA_DESC.to_le_bytes());
    out[4..8].copy_from_slice(&e.crc32.to_le_bytes());
    out[8..12].copy_from_slice(&(e.comp_size as u32).to_le_bytes());
    out[12..16].copy_from_slice(&(e.uncomp_size as u32).to_le_bytes());
    out
}

/// Streaming ZIP / ZIP64 archive writer emitting directly to [`ByteWrite`] in bounded RAM,
/// supporting streaming DEFLATE entries with ZIP data descriptors (`0x0008`) and incremental CRC-32.
#[derive(Default)]
pub(crate) struct ZipStreamWriter {
    pos: u64,
    entries: Vec<ZipEntry>,
    active: Option<ActiveStreamEntry>,
    err: Option<ZipError>,
}

impl ZipStreamWriter {
    #[must_use]
    pub(crate) fn new() -> Self {
        Self::default()
    }

    #[inline]
    fn check_err(&self) -> Result<(), ZipError> {
        if let Some(err) = self.err {
            return Err(err);
        }
        Ok(())
    }

    #[inline]
    fn poison(&mut self, err: ZipError) -> ZipError {
        self.active = None;
        *self.err.get_or_insert(err)
    }

    fn write_bytes(&mut self, bytes: &[u8], out: &mut dyn ByteWrite) -> Result<(), ZipError> {
        if let Err(err) = out.write_all(bytes) {
            return Err(self.poison(ZipError::from(err)));
        }
        self.pos = self.pos.saturating_add(bytes.len() as u64);
        Ok(())
    }

    fn add_entry(
        &mut self,
        name: &str,
        data: &[u8],
        deflate: bool,
        out: &mut dyn ByteWrite,
    ) -> Result<(), ZipError> {
        self.check_err()?;
        if self.active.is_some() {
            return Err(ZipError::Invalid("finish active streaming ZIP entry first"));
        }
        validate_zip_entry_path(name)?;
        let _ = to_u16(name.len(), "ZIP entry name > 65535")?;
        let crc = crc32_ieee(data);
        let compressed;
        let (method, payload) = if deflate && !data.is_empty() {
            compressed = deflate_raw(data)?;
            (METHOD_DEFLATE, compressed.as_slice())
        } else {
            (METHOD_STORE, data)
        };
        let mut meta = ZipEntry {
            name: name.to_string(),
            version_made_by: 20,
            version_needed: 20,
            flags: if name.is_ascii() { 0 } else { FLAG_UTF8 },
            method,
            crc32: crc,
            comp_size: payload.len() as u64,
            uncomp_size: data.len() as u64,
            local_offset: self.pos,
            ..ZipEntry::default()
        };
        let mut hdr = Vec::with_capacity(30 + name.len() + 20);
        encode_lfh(&mut meta, &[], &mut hdr)?;
        self.write_bytes(&hdr, out)?;
        self.write_bytes(payload, out)?;
        self.entries.push(meta);
        Ok(())
    }

    /// Writes an uncompressed (`STORED`) entry directly to `out`.
    pub(crate) fn add_stored(
        &mut self,
        name: &str,
        data: &[u8],
        out: &mut dyn ByteWrite,
    ) -> Result<(), ZipError> {
        self.add_entry(name, data, false, out)
    }

    /// Writes a raw-DEFLATE compressed entry directly to `out`.
    pub(crate) fn add_deflated(
        &mut self,
        name: &str,
        data: &[u8],
        out: &mut dyn ByteWrite,
    ) -> Result<(), ZipError> {
        self.add_entry(name, data, true, out)
    }

    /// Opens a streaming DEFLATE entry using ZIP data-descriptor bit `0x0008` and incremental CRC-32.
    pub(crate) fn begin_deflated(
        &mut self,
        name: &str,
        out: &mut dyn ByteWrite,
    ) -> Result<(), ZipError> {
        self.check_err()?;
        if self.active.is_some() {
            return Err(ZipError::Invalid("streaming ZIP entry already open"));
        }
        validate_zip_entry_path(name)?;
        let _ = to_u16(name.len(), "ZIP entry name > 65535")?;
        let mut meta = ZipEntry {
            name: name.to_string(),
            version_made_by: 20,
            version_needed: 20,
            flags: FLAG_DATA_DESC | if name.is_ascii() { 0 } else { FLAG_UTF8 },
            method: METHOD_DEFLATE,
            local_offset: self.pos,
            ..ZipEntry::default()
        };
        let mut hdr = Vec::with_capacity(30 + name.len());
        encode_lfh(&mut meta, &[], &mut hdr)?;
        self.write_bytes(&hdr, out)?;
        self.active = Some(ActiveStreamEntry {
            meta,
            crc: Crc32::new(),
            deflater: StreamDeflater::new(),
        });
        Ok(())
    }

    /// Compresses `chunk` into the currently open streaming DEFLATE entry and writes directly to `out`.
    pub(crate) fn write_chunk(
        &mut self,
        chunk: &[u8],
        out: &mut dyn ByteWrite,
    ) -> Result<(), ZipError> {
        self.check_err()?;
        let Some(act) = self.active.as_mut() else {
            return Err(ZipError::Invalid("no active streaming ZIP entry"));
        };
        if chunk.is_empty() {
            return Ok(());
        }
        let next_uncomp = act
            .meta
            .uncomp_size
            .checked_add(chunk.len() as u64)
            .filter(|&v| v < 0xFFFF_FFFF)
            .ok_or(ZipError::LimitExceeded(
                "streaming ZIP entry exceeds 4 GiB non-ZIP64 limit",
            ))?;
        act.crc.update(chunk);
        act.meta.uncomp_size = next_uncomp;
        let pos = &mut self.pos;
        let comp_size = &mut act.meta.comp_size;
        let res = act.deflater.pump(chunk, false, |bytes| {
            let next_comp = comp_size
                .checked_add(bytes.len() as u64)
                .filter(|&v| v < 0xFFFF_FFFF)
                .ok_or(ZipError::LimitExceeded(
                    "streaming ZIP entry exceeds 4 GiB non-ZIP64 limit",
                ))?;
            out.write_all(bytes)?;
            *comp_size = next_comp;
            *pos = pos.saturating_add(bytes.len() as u64);
            Ok(())
        });
        if let Err(err) = res {
            return Err(self.poison(err));
        }
        Ok(())
    }

    /// Finalizes the active streaming DEFLATE entry, emitting its ZIP data descriptor to `out`.
    pub(crate) fn finish_entry(&mut self, out: &mut dyn ByteWrite) -> Result<(), ZipError> {
        self.check_err()?;
        let Some(mut act) = self.active.take() else {
            return Err(ZipError::Invalid("no active streaming ZIP entry"));
        };
        let pos = &mut self.pos;
        let comp_size = &mut act.meta.comp_size;
        let res = act.deflater.pump(&[], true, |bytes| {
            let next_comp = comp_size
                .checked_add(bytes.len() as u64)
                .filter(|&v| v < 0xFFFF_FFFF)
                .ok_or(ZipError::LimitExceeded(
                    "streaming ZIP entry exceeds 4 GiB non-ZIP64 limit",
                ))?;
            out.write_all(bytes)?;
            *comp_size = next_comp;
            *pos = pos.saturating_add(bytes.len() as u64);
            Ok(())
        });
        if let Err(err) = res {
            return Err(self.poison(err));
        }
        act.meta.crc32 = act.crc.finalize();
        let dd = encode_data_descriptor(&act.meta);
        self.write_bytes(&dd, out)?;
        self.entries.push(act.meta);
        Ok(())
    }

    /// Copies an untouched entry from `archive` byte-for-byte without decompressing or recompressing.
    pub(crate) fn copy_raw_entry(
        &mut self,
        archive: &ZipArchive<'_>,
        e: &ZipEntry,
        out: &mut dyn ByteWrite,
    ) -> Result<(), ZipError> {
        self.check_err()?;
        if self.active.is_some() {
            return Err(ZipError::Invalid("finish active streaming ZIP entry first"));
        }
        let _ = to_u16(e.name.len(), "ZIP entry name > 65535")?;
        let _ = to_u16(e.lfh_extra.len(), "ZIP local extra > 65535")?;
        let raw = archive.raw_entry_bytes(e);
        let mut meta = e.clone();
        meta.version_made_by = meta.version_made_by.max(20);
        meta.flags &= !FLAG_DATA_DESC;
        meta.comp_size = raw.len() as u64;
        meta.lfh_extra.clear();
        meta.local_offset = self.pos;
        let mut hdr = Vec::with_capacity(30 + meta.name.len() + e.lfh_extra.len() + 20);
        encode_lfh(&mut meta, &e.lfh_extra, &mut hdr)?;
        self.write_bytes(&hdr, out)?;
        self.write_bytes(raw, out)?;
        self.entries.push(meta);
        Ok(())
    }

    /// Emits the Central Directory + EOCD directly to `out`, returning total archive bytes written.
    pub(crate) fn finish(mut self, out: &mut dyn ByteWrite) -> Result<u64, ZipError> {
        self.check_err()?;
        if self.active.is_some() {
            self.finish_entry(out)?;
        }
        let mut cd = Vec::with_capacity(self.entries.len() * 64 + 64);
        encode_central_dir(&self.entries, self.pos, &mut cd)?;
        self.write_bytes(&cd, out)?;
        Ok(self.pos)
    }
}

/// In-memory ZIP / ZIP64 archive writer supporting fresh `STORED`/`DEFLATE` entries and verbatim
/// raw passthrough copy.
#[derive(Default)]
pub(crate) struct ZipWriter {
    buf: Vec<u8>,
    inner: ZipStreamWriter,
}

impl ZipWriter {
    /// Creates a new empty [`ZipWriter`].
    #[must_use]
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Creates a new [`ZipWriter`] with pre-allocated output capacity.
    #[must_use]
    pub(crate) fn with_capacity(cap: usize) -> Self {
        Self {
            buf: Vec::with_capacity(cap),
            inner: ZipStreamWriter::new(),
        }
    }

    /// Appends an uncompressed (`STORED`) entry.
    pub(crate) fn add_stored(&mut self, name: &str, data: &[u8]) -> Result<(), ZipError> {
        self.inner.add_stored(name, data, &mut self.buf)
    }

    /// Appends a raw-DEFLATE compressed entry (automatically falling back to STORED if empty).
    pub(crate) fn add_deflated(&mut self, name: &str, data: &[u8]) -> Result<(), ZipError> {
        self.inner.add_deflated(name, data, &mut self.buf)
    }

    /// Copies an untouched entry from `archive` byte-for-byte without decompressing or recompressing.
    pub(crate) fn copy_raw_entry(
        &mut self,
        archive: &ZipArchive<'_>,
        e: &ZipEntry,
    ) -> Result<(), ZipError> {
        self.inner.copy_raw_entry(archive, e, &mut self.buf)
    }

    /// Finalizes the Central Directory (and ZIP64 EOCD if needed) and returns the finished ZIP bytes.
    pub(crate) fn finish(mut self) -> Result<Vec<u8>, ZipError> {
        self.inner.finish(&mut self.buf)?;
        Ok(self.buf)
    }
}

fn push_common_hdr(
    buf: &mut Vec<u8>,
    e: &ZipEntry,
    ver: u16,
    comp32: u32,
    uncomp32: u32,
    name_len: u16,
    extra_len: u16,
) {
    push_le!(
        buf, ver, e.flags, e.method, e.mod_time, e.mod_date, e.crc32, comp32, uncomp32, name_len,
        extra_len
    );
}

#[inline]
fn to_usize(v: u64, msg: &'static str) -> Result<usize, ZipError> {
    usize::try_from(v).map_err(|_| ZipError::Invalid(msg))
}
#[inline]
fn to_u16(v: usize, msg: &'static str) -> Result<u16, ZipError> {
    u16::try_from(v).map_err(|_| ZipError::Invalid(msg))
}
#[inline]
fn bound(base: usize, add: usize, lim: usize, msg: &'static str) -> Result<usize, ZipError> {
    base.checked_add(add)
        .filter(|&o| o <= lim)
        .ok_or(ZipError::Invalid(msg))
}
#[inline]
fn rd_u16(b: &[u8], off: usize) -> u16 {
    u16::from_le_bytes([b[off], b[off + 1]])
}
#[inline]
fn rd_u32(b: &[u8], off: usize) -> u32 {
    u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}
#[inline]
fn rd_u64(b: &[u8], off: usize) -> u64 {
    u64::from_le_bytes([
        b[off],
        b[off + 1],
        b[off + 2],
        b[off + 3],
        b[off + 4],
        b[off + 5],
        b[off + 6],
        b[off + 7],
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn find_cd_positions(zip: &[u8]) -> Vec<usize> {
        zip.windows(4)
            .enumerate()
            .filter(|&(_, w)| w == SIG_CDFH.to_le_bytes())
            .map(|(i, _)| i)
            .collect()
    }

    #[test]
    fn streaming_deflate_data_descriptor_roundtrips_in_stream_writer() {
        let mut payload = Vec::new();
        for i in 0..400u32 {
            payload.extend_from_slice(
                alloc::format!("row-{i}: hello streaming zip world!\n").as_bytes(),
            );
        }

        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        sw.add_stored("mimetype", b"test/plain", &mut out).unwrap();
        sw.begin_deflated("big.xml", &mut out).unwrap();
        for ch in payload.chunks(509) {
            sw.write_chunk(ch, &mut out).unwrap();
        }
        sw.finish_entry(&mut out).unwrap();
        sw.add_deflated("tail.txt", b"tail", &mut out).unwrap();
        let total = sw.finish(&mut out).unwrap();
        assert_eq!(total, out.len() as u64);

        let arc = ZipArchive::open(&out, ZipLimits::default()).unwrap();
        assert_eq!(arc.entries().len(), 3);
        assert_ne!(arc.find_entry("big.xml").unwrap().flags & FLAG_DATA_DESC, 0);
        assert_eq!(arc.read_entry_by_name("big.xml").unwrap().unwrap(), payload);
        assert_eq!(
            arc.read_entry_by_name("mimetype").unwrap().unwrap(),
            b"test/plain"
        );
        assert_eq!(
            arc.read_entry_by_name("tail.txt").unwrap().unwrap(),
            b"tail"
        );
    }

    #[test]
    fn zip_rejects_overlap_amplification_symlinks_path_collisions_and_cd_lfh_mismatches() {
        // 1. Overlapping ~290 KiB crafted ZIP with huge LFH extra rejected before duplicating extra.
        let mut buf = Vec::new();
        let name = b"a.bin";
        let extra = vec![0xAAu8; 60_000];
        let payload = b"hello";
        let crc = crc32_ieee(payload);
        let lfh_off = 0u32;
        push_le!(
            &mut buf,
            SIG_LFH,
            20u16,
            0u16,
            METHOD_STORE,
            0u16,
            0u16,
            crc,
            payload.len() as u32,
            payload.len() as u32,
            name.len() as u16,
            extra.len() as u16
        );
        buf.extend_from_slice(name);
        buf.extend_from_slice(&extra);
        buf.extend_from_slice(payload);
        let cd_off = buf.len() as u32;
        let cd_entries: u16 = if cfg!(miri) { 64 } else { 4000 };
        for i in 0..cd_entries {
            let ename = if i == 0 {
                alloc::string::String::from("a.bin")
            } else {
                alloc::format!("f{i:04}.bin")
            };
            push_le!(
                &mut buf,
                SIG_CDFH,
                20u16,
                20u16,
                0u16,
                METHOD_STORE,
                0u16,
                0u16,
                crc,
                payload.len() as u32,
                payload.len() as u32,
                ename.len() as u16,
                0u16,
                0u16,
                0u16,
                0u16,
                0u32,
                lfh_off
            );
            buf.extend_from_slice(ename.as_bytes());
        }
        let cd_size = buf.len() as u32 - cd_off;
        push_le!(
            &mut buf, SIG_EOCD, 0u16, 0u16, cd_entries, cd_entries, cd_size, cd_off, 0u16
        );
        assert_eq!(
            ZipArchive::open(&buf, ZipLimits::default()).err(),
            Some(ZipError::Invalid("overlapping ZIP entries detected"))
        );

        // 1b. Out-of-order overlap (entry 0 at higher offset, entry 1 at lower offset extending past
        // entry 0's local header) exercises `spans.range(local_offset..).next()`.
        let mut ooo = Vec::new();
        let lo_name = b"lo.bin";
        let hi_name = b"hi.bin";
        let hi_payload = b"hi";
        let hi_crc = crc32_ieee(hi_payload);
        let lo_span_len = 10u32;
        push_le!(
            &mut ooo,
            SIG_LFH,
            20u16,
            0u16,
            METHOD_STORE,
            0u16,
            0u16,
            0u32, // patched once overlapping span bytes exist
            lo_span_len,
            lo_span_len,
            lo_name.len() as u16,
            0u16
        );
        ooo.extend_from_slice(lo_name);
        let lo_data_off = ooo.len();
        ooo.extend_from_slice(b"ab");
        let hi_off = ooo.len() as u32;
        push_le!(
            &mut ooo,
            SIG_LFH,
            20u16,
            0u16,
            METHOD_STORE,
            0u16,
            0u16,
            hi_crc,
            hi_payload.len() as u32,
            hi_payload.len() as u32,
            hi_name.len() as u16,
            0u16
        );
        ooo.extend_from_slice(hi_name);
        ooo.extend_from_slice(hi_payload);
        let lo_crc = crc32_ieee(&ooo[lo_data_off..lo_data_off + lo_span_len as usize]);
        ooo[14..18].copy_from_slice(&lo_crc.to_le_bytes());
        let ooo_cd_off = ooo.len() as u32;
        for (ename, ecrc, elen, eoff) in [
            (hi_name.as_slice(), hi_crc, hi_payload.len() as u32, hi_off),
            (lo_name.as_slice(), lo_crc, lo_span_len, 0u32),
        ] {
            push_le!(
                &mut ooo,
                SIG_CDFH,
                20u16,
                20u16,
                0u16,
                METHOD_STORE,
                0u16,
                0u16,
                ecrc,
                elen,
                elen,
                ename.len() as u16,
                0u16,
                0u16,
                0u16,
                0u16,
                0u32,
                eoff
            );
            ooo.extend_from_slice(ename);
        }
        let ooo_cd_size = ooo.len() as u32 - ooo_cd_off;
        push_le!(
            &mut ooo,
            SIG_EOCD,
            0u16,
            0u16,
            2u16,
            2u16,
            ooo_cd_size,
            ooo_cd_off,
            0u16
        );
        assert_eq!(
            ZipArchive::open(&ooo, ZipLimits::default()).err(),
            Some(ZipError::Invalid("overlapping ZIP entries detected"))
        );

        // 2. Unix (3) and Darwin (19) non-regular/non-dir modes (incl. symlink, FIFO, devices, socket, whiteout) rejected.
        let mut w = ZipWriter::new();
        w.add_stored("link", b"target").unwrap();
        let base_zip = w.finish().unwrap();
        let cds = find_cd_positions(&base_zip);
        for host in [3u16, 19u16] {
            for special_mode in [
                0o120777u32,
                0o010644,
                0o020666,
                0o060660,
                0o140755,
                0o160000,
            ] {
                let mut z = base_zip.clone();
                z[cds[0] + 4..cds[0] + 6].copy_from_slice(&((host << 8) | 20).to_le_bytes());
                z[cds[0] + 38..cds[0] + 42].copy_from_slice(&(special_mode << 16).to_le_bytes());
                assert!(
                    matches!(
                        ZipArchive::open(&z, ZipLimits::default()),
                        Err(ZipError::Invalid(_))
                    ),
                    "host={host} mode={special_mode:#o}"
                );
            }
        }

        // 3. Path normalization collisions rejected; empty trailing `/` dir allowed.
        for bad in ["./xl/workbook.xml", "xl//workbook.xml", "xl/./a.xml", "a//"] {
            assert!(
                matches!(validate_zip_entry_path(bad), Err(ZipError::Invalid(_))),
                "bad={bad:?}"
            );
        }
        validate_zip_entry_path("xl/").unwrap();
        let mut dir_ok = ZipWriter::new();
        dir_ok.add_stored("xl/", b"").unwrap();
        let dir_zip = dir_ok.finish().unwrap();
        assert_eq!(
            ZipArchive::open(&dir_zip, ZipLimits::default())
                .unwrap()
                .entries()
                .len(),
            1
        );
        let mut dir_nonempty = ZipWriter::new();
        dir_nonempty.add_stored("xl/", b"x").unwrap();
        let dir_bad_zip = dir_nonempty.finish().unwrap();
        assert!(matches!(
            ZipArchive::open(&dir_bad_zip, ZipLimits::default()),
            Err(ZipError::Invalid(_))
        ));
        let mut dir_bad_comp = dir_bad_zip.clone();
        let dcds = find_cd_positions(&dir_bad_comp);
        dir_bad_comp[22..26].copy_from_slice(&0u32.to_le_bytes());
        dir_bad_comp[dcds[0] + 24..dcds[0] + 28].copy_from_slice(&0u32.to_le_bytes());
        assert!(matches!(
            ZipArchive::open(&dir_bad_comp, ZipLimits::default()),
            Err(ZipError::Invalid(_))
        ));
        let mut dir_defl_buf = Vec::new();
        let mut dir_defl_empty = ZipStreamWriter::new();
        dir_defl_empty
            .begin_deflated("dir/", &mut dir_defl_buf)
            .unwrap();
        dir_defl_empty.finish_entry(&mut dir_defl_buf).unwrap();
        dir_defl_empty.finish(&mut dir_defl_buf).unwrap();
        let dir_defl_arc = ZipArchive::open(&dir_defl_buf, ZipLimits::default()).unwrap();
        assert_eq!(dir_defl_arc.entries().len(), 1);
        let entry = &dir_defl_arc.entries()[0];
        assert!(
            entry.method == METHOD_DEFLATE && entry.comp_size > 0 && entry.uncomp_size == 0,
            "unexpected empty deflated dir entry: {entry:?}"
        );
        assert_eq!(
            dir_defl_arc.read_entry_by_name("dir/").unwrap().unwrap(),
            b""
        );

        // 4. CD vs LFH mismatches rejected.
        let mut m_crc = base_zip.clone();
        m_crc[14] ^= 0xFF;
        assert!(matches!(
            ZipArchive::open(&m_crc, ZipLimits::default()),
            Err(ZipError::Invalid(_))
        ));
        let mut m_method = base_zip.clone();
        m_method[8..10].copy_from_slice(&METHOD_DEFLATE.to_le_bytes());
        assert!(matches!(
            ZipArchive::open(&m_method, ZipLimits::default()),
            Err(ZipError::Invalid(_))
        ));
        let mut m_flag = base_zip.clone();
        m_flag[6..8].copy_from_slice(&FLAG_DATA_DESC.to_le_bytes());
        assert!(matches!(
            ZipArchive::open(&m_flag, ZipLimits::default()),
            Err(ZipError::Invalid(_))
        ));
        let mut m_enc = base_zip.clone();
        m_enc[6..8].copy_from_slice(&FLAG_ENCRYPTED.to_le_bytes());
        assert!(matches!(
            ZipArchive::open(&m_enc, ZipLimits::default()),
            Err(ZipError::Unsupported(_))
        ));
        let mut m_name = base_zip.clone();
        m_name[30] = b'X';
        assert!(matches!(
            ZipArchive::open(&m_name, ZipLimits::default()),
            Err(ZipError::Invalid(_))
        ));
        let mut m_comp = base_zip.clone();
        m_comp[18..22].copy_from_slice(&5u32.to_le_bytes());
        assert_eq!(
            ZipArchive::open(&m_comp, ZipLimits::default()).err(),
            Some(ZipError::Invalid("LFH/CD metadata mismatch"))
        );
        let mut m_uncomp = base_zip.clone();
        m_uncomp[22..26].copy_from_slice(&5u32.to_le_bytes());
        assert_eq!(
            ZipArchive::open(&m_uncomp, ZipLimits::default()).err(),
            Some(ZipError::Invalid("LFH/CD metadata mismatch"))
        );

        // 5. Trailing garbage after DEFLATE StreamEnd rejected.
        let mut dw = ZipWriter::new();
        dw.add_deflated("d.txt", b"hello deflate world repeated repeated repeated!")
            .unwrap();
        let dzip = dw.finish().unwrap();
        let darc = ZipArchive::open(&dzip, ZipLimits::default()).unwrap();
        let de = darc.find_entry("d.txt").unwrap();
        let mut raw_plus = darc.raw_entry_bytes(de).to_vec();
        raw_plus.push(0xAA);
        let mut tw = ZipWriter::new();
        tw.add_stored("d.txt", &raw_plus).unwrap();
        let mut tzip = tw.finish().unwrap();
        let tcds = find_cd_positions(&tzip);
        // Switch method to DEFLATE and restore original CRC/uncomp_size.
        tzip[8..10].copy_from_slice(&METHOD_DEFLATE.to_le_bytes());
        tzip[14..18].copy_from_slice(&de.crc32.to_le_bytes());
        tzip[22..26].copy_from_slice(&(de.uncomp_size as u32).to_le_bytes());
        tzip[tcds[0] + 10..tcds[0] + 12].copy_from_slice(&METHOD_DEFLATE.to_le_bytes());
        tzip[tcds[0] + 16..tcds[0] + 20].copy_from_slice(&de.crc32.to_le_bytes());
        tzip[tcds[0] + 24..tcds[0] + 28].copy_from_slice(&(de.uncomp_size as u32).to_le_bytes());
        let tarc = ZipArchive::open(&tzip, ZipLimits::default()).unwrap();
        assert!(matches!(
            tarc.read_entry_by_name("d.txt"),
            Err(ZipError::Invalid(_))
        ));
    }

    #[test]
    fn parse_lfh_zip64_extra_matches_cd_and_rejects_truncation_or_mismatch() {
        let mut extra = Vec::new();
        extra.extend_from_slice(&EXTRA_ZIP64.to_le_bytes());
        extra.extend_from_slice(&16u16.to_le_bytes());
        extra.extend_from_slice(&5u64.to_le_bytes());
        extra.extend_from_slice(&5u64.to_le_bytes());

        let (mut uncomp, mut comp) = (0xFFFF_FFFFu64, 0xFFFF_FFFFu64);
        parse_lfh_zip64_extra(&extra, &mut uncomp, &mut comp).unwrap();
        assert_eq!((uncomp, comp), (5, 5));

        for (mut u, mut c) in [(0xFFFF_FFFFu64, 5u64), (5u64, 0xFFFF_FFFFu64)] {
            parse_lfh_zip64_extra(&extra, &mut u, &mut c).unwrap();
            assert_eq!((u, c), (5, 5));
        }

        let (mut bad_uncomp, mut bad_comp) = (4u64, 0xFFFF_FFFFu64);
        assert!(matches!(
            parse_lfh_zip64_extra(&extra, &mut bad_uncomp, &mut bad_comp),
            Err(ZipError::Invalid(_))
        ));
        assert_eq!((bad_uncomp, bad_comp), (4, 0xFFFF_FFFF));
        let (mut bad_uncomp, mut bad_comp) = (0xFFFF_FFFFu64, 4u64);
        assert!(matches!(
            parse_lfh_zip64_extra(&extra, &mut bad_uncomp, &mut bad_comp),
            Err(ZipError::Invalid(_))
        ));
        assert_eq!((bad_uncomp, bad_comp), (0xFFFF_FFFF, 4));

        let mut trunc = Vec::new();
        trunc.extend_from_slice(&EXTRA_ZIP64.to_le_bytes());
        trunc.extend_from_slice(&15u16.to_le_bytes());
        trunc.extend_from_slice(&[0u8; 15]);
        assert!(matches!(
            parse_lfh_zip64_extra(&trunc, &mut uncomp, &mut comp),
            Err(ZipError::Invalid(_))
        ));
        assert!(matches!(
            parse_lfh_zip64_extra(&[], &mut uncomp, &mut comp),
            Err(ZipError::Invalid(_))
        ));

        let build_zip_with_lfh_zip64 =
            |lfh_comp: u32, lfh_uncomp: u32, lfh_extra: &[u8]| -> Vec<u8> {
                let name = b"a.txt";
                let data = b"hello";
                let crc = crc32_ieee(data);
                let mut z = Vec::new();
                // Local file header with caller-controlled 32-bit size fields.
                z.extend_from_slice(&SIG_LFH.to_le_bytes());
                z.extend_from_slice(&45u16.to_le_bytes());
                z.extend_from_slice(&FLAG_UTF8.to_le_bytes());
                z.extend_from_slice(&METHOD_STORE.to_le_bytes());
                z.extend_from_slice(&0u16.to_le_bytes());
                z.extend_from_slice(&0u16.to_le_bytes());
                z.extend_from_slice(&crc.to_le_bytes());
                z.extend_from_slice(&lfh_comp.to_le_bytes());
                z.extend_from_slice(&lfh_uncomp.to_le_bytes());
                z.extend_from_slice(&(name.len() as u16).to_le_bytes());
                z.extend_from_slice(&(lfh_extra.len() as u16).to_le_bytes());
                z.extend_from_slice(name);
                z.extend_from_slice(lfh_extra);
                z.extend_from_slice(data);

                // Central directory header with matching 32-bit sizes.
                let cd_off = z.len() as u32;
                z.extend_from_slice(&SIG_CDFH.to_le_bytes());
                z.extend_from_slice(&45u16.to_le_bytes());
                z.extend_from_slice(&45u16.to_le_bytes());
                z.extend_from_slice(&FLAG_UTF8.to_le_bytes());
                z.extend_from_slice(&METHOD_STORE.to_le_bytes());
                z.extend_from_slice(&0u16.to_le_bytes());
                z.extend_from_slice(&0u16.to_le_bytes());
                z.extend_from_slice(&crc.to_le_bytes());
                z.extend_from_slice(&(data.len() as u32).to_le_bytes());
                z.extend_from_slice(&(data.len() as u32).to_le_bytes());
                z.extend_from_slice(&(name.len() as u16).to_le_bytes());
                z.extend_from_slice(&0u16.to_le_bytes()); // extra len
                z.extend_from_slice(&0u16.to_le_bytes()); // comment len
                z.extend_from_slice(&0u16.to_le_bytes()); // disk start
                z.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
                z.extend_from_slice(&0u32.to_le_bytes()); // external attrs
                z.extend_from_slice(&0u32.to_le_bytes()); // local header offset
                z.extend_from_slice(name);
                let cd_size = (z.len() as u32) - cd_off;

                // End of central directory.
                z.extend_from_slice(&SIG_EOCD.to_le_bytes());
                z.extend_from_slice(&0u16.to_le_bytes());
                z.extend_from_slice(&0u16.to_le_bytes());
                z.extend_from_slice(&1u16.to_le_bytes());
                z.extend_from_slice(&1u16.to_le_bytes());
                z.extend_from_slice(&cd_size.to_le_bytes());
                z.extend_from_slice(&cd_off.to_le_bytes());
                z.extend_from_slice(&0u16.to_le_bytes());
                z
            };

        // Valid 16-byte LFH ZIP64 extra matching CD opens and reads back payload.
        let valid_zip = build_zip_with_lfh_zip64(0xFFFF_FFFF, 0xFFFF_FFFF, &extra);
        let arc = ZipArchive::open(&valid_zip, ZipLimits::default()).unwrap();
        assert_eq!(arc.read_entry_by_name("a.txt").unwrap().unwrap(), b"hello");

        // Truncated < 16-byte LFH ZIP64 extra rejected.
        let trunc_zip = build_zip_with_lfh_zip64(0xFFFF_FFFF, 0xFFFF_FFFF, &trunc);
        assert!(matches!(
            ZipArchive::open(&trunc_zip, ZipLimits::default()),
            Err(ZipError::Invalid(_))
        ));

        // LFH-vs-CD 64-bit size mismatch rejected.
        let mut mismatch = Vec::new();
        mismatch.extend_from_slice(&EXTRA_ZIP64.to_le_bytes());
        mismatch.extend_from_slice(&16u16.to_le_bytes());
        mismatch.extend_from_slice(&6u64.to_le_bytes());
        mismatch.extend_from_slice(&5u64.to_le_bytes());
        let mismatch_zip = build_zip_with_lfh_zip64(0xFFFF_FFFF, 0xFFFF_FFFF, &mismatch);
        assert!(matches!(
            ZipArchive::open(&mismatch_zip, ZipLimits::default()),
            Err(ZipError::Invalid(_))
        ));

        // Single-sentinel conflicting LFH ZIP64 field rejected at archive open.
        for (lfh_comp, lfh_uncomp) in [(0xFFFF_FFFFu32, 4u32), (4u32, 0xFFFF_FFFFu32)] {
            let conflict_zip = build_zip_with_lfh_zip64(lfh_comp, lfh_uncomp, &extra);
            assert_eq!(
                ZipArchive::open(&conflict_zip, ZipLimits::default()).err(),
                Some(ZipError::Invalid("conflicting LFH ZIP64 extra field"))
            );
        }
    }

    struct FailAfterWriter {
        written: usize,
        remaining: usize,
        err: IoError,
    }

    impl ByteWrite for FailAfterWriter {
        fn write(&mut self, buf: &[u8]) -> Result<usize, IoError> {
            if self.remaining == 0 {
                return Err(self.err);
            }
            let n = buf.len().min(self.remaining);
            self.remaining -= n;
            self.written += n;
            Ok(n)
        }

        fn flush(&mut self) -> Result<(), IoError> {
            Ok(())
        }
    }

    fn assert_stream_writer_poisoned(
        mut sw: ZipStreamWriter,
        expected: ZipError,
        src_arc: &ZipArchive<'_>,
        src_entry: &ZipEntry,
    ) {
        assert!(sw.active.is_none());
        assert_eq!(sw.err, Some(expected));
        let mut ok_out = Vec::new();
        assert_eq!(sw.write_chunk(&[], &mut ok_out), Err(expected));
        assert_eq!(sw.write_chunk(b"x", &mut ok_out), Err(expected));
        assert_eq!(sw.finish_entry(&mut ok_out), Err(expected));
        assert_eq!(
            sw.add_stored("next.txt", b"data", &mut ok_out),
            Err(expected)
        );
        assert_eq!(
            sw.add_deflated("next2.txt", b"data", &mut ok_out),
            Err(expected)
        );
        assert_eq!(sw.begin_deflated("next3.txt", &mut ok_out), Err(expected));
        assert_eq!(
            sw.copy_raw_entry(src_arc, src_entry, &mut ok_out),
            Err(expected)
        );
        assert_eq!(sw.finish(&mut ok_out), Err(expected));
        assert!(ok_out.is_empty());
    }

    fn make_raw_copy_fixture() -> Vec<u8> {
        let mut w = ZipWriter::new();
        w.add_stored("raw.txt", b"0123456789abcdef").unwrap();
        w.finish().unwrap()
    }

    #[test]
    fn stream_writer_rejects_non_zip64_4gib_limit_in_write_chunk_and_finish_entry() {
        const LIMIT_ERR: ZipError =
            ZipError::LimitExceeded("streaming ZIP entry exceeds 4 GiB non-ZIP64 limit");

        let src_zip = make_raw_copy_fixture();
        let src_arc = ZipArchive::open(&src_zip, ZipLimits::default()).unwrap();
        let src_entry = &src_arc.entries()[0];

        // 1. Uncompressed size reaching 0xFFFF_FFFF rejected in write_chunk before mutation
        //    (non-poisoning: active entry remains intact and finishable).
        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        sw.begin_deflated("uncomp.bin", &mut out).unwrap();
        sw.active.as_mut().unwrap().meta.uncomp_size = 0xFFFF_FFFE;
        assert_eq!(sw.write_chunk(b"x", &mut out), Err(LIMIT_ERR));
        assert_eq!(
            sw.active.as_ref().map(|a| a.meta.uncomp_size),
            Some(0xFFFF_FFFE)
        );
        assert!(sw.err.is_none());
        sw.finish_entry(&mut out).unwrap();
        sw.finish(&mut out).unwrap();

        // 2. Compressed size reaching 0xFFFF_FFFF rejected in write_chunk once deflater flushes,
        //    poisoning the writer so every subsequent call returns the latched error.
        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        sw.begin_deflated("comp_chunk.bin", &mut out).unwrap();
        sw.active.as_mut().unwrap().meta.comp_size = 0xFFFF_FFFE;
        let mut state = 0x9E37_79B9_7F4A_7C15u64;
        let mut chunk = vec![0u8; 8192];
        let mut hit = None;
        for _ in 0..64 {
            for b in &mut chunk {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                *b = state as u8;
            }
            if let Err(err) = sw.write_chunk(&chunk, &mut out) {
                hit = Some(err);
                break;
            }
        }
        assert_eq!(hit, Some(LIMIT_ERR));
        assert_stream_writer_poisoned(sw, LIMIT_ERR, &src_arc, src_entry);

        // 3. Compressed size reaching 0xFFFF_FFFF rejected during finish_entry flush,
        //    poisoning the writer so every subsequent call returns the latched error.
        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        sw.begin_deflated("comp_finish.bin", &mut out).unwrap();
        sw.write_chunk(b"hello", &mut out).unwrap();
        sw.active.as_mut().unwrap().meta.comp_size = 0xFFFF_FFFE;
        assert_eq!(sw.finish_entry(&mut out), Err(LIMIT_ERR));
        assert_stream_writer_poisoned(sw, LIMIT_ERR, &src_arc, src_entry);
    }

    #[test]
    fn stream_writer_latches_io_errors_and_keeps_validation_errors_non_poisoning() {
        let src_zip = make_raw_copy_fixture();
        let src_arc = ZipArchive::open(&src_zip, ZipLimits::default()).unwrap();
        let src_entry = &src_arc.entries()[0];

        // 1. Pre-mutation validation errors never poison the writer.
        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        assert_eq!(
            sw.finish_entry(&mut out),
            Err(ZipError::Invalid("no active streaming ZIP entry"))
        );
        assert_eq!(
            sw.write_chunk(b"x", &mut out),
            Err(ZipError::Invalid("no active streaming ZIP entry"))
        );
        assert!(matches!(
            sw.add_stored("../escape.txt", b"x", &mut out),
            Err(ZipError::Invalid(_))
        ));
        assert!(matches!(
            sw.begin_deflated("/abs.txt", &mut out),
            Err(ZipError::Invalid(_))
        ));
        let long_name = "a".repeat(65_536);
        assert_eq!(
            sw.add_stored(&long_name, b"x", &mut out),
            Err(ZipError::Invalid("ZIP entry name > 65535"))
        );
        assert_eq!(
            sw.begin_deflated(&long_name, &mut out),
            Err(ZipError::Invalid("ZIP entry name > 65535"))
        );
        let mut bad_copy = src_entry.clone();
        bad_copy.name = long_name;
        assert_eq!(
            sw.copy_raw_entry(&src_arc, &bad_copy, &mut out),
            Err(ZipError::Invalid("ZIP entry name > 65535"))
        );
        let mut bad_extra = src_entry.clone();
        bad_extra.lfh_extra = vec![0u8; 65_536];
        assert_eq!(
            sw.copy_raw_entry(&src_arc, &bad_extra, &mut out),
            Err(ZipError::Invalid("ZIP local extra > 65535"))
        );
        assert!(sw.err.is_none());

        sw.begin_deflated("ok.txt", &mut out).unwrap();
        assert_eq!(
            sw.add_stored("other.txt", b"x", &mut out),
            Err(ZipError::Invalid("finish active streaming ZIP entry first"))
        );
        assert_eq!(
            sw.begin_deflated("other2.txt", &mut out),
            Err(ZipError::Invalid("streaming ZIP entry already open"))
        );
        assert_eq!(
            sw.copy_raw_entry(&src_arc, src_entry, &mut out),
            Err(ZipError::Invalid("finish active streaming ZIP entry first"))
        );
        assert!(sw.err.is_none());
        sw.write_chunk(b"payload", &mut out).unwrap();
        sw.finish_entry(&mut out).unwrap();
        sw.add_stored("after.txt", b"done", &mut out).unwrap();
        sw.finish(&mut out).unwrap();
        let ok_arc = ZipArchive::open(&out, ZipLimits::default()).unwrap();
        assert_eq!(
            ok_arc.read_entry_by_name("ok.txt").unwrap().unwrap(),
            b"payload"
        );
        assert_eq!(
            ok_arc.read_entry_by_name("after.txt").unwrap().unwrap(),
            b"done"
        );

        // 2. add_entry failing mid-payload write_bytes after LFH latches the I/O error.
        let mut sw = ZipStreamWriter::new();
        let mut fail_out = FailAfterWriter {
            written: 0,
            remaining: 30 + "a.txt".len() + 2, // full LFH + 2 payload bytes
            err: IoError::BrokenPipe,
        };
        assert_eq!(
            sw.add_stored("a.txt", b"0123456789", &mut fail_out),
            Err(ZipError::Io(IoError::BrokenPipe))
        );
        assert_eq!(fail_out.written, 37);
        assert_stream_writer_poisoned(sw, ZipError::Io(IoError::BrokenPipe), &src_arc, src_entry);

        // 3. copy_raw_entry failing mid-raw-payload write_bytes after LFH latches the I/O error.
        let mut sw = ZipStreamWriter::new();
        let mut fail_out = FailAfterWriter {
            written: 0,
            remaining: 30 + src_entry.name.len() + 3, // full LFH + 3 raw bytes
            err: IoError::StorageFull,
        };
        assert_eq!(
            sw.copy_raw_entry(&src_arc, src_entry, &mut fail_out),
            Err(ZipError::Io(IoError::StorageFull))
        );
        assert_stream_writer_poisoned(sw, ZipError::Io(IoError::StorageFull), &src_arc, src_entry);

        // 4. begin_deflated failing mid-LFH write_bytes latches the I/O error.
        let mut sw = ZipStreamWriter::new();
        let mut fail_out = FailAfterWriter {
            written: 0,
            remaining: 10,
            err: IoError::BrokenPipe,
        };
        assert_eq!(
            sw.begin_deflated("stream.bin", &mut fail_out),
            Err(ZipError::Io(IoError::BrokenPipe))
        );
        assert_stream_writer_poisoned(sw, ZipError::Io(IoError::BrokenPipe), &src_arc, src_entry);

        // 5. write_chunk failing inside deflater pump on ByteWrite error latches the I/O error.
        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        sw.begin_deflated("pump_io.bin", &mut out).unwrap();
        let mut fail_out = FailAfterWriter {
            written: 0,
            remaining: 4,
            err: IoError::BrokenPipe,
        };
        let mut state = 0xD1B5_4A32_D192_ED03u64;
        let mut chunk = vec![0u8; 8192];
        let mut hit = None;
        for _ in 0..64 {
            for b in &mut chunk {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                *b = state as u8;
            }
            if let Err(err) = sw.write_chunk(&chunk, &mut fail_out) {
                hit = Some(err);
                break;
            }
        }
        assert_eq!(hit, Some(ZipError::Io(IoError::BrokenPipe)));
        assert_stream_writer_poisoned(sw, ZipError::Io(IoError::BrokenPipe), &src_arc, src_entry);

        // 6. finish_entry failing inside pump flush on ByteWrite error latches the I/O error.
        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        sw.begin_deflated("finish_pump.bin", &mut out).unwrap();
        sw.write_chunk(b"hello", &mut out).unwrap();
        let mut fail_out = FailAfterWriter {
            written: 0,
            remaining: 0,
            err: IoError::BrokenPipe,
        };
        assert_eq!(
            sw.finish_entry(&mut fail_out),
            Err(ZipError::Io(IoError::BrokenPipe))
        );
        assert_stream_writer_poisoned(sw, ZipError::Io(IoError::BrokenPipe), &src_arc, src_entry);

        // 7. finish_entry failing in write_bytes(&dd, out) after pump succeeds latches the error
        //    (including IoError::OutOfMemory -> ZipError::OutOfMemory mapping).
        let mut ref_out = Vec::new();
        let mut ref_sw = ZipStreamWriter::new();
        ref_sw.begin_deflated("dd.bin", &mut ref_out).unwrap();
        ref_sw.write_chunk(b"hello", &mut ref_out).unwrap();
        let before_finish = ref_out.len();
        ref_sw.finish_entry(&mut ref_out).unwrap();
        let finish_bytes = ref_out.len() - before_finish;
        assert!(finish_bytes > 16);
        let compressed_flush_bytes = finish_bytes - 16;

        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        sw.begin_deflated("dd.bin", &mut out).unwrap();
        sw.write_chunk(b"hello", &mut out).unwrap();
        let mut fail_out = FailAfterWriter {
            written: 0,
            remaining: compressed_flush_bytes + 4, // flush succeeds, fails 4 bytes into 16-byte DD
            err: IoError::OutOfMemory,
        };
        assert_eq!(sw.finish_entry(&mut fail_out), Err(ZipError::OutOfMemory));
        assert_eq!(fail_out.written, compressed_flush_bytes + 4);
        assert_stream_writer_poisoned(sw, ZipError::OutOfMemory, &src_arc, src_entry);

        // 8. finish() implicitly calls finish_entry() when an entry is still active (success).
        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        sw.begin_deflated("implicit.txt", &mut out).unwrap();
        sw.write_chunk(b"implicit finish payload", &mut out)
            .unwrap();
        let total = sw.finish(&mut out).unwrap();
        assert_eq!(total, out.len() as u64);
        let imp_arc = ZipArchive::open(&out, ZipLimits::default()).unwrap();
        assert_eq!(
            imp_arc.read_entry_by_name("implicit.txt").unwrap().unwrap(),
            b"implicit finish payload"
        );

        // 9. finish() implicitly calling finish_entry() propagates I/O failure.
        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        sw.begin_deflated("implicit_fail.txt", &mut out).unwrap();
        sw.write_chunk(b"hello", &mut out).unwrap();
        let mut fail_out = FailAfterWriter {
            written: 0,
            remaining: 0,
            err: IoError::BrokenPipe,
        };
        assert_eq!(
            sw.finish(&mut fail_out),
            Err(ZipError::Io(IoError::BrokenPipe))
        );

        // 10. finish() failing mid-CD/EOCD in write_bytes(&cd, out) propagates I/O failure.
        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        sw.add_stored("cd.txt", b"hello", &mut out).unwrap();
        let mut fail_out = FailAfterWriter {
            written: 0,
            remaining: 10,
            err: IoError::StorageFull,
        };
        assert_eq!(
            sw.finish(&mut fail_out),
            Err(ZipError::Io(IoError::StorageFull))
        );
        assert_eq!(fail_out.written, 10);
    }

    #[test]
    fn stream_writer_rejects_empty_write_chunk_without_active_entry() {
        let mut out = Vec::new();
        let mut sw = ZipStreamWriter::new();
        // Before begin_deflated: rejected with Invalid and non-poisoning.
        assert_eq!(
            sw.write_chunk(&[], &mut out),
            Err(ZipError::Invalid("no active streaming ZIP entry"))
        );
        assert!(sw.err.is_none());

        // While active: empty write_chunk is a valid no-op.
        sw.begin_deflated("empty_chunk.txt", &mut out).unwrap();
        sw.write_chunk(&[], &mut out).unwrap();
        sw.write_chunk(b"ok", &mut out).unwrap();
        sw.write_chunk(&[], &mut out).unwrap();
        sw.finish_entry(&mut out).unwrap();

        // After finish_entry: rejected with Invalid and non-poisoning.
        assert_eq!(
            sw.write_chunk(&[], &mut out),
            Err(ZipError::Invalid("no active streaming ZIP entry"))
        );
        assert!(sw.err.is_none());

        sw.finish(&mut out).unwrap();
        let arc = ZipArchive::open(&out, ZipLimits::default()).unwrap();
        assert_eq!(
            arc.read_entry_by_name("empty_chunk.txt").unwrap().unwrap(),
            b"ok"
        );
    }

    #[test]
    fn zip_open_rejects_non_zip64_lfh_cd_size_mismatch() {
        let mut w = ZipWriter::new();
        w.add_deflated(
            "payload.txt",
            b"hello non-zip64 lfh vs cd size mismatch test payload repeated repeated!",
        )
        .unwrap();
        let valid = w.finish().unwrap();
        assert!(ZipArchive::open(&valid, ZipLimits::default()).is_ok());

        // Corrupt non-ZIP64 32-bit LFH comp_size (bytes 18..22).
        let mut bad_comp = valid.clone();
        let lfh_comp = u32::from_le_bytes(bad_comp[18..22].try_into().unwrap());
        bad_comp[18..22].copy_from_slice(&(lfh_comp ^ 1).to_le_bytes());
        assert_eq!(
            ZipArchive::open(&bad_comp, ZipLimits::default()).err(),
            Some(ZipError::Invalid("LFH/CD metadata mismatch"))
        );

        // Corrupt non-ZIP64 32-bit LFH uncomp_size (bytes 22..26).
        let mut bad_uncomp = valid.clone();
        let lfh_uncomp = u32::from_le_bytes(bad_uncomp[22..26].try_into().unwrap());
        bad_uncomp[22..26].copy_from_slice(&(lfh_uncomp ^ 1).to_le_bytes());
        assert_eq!(
            ZipArchive::open(&bad_uncomp, ZipLimits::default()).err(),
            Some(ZipError::Invalid("LFH/CD metadata mismatch"))
        );
    }

    fn make_empty_stored_blocks(non_final_blocks: usize, final_empty_block: bool) -> Vec<u8> {
        let mut raw = Vec::with_capacity((non_final_blocks + usize::from(final_empty_block)) * 5);
        for _ in 0..non_final_blocks {
            raw.extend_from_slice(&[0x00, 0x00, 0x00, 0xFF, 0xFF]);
        }
        if final_empty_block {
            raw.extend_from_slice(&[0x01, 0x00, 0x00, 0xFF, 0xFF]);
        }
        raw
    }

    fn make_stored_block_prefix_corrupt(payload_len: u16, empty_pad_blocks: usize) -> Vec<u8> {
        let len_le = payload_len.to_le_bytes();
        let nlen_le = (!payload_len).to_le_bytes();
        let mut raw = Vec::with_capacity(5 + usize::from(payload_len) + empty_pad_blocks * 5 + 1);
        raw.push(0x00); // BFINAL=0, BTYPE=00 (stored)
        raw.extend_from_slice(&len_le);
        raw.extend_from_slice(&nlen_le);
        raw.resize(raw.len() + usize::from(payload_len), b'A');
        for _ in 0..empty_pad_blocks {
            raw.extend_from_slice(&[0x00, 0x00, 0x00, 0xFF, 0xFF]);
        }
        raw.push(0x06); // BFINAL=0, BTYPE=11 (invalid/reserved)
        raw
    }

    fn make_custom_deflate_zip(
        name: &str,
        raw_deflate: &[u8],
        declared_uncomp: u32,
        declared_crc: u32,
    ) -> Vec<u8> {
        let mut w = ZipWriter::new();
        w.add_stored(name, raw_deflate).unwrap();
        let mut z = w.finish().unwrap();
        let cds = find_cd_positions(&z);
        z[8..10].copy_from_slice(&METHOD_DEFLATE.to_le_bytes());
        z[14..18].copy_from_slice(&declared_crc.to_le_bytes());
        z[22..26].copy_from_slice(&declared_uncomp.to_le_bytes());
        z[cds[0] + 10..cds[0] + 12].copy_from_slice(&METHOD_DEFLATE.to_le_bytes());
        z[cds[0] + 16..cds[0] + 20].copy_from_slice(&declared_crc.to_le_bytes());
        z[cds[0] + 24..cds[0] + 28].copy_from_slice(&declared_uncomp.to_le_bytes());
        z
    }

    fn make_multi_entry_empty_zip() -> Vec<u8> {
        let mut w = ZipWriter::new();
        w.add_stored("fill.bin", b"abcd").unwrap();
        w.add_stored("empty_store.bin", b"").unwrap();
        w.add_stored("empty_def.bin", &[0x03, 0x00]).unwrap();
        let mut z = w.finish().unwrap();
        let cds = find_cd_positions(&z);
        let lfh2 = u32::from_le_bytes(z[cds[2] + 42..cds[2] + 46].try_into().unwrap()) as usize;
        for (off, m, c, u) in [
            (lfh2, 8usize, 14usize, 22usize),
            (cds[2], 10usize, 16usize, 24usize),
        ] {
            z[off + m..off + m + 2].copy_from_slice(&METHOD_DEFLATE.to_le_bytes());
            z[off + c..off + c + 4].copy_from_slice(&0u32.to_le_bytes());
            z[off + u..off + u + 4].copy_from_slice(&0u32.to_le_bytes());
        }
        z
    }

    #[test]
    fn zip_inflate_entry_miniz_paths_and_monotonic_budget() {
        // 1. Valid inflate (multi-chunk > 8 KiB) succeeds and charges exact payload size.
        let (payload_len, level) = if cfg!(miri) {
            (8 * 1024 + 256, 1)
        } else {
            (12 * 1024, 6)
        };
        let payload: Vec<u8> = (0..payload_len).map(|i| (i % 251) as u8).collect();
        let mut raw_valid = Vec::new();
        compress_deflate_raw(&payload, level, &mut raw_valid).unwrap();
        let valid_crc = crc32_ieee(&payload);
        let valid_zip =
            make_custom_deflate_zip("ok.bin", &raw_valid, payload.len() as u32, valid_crc);
        let arc = ZipArchive::open(&valid_zip, ZipLimits::default()).unwrap();
        let entry = arc.find_entry("ok.bin").unwrap();
        let inflated = arc.inflate_entry_miniz(entry, usize::MAX).unwrap();
        assert_eq!(inflated, payload);
        assert_eq!(arc.cumulative_inflated.get(), payload.len());

        // 2. Declared-size overshoot returns Corrupt/Invalid("DEFLATE exceeded declared size")
        //    (not OutOfMemory) and monotonically charges `(declared_uncomp + 1).max(raw.len())`,
        //    matching native `stream_entry_with_carry`'s 1-byte overshoot probe.
        let small_payload = b"declared-size overshoot test payload repeated repeated repeated!";
        let mut raw_small = Vec::new();
        compress_deflate_raw(small_payload, level, &mut raw_small).unwrap();
        let small_crc = crc32_ieee(small_payload);
        let declared_small = 16usize;
        let overshoot_zip =
            make_custom_deflate_zip("over.bin", &raw_small, declared_small as u32, small_crc);
        let over_arc = ZipArchive::open(&overshoot_zip, ZipLimits::default()).unwrap();
        let over_entry = over_arc.find_entry("over.bin").unwrap();
        assert_eq!(
            over_arc.inflate_entry_miniz(over_entry, usize::MAX),
            Err(ZipError::Invalid("DEFLATE exceeded declared size"))
        );
        let first_charge = over_arc.cumulative_inflated.get();
        assert_eq!(first_charge, (declared_small + 1).max(raw_small.len()));
        #[cfg(all(not(target_family = "wasm"), not(miri)))]
        {
            let native_over_arc = ZipArchive::open(&overshoot_zip, ZipLimits::default()).unwrap();
            let native_over_entry = native_over_arc.find_entry("over.bin").unwrap();
            assert_eq!(
                native_over_arc.read_entry(native_over_entry),
                Err(ZipError::Invalid("DEFLATE exceeded declared size"))
            );
            assert_eq!(native_over_arc.cumulative_inflated.get(), first_charge);
        }

        // Overshoot where `declared_uncomp >= raw.len()` verifies the exact `+ 1` probe charge
        // matches native `stream_entry_with_carry` byte-for-byte.
        let declared_hi = small_payload.len() - 4;
        assert!(declared_hi >= raw_small.len());
        let overshoot_hi_zip =
            make_custom_deflate_zip("over.bin", &raw_small, declared_hi as u32, small_crc);
        let over_hi_arc = ZipArchive::open(&overshoot_hi_zip, ZipLimits::default()).unwrap();
        let over_hi_entry = over_hi_arc.find_entry("over.bin").unwrap();
        assert_eq!(
            over_hi_arc.inflate_entry_miniz(over_hi_entry, usize::MAX),
            Err(ZipError::Invalid("DEFLATE exceeded declared size"))
        );
        assert_eq!(over_hi_arc.cumulative_inflated.get(), declared_hi + 1);
        #[cfg(all(not(target_family = "wasm"), not(miri)))]
        {
            let native_hi_arc = ZipArchive::open(&overshoot_hi_zip, ZipLimits::default()).unwrap();
            let native_hi_entry = native_hi_arc.find_entry("over.bin").unwrap();
            assert_eq!(
                native_hi_arc.read_entry(native_hi_entry),
                Err(ZipError::Invalid("DEFLATE exceeded declared size"))
            );
            assert_eq!(
                native_hi_arc.cumulative_inflated.get(),
                over_hi_arc.cumulative_inflated.get()
            );
        }

        // Overshoot with declared_uncomp == 0 still charges raw.len() (> 0) monotonically.
        let overshoot_zero_zip = make_custom_deflate_zip("over0.bin", &raw_small, 0, small_crc);
        let over0_arc = ZipArchive::open(&overshoot_zero_zip, ZipLimits::default()).unwrap();
        let over0_entry = over0_arc.find_entry("over0.bin").unwrap();
        assert_eq!(
            over0_arc.inflate_entry_miniz(over0_entry, usize::MAX),
            Err(ZipError::Invalid("DEFLATE exceeded declared size"))
        );
        assert_eq!(over0_arc.cumulative_inflated.get(), raw_small.len());
        assert!(over0_arc.cumulative_inflated.get() > 0);
        #[cfg(all(not(target_family = "wasm"), not(miri)))]
        {
            let native_over0_arc =
                ZipArchive::open(&overshoot_zero_zip, ZipLimits::default()).unwrap();
            let native_over0_entry = native_over0_arc.find_entry("over0.bin").unwrap();
            assert_eq!(
                native_over0_arc.read_entry(native_over0_entry),
                Err(ZipError::Invalid("DEFLATE exceeded declared size"))
            );
            assert_eq!(
                native_over0_arc.cumulative_inflated.get(),
                over0_arc.cumulative_inflated.get()
            );
        }

        // 3. Declared-size underflow returns size mismatch and charges actual decoded bytes.
        let underflow_zip = make_custom_deflate_zip(
            "under.bin",
            &raw_small,
            (small_payload.len() + 10) as u32,
            small_crc,
        );
        let under_arc = ZipArchive::open(&underflow_zip, ZipLimits::default()).unwrap();
        let under_entry = under_arc.find_entry("under.bin").unwrap();
        assert_eq!(
            under_arc.inflate_entry_miniz(under_entry, usize::MAX),
            Err(ZipError::Invalid("ZIP entry size mismatches header"))
        );
        assert_eq!(under_arc.cumulative_inflated.get(), small_payload.len());

        // 4. Trailing bytes after valid DEFLATE stream rejected and budget monotonically charged.
        let mut raw_trailing = raw_small.clone();
        raw_trailing.push(0xAA);
        let trailing_zip = make_custom_deflate_zip(
            "trail.bin",
            &raw_trailing,
            small_payload.len() as u32,
            small_crc,
        );
        let trail_arc = ZipArchive::open(&trailing_zip, ZipLimits::default()).unwrap();
        let trail_entry = trail_arc.find_entry("trail.bin").unwrap();
        assert_eq!(
            trail_arc.inflate_entry_miniz(trail_entry, usize::MAX),
            Err(ZipError::Invalid("trailing bytes after deflate stream"))
        );
        assert_eq!(
            trail_arc.cumulative_inflated.get(),
            small_payload.len().max(raw_trailing.len())
        );

        // 5. CRC-32 mismatch rejected and budget charged.
        let bad_crc_zip = make_custom_deflate_zip(
            "crc.bin",
            &raw_small,
            small_payload.len() as u32,
            small_crc ^ 1,
        );
        let crc_arc = ZipArchive::open(&bad_crc_zip, ZipLimits::default()).unwrap();
        let crc_entry = crc_arc.find_entry("crc.bin").unwrap();
        assert_eq!(
            crc_arc.inflate_entry_miniz(crc_entry, usize::MAX),
            Err(ZipError::Invalid("ZIP entry CRC-32 mismatch"))
        );
        assert_eq!(crc_arc.cumulative_inflated.get(), small_payload.len());

        // 6. Corrupt DEFLATE producing 0 output bytes still charges raw.len() monotonically until
        //    cumulative budget is exhausted (LimitExceeded), and budget_cap is enforced up front.
        let corrupt_raw = [0xFFu8; 16];
        let corrupt_zip = make_custom_deflate_zip("bad.bin", &corrupt_raw, 32, 0);
        let limits = ZipLimits {
            max_uncompressed_bytes: 48,
            max_entries: 16,
        };
        let corrupt_arc = ZipArchive::open(&corrupt_zip, limits).unwrap();
        let corrupt_entry = corrupt_arc.find_entry("bad.bin").unwrap();

        // Tight per-call budget_cap < entry.uncomp_size fails up front with zero charge.
        assert_eq!(
            corrupt_arc.inflate_entry_miniz(corrupt_entry, 31),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(corrupt_arc.cumulative_inflated.get(), 0);

        // First corrupt call: 0 output bytes, charges raw.len() == 16 (remaining = 32).
        assert_eq!(
            corrupt_arc.inflate_entry_miniz(corrupt_entry, usize::MAX),
            Err(ZipError::Invalid("deflate inflate failed"))
        );
        assert_eq!(corrupt_arc.cumulative_inflated.get(), corrupt_raw.len());

        // Second corrupt call: charges another 16 (total = 32, remaining = 16 < 32).
        assert_eq!(
            corrupt_arc.inflate_entry_miniz(corrupt_entry, usize::MAX),
            Err(ZipError::Invalid("deflate inflate failed"))
        );
        assert_eq!(corrupt_arc.cumulative_inflated.get(), corrupt_raw.len() * 2);

        // Third call: remaining budget (16) < declared entry size (32) -> LimitExceeded.
        assert_eq!(
            corrupt_arc.inflate_entry_miniz(corrupt_entry, usize::MAX),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(corrupt_arc.cumulative_inflated.get(), corrupt_raw.len() * 2);

        // 7. Truncated empty stored blocks (0 output, large `raw`) charges `raw.len()`
        //    monotonically until budget is exhausted.
        let empty_blocks = if cfg!(miri) { 64 } else { 3200 };
        let trunc_empty_raw = make_empty_stored_blocks(empty_blocks, false);
        let trunc_empty_zip = make_custom_deflate_zip("trunc_empty.bin", &trunc_empty_raw, 1, 0);
        let trunc_limits = ZipLimits {
            max_uncompressed_bytes: trunc_empty_raw.len() * 2,
            max_entries: 16,
        };
        let trunc_arc = ZipArchive::open(&trunc_empty_zip, trunc_limits).unwrap();
        let trunc_entry = trunc_arc.find_entry("trunc_empty.bin").unwrap();
        assert_eq!(
            trunc_arc.inflate_entry_miniz(trunc_entry, usize::MAX),
            Err(ZipError::Invalid("deflate inflate failed"))
        );
        assert_eq!(trunc_arc.cumulative_inflated.get(), trunc_empty_raw.len());
        assert_eq!(
            trunc_arc.inflate_entry_miniz(trunc_entry, usize::MAX),
            Err(ZipError::Invalid("deflate inflate failed"))
        );
        assert_eq!(
            trunc_arc.cumulative_inflated.get(),
            trunc_empty_raw.len() * 2
        );
        assert_eq!(
            trunc_arc.inflate_entry_miniz(trunc_entry, usize::MAX),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );

        // 8. Trailing bytes after valid 0-output `[0x03, 0x00]` charges full `raw.len()`.
        let trailing_pad = if cfg!(miri) { 128 } else { 4096 };
        let mut zero_trailing_raw = Vec::with_capacity(2 + trailing_pad);
        zero_trailing_raw.extend_from_slice(&[0x03, 0x00]);
        zero_trailing_raw.resize(2 + trailing_pad, 0xAA);
        let zero_trailing_zip = make_custom_deflate_zip("zero_trail.bin", &zero_trailing_raw, 0, 0);
        let zero_trailing_arc = ZipArchive::open(&zero_trailing_zip, ZipLimits::default()).unwrap();
        let zero_trailing_entry = zero_trailing_arc.find_entry("zero_trail.bin").unwrap();
        assert_eq!(
            zero_trailing_arc.inflate_entry_miniz(zero_trailing_entry, usize::MAX),
            Err(ZipError::Invalid("trailing bytes after deflate stream"))
        );
        assert_eq!(
            zero_trailing_arc.cumulative_inflated.get(),
            zero_trailing_raw.len()
        );

        // 9. Multi-chunk `0 < total < raw.len()` corrupt stream (> 8 KiB decoded before error,
        //    padded with empty stored blocks so `raw.len() > total`) charges full `raw.len()`.
        let mc_total = 8 * 1024 + 64;
        let mc_pad_blocks = if cfg!(miri) { 64 } else { 1024 };
        let mc_raw = make_stored_block_prefix_corrupt(mc_total as u16, mc_pad_blocks);
        assert!(mc_raw.len() > mc_total);
        let mc_zip = make_custom_deflate_zip("mc.bin", &mc_raw, (mc_total + 512) as u32, 0);
        let mc_arc = ZipArchive::open(&mc_zip, ZipLimits::default()).unwrap();
        let mc_entry = mc_arc.find_entry("mc.bin").unwrap();
        assert_eq!(
            mc_arc.inflate_entry_miniz(mc_entry, usize::MAX),
            Err(ZipError::Invalid("deflate inflate failed"))
        );
        assert_eq!(mc_arc.cumulative_inflated.get(), mc_raw.len());

        // 10. `uncomp_size = 0` declared-size overshoot on a large-`raw` stream charges `raw.len()`.
        let mut over0_large_raw = make_empty_stored_blocks(empty_blocks, false);
        over0_large_raw.extend_from_slice(&[0x01, 0x01, 0x00, 0xFE, 0xFF, b'X']);
        let over0_large_zip = make_custom_deflate_zip("over0_large.bin", &over0_large_raw, 0, 0);
        let over0_large_arc = ZipArchive::open(&over0_large_zip, ZipLimits::default()).unwrap();
        let over0_large_entry = over0_large_arc.find_entry("over0_large.bin").unwrap();
        assert_eq!(
            over0_large_arc.inflate_entry_miniz(over0_large_entry, usize::MAX),
            Err(ZipError::Invalid("DEFLATE exceeded declared size"))
        );
        assert_eq!(
            over0_large_arc.cumulative_inflated.get(),
            over0_large_raw.len()
        );

        // 11. Post-inflate size mismatch and CRC-32 mismatch on 0-output large-`raw` valid
        //     DEFLATE streams still charge `raw.len()` monotonically.
        let zero_valid_raw = make_empty_stored_blocks(empty_blocks, true);
        let size_mismatch_zip = make_custom_deflate_zip("zero_size_bad.bin", &zero_valid_raw, 1, 0);
        let sm_limits = ZipLimits {
            max_uncompressed_bytes: zero_valid_raw.len() * 2,
            max_entries: 16,
        };
        let sm_arc = ZipArchive::open(&size_mismatch_zip, sm_limits).unwrap();
        let sm_entry = sm_arc.find_entry("zero_size_bad.bin").unwrap();
        assert_eq!(
            sm_arc.inflate_entry_miniz(sm_entry, usize::MAX),
            Err(ZipError::Invalid("ZIP entry size mismatches header"))
        );
        assert_eq!(sm_arc.cumulative_inflated.get(), zero_valid_raw.len());
        assert_eq!(
            sm_arc.inflate_entry_miniz(sm_entry, usize::MAX),
            Err(ZipError::Invalid("ZIP entry size mismatches header"))
        );
        assert_eq!(sm_arc.cumulative_inflated.get(), zero_valid_raw.len() * 2);
        assert_eq!(
            sm_arc.inflate_entry_miniz(sm_entry, usize::MAX),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );

        let crc_mismatch_zip = make_custom_deflate_zip("zero_crc_bad.bin", &zero_valid_raw, 0, 1);
        let cm_limits = ZipLimits {
            max_uncompressed_bytes: zero_valid_raw.len() * 2 - 1,
            max_entries: 16,
        };
        let cm_arc = ZipArchive::open(&crc_mismatch_zip, cm_limits).unwrap();
        let cm_entry = cm_arc.find_entry("zero_crc_bad.bin").unwrap();
        assert_eq!(
            cm_arc.inflate_entry_miniz(cm_entry, usize::MAX),
            Err(ZipError::Invalid("ZIP entry CRC-32 mismatch"))
        );
        assert_eq!(cm_arc.cumulative_inflated.get(), zero_valid_raw.len());
        // Tight per-call cap below `cumulative_inflated` rejects `uncomp_size == 0` immediately.
        assert_eq!(
            cm_arc.inflate_entry_miniz(cm_entry, zero_valid_raw.len() - 1),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(
            cm_arc.read_entry_bounded(cm_entry, zero_valid_raw.len() - 1),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(cm_arc.cumulative_inflated.get(), zero_valid_raw.len());
        assert_eq!(
            cm_arc.inflate_entry_miniz(cm_entry, usize::MAX),
            Err(ZipError::Invalid("ZIP entry CRC-32 mismatch"))
        );
        assert_eq!(cm_arc.cumulative_inflated.get(), zero_valid_raw.len() * 2);
        // Once `cumulative_inflated > max_uncompressed_bytes`, `uncomp_size == 0` is rejected.
        assert_eq!(
            cm_arc.inflate_entry_miniz(cm_entry, usize::MAX),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(
            cm_arc.read_entry_bounded(cm_entry, usize::MAX),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(cm_arc.cumulative_inflated.get(), zero_valid_raw.len() * 2);

        // 12. Valid `uncomp_size == 0` entries succeed at `used == cap` (including
        //     `max_uncompressed_bytes == 0`) and fail when `cumulative_inflated > budget_cap`.
        let zero_ok_zip = make_custom_deflate_zip("zero_ok.bin", &[0x03, 0x00], 0, 0);
        let zero_ok_arc = ZipArchive::open(
            &zero_ok_zip,
            ZipLimits {
                max_uncompressed_bytes: 0,
                max_entries: 16,
            },
        )
        .unwrap();
        let zero_ok_entry = zero_ok_arc.find_entry("zero_ok.bin").unwrap();
        assert_eq!(
            zero_ok_arc.inflate_entry_miniz(zero_ok_entry, 0),
            Ok(Vec::new())
        );
        assert_eq!(
            zero_ok_arc.read_entry_bounded(zero_ok_entry, 0),
            Ok(Vec::new())
        );
        assert_eq!(zero_ok_arc.cumulative_inflated.get(), 0);

        let multi_zip = make_multi_entry_empty_zip();
        let multi_arc = ZipArchive::open(
            &multi_zip,
            ZipLimits {
                max_uncompressed_bytes: 4,
                max_entries: 16,
            },
        )
        .unwrap();
        assert_eq!(
            multi_arc
                .read_entry(multi_arc.find_entry("fill.bin").unwrap())
                .unwrap(),
            b"abcd"
        );
        let empty_store = multi_arc.find_entry("empty_store.bin").unwrap();
        let empty_def = multi_arc.find_entry("empty_def.bin").unwrap();
        assert_eq!(multi_arc.read_entry(empty_store), Ok(Vec::new()));
        assert_eq!(multi_arc.inflate_entry_miniz(empty_def, 4), Ok(Vec::new()));
        assert_eq!(multi_arc.read_entry_bounded(empty_def, 4), Ok(Vec::new()));
        assert_eq!(
            multi_arc.read_entry_bounded(empty_store, 3),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(
            multi_arc.inflate_entry_miniz(empty_def, 3),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(
            multi_arc.read_entry_bounded(empty_def, 3),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(multi_arc.cumulative_inflated.get(), 4);
    }

    #[cfg(all(not(target_family = "wasm"), not(miri)))]
    #[test]
    fn zip_native_deflate_errors_charge_cumulative_budget() {
        // 1. Native DEFLATE stream that produces 200 output bytes (> raw.len()) before corrupting
        //    on a reserved block type (`BTYPE = 11`).
        let mut def = zlib_rs::Deflate::new(6, false, 15);
        let mut partial_raw = vec![0u8; 64];
        let status = def
            .compress(
                &[b'A'; 200],
                &mut partial_raw,
                zlib_rs::DeflateFlush::SyncFlush,
            )
            .unwrap();
        assert_eq!(status, zlib_rs::Status::Ok);
        partial_raw.truncate(def.total_out() as usize);
        partial_raw.push(0x06); // BFINAL=0, BTYPE=11 (invalid/reserved)
        assert!(partial_raw.len() < 200);

        let partial_zip = make_custom_deflate_zip("partial.bin", &partial_raw, 256, 0);
        let limits = ZipLimits {
            max_uncompressed_bytes: 550,
            max_entries: 16,
        };
        let arc = ZipArchive::open(&partial_zip, limits).unwrap();
        let entry = arc.find_entry("partial.bin").unwrap();

        // Call 1: produces 200 bytes before error -> charges 200 (remaining = 350 >= 256).
        assert_eq!(
            arc.read_entry(entry),
            Err(ZipError::Invalid("raw DEFLATE failed"))
        );
        assert_eq!(arc.cumulative_inflated.get(), 200);

        // Call 2: produces another 200 bytes before error -> charges 200 (total = 400, remaining = 150 < 256).
        assert_eq!(
            arc.read_entry(entry),
            Err(ZipError::Invalid("raw DEFLATE failed"))
        );
        assert_eq!(arc.cumulative_inflated.get(), 400);

        // Call 3: remaining budget (150) < declared entry size (256) -> LimitExceeded.
        assert_eq!(
            arc.read_entry(entry),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(arc.cumulative_inflated.get(), 400);

        // 2. Multi-chunk streaming inflate (`total > 0` before error): charges prior chunks plus
        //    the final failing chunk's produced bytes monotonically without double-charging `raw.len()`.
        let stream_arc = ZipArchive::open(&partial_zip, limits).unwrap();
        let stream_entry = stream_arc.find_entry("partial.bin").unwrap();
        for expected_total in [200usize, 400] {
            let res = stream_arc.stream_entry_with_carry::<ZipError, _>(
                stream_entry,
                usize::MAX,
                64,
                |ch, _| Ok(ControlFlow::Continue(ch.len())),
            );
            assert_eq!(res.err(), Some(ZipError::Invalid("raw DEFLATE failed")));
            assert_eq!(stream_arc.cumulative_inflated.get(), expected_total);
        }
        assert_eq!(
            stream_arc.read_entry(stream_entry),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(stream_arc.cumulative_inflated.get(), 400);

        // 3. 0-output corrupt DEFLATE stream still charges `raw.len()` monotonically until
        //    cumulative budget is exhausted (`LimitExceeded`), matching `inflate_entry_miniz`.
        let corrupt_raw = [0xFFu8; 16];
        let corrupt_zip = make_custom_deflate_zip("bad.bin", &corrupt_raw, 32, 0);
        let corrupt_limits = ZipLimits {
            max_uncompressed_bytes: 48,
            max_entries: 16,
        };
        let corrupt_arc = ZipArchive::open(&corrupt_zip, corrupt_limits).unwrap();
        let corrupt_entry = corrupt_arc.find_entry("bad.bin").unwrap();

        assert_eq!(
            corrupt_arc.read_entry_bounded(corrupt_entry, 31),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(corrupt_arc.cumulative_inflated.get(), 0);

        assert_eq!(
            corrupt_arc.read_entry(corrupt_entry),
            Err(ZipError::Invalid("raw DEFLATE failed"))
        );
        assert_eq!(corrupt_arc.cumulative_inflated.get(), corrupt_raw.len());

        assert_eq!(
            corrupt_arc.read_entry(corrupt_entry),
            Err(ZipError::Invalid("raw DEFLATE failed"))
        );
        assert_eq!(corrupt_arc.cumulative_inflated.get(), corrupt_raw.len() * 2);

        assert_eq!(
            corrupt_arc.read_entry(corrupt_entry),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(corrupt_arc.cumulative_inflated.get(), corrupt_raw.len() * 2);

        // 4. Truncated empty stored blocks (0 output, ~16 KiB `raw`) charges `raw.len()`
        //    monotonically until budget is exhausted.
        let trunc_empty_raw = make_empty_stored_blocks(3200, false);
        let trunc_empty_zip = make_custom_deflate_zip("trunc_empty.bin", &trunc_empty_raw, 1, 0);
        let trunc_limits = ZipLimits {
            max_uncompressed_bytes: trunc_empty_raw.len() * 2,
            max_entries: 16,
        };
        let trunc_arc = ZipArchive::open(&trunc_empty_zip, trunc_limits).unwrap();
        let trunc_entry = trunc_arc.find_entry("trunc_empty.bin").unwrap();
        assert_eq!(
            trunc_arc.read_entry(trunc_entry),
            Err(ZipError::Invalid("truncated DEFLATE"))
        );
        assert_eq!(trunc_arc.cumulative_inflated.get(), trunc_empty_raw.len());
        assert_eq!(
            trunc_arc.read_entry(trunc_entry),
            Err(ZipError::Invalid("truncated DEFLATE"))
        );
        assert_eq!(
            trunc_arc.cumulative_inflated.get(),
            trunc_empty_raw.len() * 2
        );
        assert_eq!(
            trunc_arc.read_entry(trunc_entry),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );

        // 5. Trailing bytes after valid 0-output `[0x03, 0x00]` charges full `raw.len()`.
        let mut zero_trailing_raw = Vec::with_capacity(2 + 4096);
        zero_trailing_raw.extend_from_slice(&[0x03, 0x00]);
        zero_trailing_raw.resize(2 + 4096, 0xAA);
        let zero_trailing_zip = make_custom_deflate_zip("zero_trail.bin", &zero_trailing_raw, 0, 0);
        let zero_trailing_arc = ZipArchive::open(&zero_trailing_zip, ZipLimits::default()).unwrap();
        let zero_trailing_entry = zero_trailing_arc.find_entry("zero_trail.bin").unwrap();
        assert_eq!(
            zero_trailing_arc.read_entry(zero_trailing_entry),
            Err(ZipError::Invalid("trailing bytes after DEFLATE stream"))
        );
        assert_eq!(
            zero_trailing_arc.cumulative_inflated.get(),
            zero_trailing_raw.len()
        );
        assert_eq!(
            zero_trailing_arc.read_entry(zero_trailing_entry),
            Err(ZipError::Invalid("trailing bytes after DEFLATE stream"))
        );
        assert_eq!(
            zero_trailing_arc.cumulative_inflated.get(),
            zero_trailing_raw.len() * 2
        );

        // 6. Multi-chunk `0 < total < raw.len()` corrupt error: charges full `raw.len()` across
        //    prior delivered chunks plus the failing chunk (`prod.max(raw.len() - total)`).
        //    With `max_carry = 64`, chunks 1..=3 deliver 192 bytes (`total = 192`); chunk 4
        //    produces the remaining 64 bytes, drains the empty stored blocks, and hits `0x06`
        //    inside the same `inf.decompress` call (`total + prod = 256 < mc_raw.len()`).
        let mc_total = 256usize;
        let mc_raw = make_stored_block_prefix_corrupt(mc_total as u16, 1024);
        assert!(mc_raw.len() > mc_total);
        let mc_zip = make_custom_deflate_zip("mc.bin", &mc_raw, 512, 0);
        let mc_limits = ZipLimits {
            max_uncompressed_bytes: mc_raw.len() * 2,
            max_entries: 16,
        };
        let mc_arc = ZipArchive::open(&mc_zip, mc_limits).unwrap();
        let mc_entry = mc_arc.find_entry("mc.bin").unwrap();
        for expected_total in [mc_raw.len(), mc_raw.len() * 2] {
            let mut delivered = 0usize;
            let res =
                mc_arc.stream_entry_with_carry::<ZipError, _>(mc_entry, usize::MAX, 64, |ch, _| {
                    delivered += ch.len();
                    Ok(ControlFlow::Continue(ch.len()))
                });
            assert_eq!(res.err(), Some(ZipError::Invalid("raw DEFLATE failed")));
            assert_eq!(delivered, mc_total - 64);
            assert_eq!(mc_arc.cumulative_inflated.get(), expected_total);
        }
        assert_eq!(
            mc_arc.read_entry(mc_entry),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );

        // 7. Declared-size overshoot (`uncomp_size = 0`, `0 < uncomp_size < raw.len()`, and
        //    `uncomp_size >= raw.len()`) charges `(uncomp_size + 1).max(raw.len())`, matching
        //    `inflate_entry_miniz` byte-for-byte.
        let mut over0_raw = make_empty_stored_blocks(3200, false);
        over0_raw.extend_from_slice(&[0x01, 0x01, 0x00, 0xFE, 0xFF, b'X']);
        let over0_zip = make_custom_deflate_zip("over0.bin", &over0_raw, 0, 0);
        let over0_arc = ZipArchive::open(&over0_zip, ZipLimits::default()).unwrap();
        let over0_entry = over0_arc.find_entry("over0.bin").unwrap();
        assert_eq!(
            over0_arc.read_entry(over0_entry),
            Err(ZipError::Invalid("DEFLATE exceeded declared size"))
        );
        assert_eq!(over0_arc.cumulative_inflated.get(), over0_raw.len());
        let miniz_over0_arc = ZipArchive::open(&over0_zip, ZipLimits::default()).unwrap();
        let miniz_over0_entry = miniz_over0_arc.find_entry("over0.bin").unwrap();
        assert_eq!(
            miniz_over0_arc.inflate_entry_miniz(miniz_over0_entry, usize::MAX),
            Err(ZipError::Invalid("DEFLATE exceeded declared size"))
        );
        assert_eq!(
            miniz_over0_arc.cumulative_inflated.get(),
            over0_arc.cumulative_inflated.get()
        );

        let mut over_mid_raw = make_empty_stored_blocks(3200, false);
        over_mid_raw.extend_from_slice(&[0x01, 0x20, 0x00, 0xDF, 0xFF]);
        over_mid_raw.resize(over_mid_raw.len() + 32, b'Y');
        let over_mid_zip = make_custom_deflate_zip("over_mid.bin", &over_mid_raw, 16, 0);
        let over_mid_arc = ZipArchive::open(&over_mid_zip, ZipLimits::default()).unwrap();
        let over_mid_entry = over_mid_arc.find_entry("over_mid.bin").unwrap();
        assert_eq!(
            over_mid_arc.read_entry(over_mid_entry),
            Err(ZipError::Invalid("DEFLATE exceeded declared size"))
        );
        assert_eq!(over_mid_arc.cumulative_inflated.get(), over_mid_raw.len());
        let miniz_mid_arc = ZipArchive::open(&over_mid_zip, ZipLimits::default()).unwrap();
        let miniz_mid_entry = miniz_mid_arc.find_entry("over_mid.bin").unwrap();
        assert_eq!(
            miniz_mid_arc.inflate_entry_miniz(miniz_mid_entry, usize::MAX),
            Err(ZipError::Invalid("DEFLATE exceeded declared size"))
        );
        assert_eq!(
            miniz_mid_arc.cumulative_inflated.get(),
            over_mid_arc.cumulative_inflated.get()
        );

        let mut over_hi_raw = Vec::new();
        compress_deflate_raw(&[b'Z'; 128], 6, &mut over_hi_raw).unwrap();
        let declared_hi = 64usize;
        assert!(declared_hi > over_hi_raw.len());
        let over_hi_zip = make_custom_deflate_zip("over.bin", &over_hi_raw, declared_hi as u32, 0);
        let over_hi_arc = ZipArchive::open(&over_hi_zip, ZipLimits::default()).unwrap();
        let over_hi_entry = over_hi_arc.find_entry("over.bin").unwrap();
        assert_eq!(
            over_hi_arc.read_entry(over_hi_entry),
            Err(ZipError::Invalid("DEFLATE exceeded declared size"))
        );
        assert_eq!(over_hi_arc.cumulative_inflated.get(), declared_hi + 1);
        let miniz_hi_arc = ZipArchive::open(&over_hi_zip, ZipLimits::default()).unwrap();
        let miniz_hi_entry = miniz_hi_arc.find_entry("over.bin").unwrap();
        assert_eq!(
            miniz_hi_arc.inflate_entry_miniz(miniz_hi_entry, usize::MAX),
            Err(ZipError::Invalid("DEFLATE exceeded declared size"))
        );
        assert_eq!(
            miniz_hi_arc.cumulative_inflated.get(),
            over_hi_arc.cumulative_inflated.get()
        );

        // 8. Post-inflate size mismatch and CRC-32 mismatch on 0-output large-`raw` valid
        //    DEFLATE streams charge full `raw.len()` monotonically.
        let zero_valid_raw = make_empty_stored_blocks(3200, true);
        let size_mismatch_zip = make_custom_deflate_zip("zero_size_bad.bin", &zero_valid_raw, 1, 0);
        let sm_limits = ZipLimits {
            max_uncompressed_bytes: zero_valid_raw.len() * 2,
            max_entries: 16,
        };
        let sm_arc = ZipArchive::open(&size_mismatch_zip, sm_limits).unwrap();
        let sm_entry = sm_arc.find_entry("zero_size_bad.bin").unwrap();
        assert_eq!(
            sm_arc.read_entry(sm_entry),
            Err(ZipError::Invalid("ZIP entry size mismatches header"))
        );
        assert_eq!(sm_arc.cumulative_inflated.get(), zero_valid_raw.len());
        assert_eq!(
            sm_arc.read_entry(sm_entry),
            Err(ZipError::Invalid("ZIP entry size mismatches header"))
        );
        assert_eq!(sm_arc.cumulative_inflated.get(), zero_valid_raw.len() * 2);
        assert_eq!(
            sm_arc.read_entry(sm_entry),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );

        let crc_mismatch_zip = make_custom_deflate_zip("zero_crc_bad.bin", &zero_valid_raw, 0, 1);
        let cm_limits = ZipLimits {
            max_uncompressed_bytes: zero_valid_raw.len() * 2 - 1,
            max_entries: 16,
        };
        let cm_arc = ZipArchive::open(&crc_mismatch_zip, cm_limits).unwrap();
        let cm_entry = cm_arc.find_entry("zero_crc_bad.bin").unwrap();
        assert_eq!(
            cm_arc.read_entry(cm_entry),
            Err(ZipError::Invalid("ZIP entry CRC-32 mismatch"))
        );
        assert_eq!(cm_arc.cumulative_inflated.get(), zero_valid_raw.len());
        // Tight per-call cap below `cumulative_inflated` rejects `uncomp_size == 0` immediately.
        assert_eq!(
            cm_arc.read_entry_bounded(cm_entry, zero_valid_raw.len() - 1),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(cm_arc.cumulative_inflated.get(), zero_valid_raw.len());
        assert_eq!(
            cm_arc.read_entry(cm_entry),
            Err(ZipError::Invalid("ZIP entry CRC-32 mismatch"))
        );
        assert_eq!(cm_arc.cumulative_inflated.get(), zero_valid_raw.len() * 2);
        // Once `cumulative_inflated > max_uncompressed_bytes`, `uncomp_size == 0` is rejected.
        assert_eq!(
            cm_arc.read_entry(cm_entry),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(
            cm_arc.read_entry_bounded(cm_entry, usize::MAX),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(cm_arc.cumulative_inflated.get(), zero_valid_raw.len() * 2);

        // 9. Valid `uncomp_size == 0` entries succeed at `used == cap` (including
        //    `max_uncompressed_bytes == 0`) and fail when `cumulative_inflated > budget_cap`.
        let zero_ok_zip = make_custom_deflate_zip("zero_ok.bin", &[0x03, 0x00], 0, 0);
        let zero_ok_arc = ZipArchive::open(
            &zero_ok_zip,
            ZipLimits {
                max_uncompressed_bytes: 0,
                max_entries: 16,
            },
        )
        .unwrap();
        let zero_ok_entry = zero_ok_arc.find_entry("zero_ok.bin").unwrap();
        assert_eq!(zero_ok_arc.read_entry(zero_ok_entry), Ok(Vec::new()));
        assert_eq!(
            zero_ok_arc.read_entry_bounded(zero_ok_entry, 0),
            Ok(Vec::new())
        );
        assert_eq!(zero_ok_arc.cumulative_inflated.get(), 0);

        let multi_zip = make_multi_entry_empty_zip();
        let multi_arc = ZipArchive::open(
            &multi_zip,
            ZipLimits {
                max_uncompressed_bytes: 4,
                max_entries: 16,
            },
        )
        .unwrap();
        assert_eq!(
            multi_arc
                .read_entry(multi_arc.find_entry("fill.bin").unwrap())
                .unwrap(),
            b"abcd"
        );
        let empty_store = multi_arc.find_entry("empty_store.bin").unwrap();
        let empty_def = multi_arc.find_entry("empty_def.bin").unwrap();
        assert_eq!(multi_arc.read_entry(empty_store), Ok(Vec::new()));
        assert_eq!(multi_arc.read_entry(empty_def), Ok(Vec::new()));
        assert_eq!(multi_arc.read_entry_bounded(empty_def, 4), Ok(Vec::new()));
        assert_eq!(
            multi_arc.read_entry_bounded(empty_store, 3),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(
            multi_arc.read_entry_bounded(empty_def, 3),
            Err(ZipError::LimitExceeded("ZIP exceeds decompression budget"))
        );
        assert_eq!(multi_arc.cumulative_inflated.get(), 4);
    }
}
