//! Streaming Apache Parquet 2.x writer implementing [`crate::model::write::FormatBatchWriter`]
//! directly over [`crate::host::ByteWrite`] in bounded `O(row_group)` RAM
//! (`no_std + alloc`, `#![forbid(unsafe_code)]`, zero global state).
//!
//! Emits standard `PAR1`-framed Parquet files with Thrift `TCompactProtocol` metadata, DataPage v1,
//! `PLAIN` and `RLE_DICTIONARY` encodings, Hybrid RLE definition levels, NaN-safe column & page
//! Min/Max statistics, Page Index (`ColumnIndex` + `OffsetIndex`), and `UNCOMPRESSED` / `SNAPPY` /
//! `GZIP` / `ZSTD` page compression.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;

use crate::host::ByteWrite;
use crate::model::columnar::encoding::{
    MAX_BOUND_PREFIX, bit_width_u32, encode_rle_hybrid, encode_rle_hybrid_u8, truncate_max_stack,
    truncate_min, write_uleb128, write_zigzag_i64,
};
use crate::model::columnar::hash::hash_bytes;
use crate::model::columnar::{
    BufferBacking, ColumnData, ColumnVector, LogicalType, ScalarValue, StringView, TimeUnit,
    ValidityBitmap, VectorBatch, frame_variant_into,
};
use crate::model::facts::FactMask;
use crate::model::format::FormatId;
use crate::model::write::{
    BatchChunkBuilder, DEFAULT_MAX_ROW_GROUP_BYTES, EncodedChunk, FormatBatchWriter, WriteError,
    WriteOptions, WriteReport,
};

use super::encoding::{
    encode_byte_stream_split, encode_delta_binary_packed_i32, encode_delta_binary_packed_i64,
};
use super::thrift::{CompressionCodec, Encoding, PageType, PhysicalType, RepetitionType};

const MAX_WRITE_DEPTH: usize = 128;

const MAX_DICT_ENTRIES: usize = 262_144;
const MAX_DICT_BYTES: usize = 1024 * 1024;
const MAX_STAT_BYTES: usize = MAX_BOUND_PREFIX;
const DICT_HASH_SEED: u64 = 0x5041_5251_5545_5431;
const MISMATCH: WriteError = WriteError::UnsupportedValue("Parquet column type mismatch");

#[inline]
fn to_i32(v: usize, msg: &'static str) -> Result<i32, WriteError> {
    i32::try_from(v).map_err(|_| WriteError::UnsupportedValue(msg))
}

/// Configuration options for [`ParquetBatchWriter`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParquetWriteOptions {
    /// Maximum rows buffered per row group before flushing (default `65_536`).
    pub row_group_rows: usize,
    /// Target rows per data page within a row group (default `20_000`).
    pub page_rows: usize,
    /// Page compression codec (`Uncompressed`, `Snappy`, `Gzip`, or `Zstd`; default `Snappy`).
    pub compression: CompressionCodec,
    /// Enable automatic `RLE_DICTIONARY` encoding with fallback to `PLAIN` (default `true`).
    pub dictionary_encoding: bool,
    /// Emit Parquet Page Index (`ColumnIndex` and `OffsetIndex`) for page-level pruning (default `true`).
    pub write_page_index: bool,
    /// Maximum approximate buffered row-group memory before early flush (`64 MiB` default).
    pub max_row_group_bytes: usize,
    /// Optional zero-based column indices whose [`LogicalType::Float64`] values should be stored
    /// physically as 32-bit IEEE-754 `FLOAT` (`PhysicalType::Float`) instead of `DOUBLE`.
    pub float32_columns: Vec<usize>,
    /// Optional zero-based column indices whose `LogicalType::List(Struct([key, value]))` columns
    /// should be written as Parquet `MAP` (`key_value.{key, value}`) instead of `LIST<STRUCT>`.
    pub map_columns: Vec<usize>,
    /// Emit Parquet `DATA_PAGE_V2` pages instead of `DATA_PAGE` (V1) (default `false`).
    pub data_page_v2: bool,
    /// Encode integer columns (`Int32`, `Int64`, `UInt64`, `Date32`, `Timestamp64`, and
    /// 32/64-bit `Decimal`) using `DELTA_BINARY_PACKED` (default `false`).
    pub delta_binary_packed: bool,
    /// Encode `Float32`/`Float64` columns using `BYTE_STREAM_SPLIT` (default `false`).
    pub byte_stream_split: bool,
}

impl Default for ParquetWriteOptions {
    #[inline]
    fn default() -> Self {
        Self {
            row_group_rows: 65_536,
            page_rows: 20_000,
            compression: CompressionCodec::Snappy,
            dictionary_encoding: true,
            write_page_index: true,
            max_row_group_bytes: DEFAULT_MAX_ROW_GROUP_BYTES,
            float32_columns: Vec::new(),
            map_columns: Vec::new(),
            data_page_v2: false,
            delta_binary_packed: false,
            byte_stream_split: false,
        }
    }
}

// Minimal Thrift Compact Protocol (TCompactProtocol) encoder tracking `last_field_id`.

const CT_TRUE: u8 = 1;
const CT_FALSE: u8 = 2;
const CT_BYTE: u8 = 3;
const CT_I16: u8 = 4;
const CT_I32: u8 = 5;
const CT_I64: u8 = 6;
const CT_BIN: u8 = 8;
const CT_LIST: u8 = 9;
const CT_STRUCT: u8 = 12;

#[derive(Default)]
struct Cw(Vec<u8>, i16);

impl Cw {
    fn zz(&mut self, v: i64) {
        write_zigzag_i64(v, &mut self.0);
    }
    fn hdr(&mut self, fid: i16, ct: u8) {
        let d = fid - self.1;
        if (1..=15).contains(&d) {
            self.0.push(((d as u8) << 4) | ct);
        } else {
            self.0.push(ct);
            self.zz(i64::from(fid));
        }
        self.1 = fid;
    }
    fn fi(&mut self, fid: i16, ct: u8, v: i64) {
        self.hdr(fid, ct);
        self.zz(v);
    }
    fn f32(&mut self, fid: i16, v: i32) {
        self.fi(fid, CT_I32, i64::from(v));
    }
    fn f64(&mut self, fid: i16, v: i64) {
        self.fi(fid, CT_I64, v);
    }
    fn bin(&mut self, b: &[u8]) {
        write_uleb128(b.len() as u64, &mut self.0);
        self.0.extend_from_slice(b);
    }
    fn fbin(&mut self, fid: i16, b: &[u8]) {
        self.hdr(fid, CT_BIN);
        self.bin(b);
    }
    fn flist(&mut self, fid: i16, ct: u8, n: usize) {
        self.hdr(fid, CT_LIST);
        self.0
            .push((if n < 15 { (n as u8) << 4 } else { 0xF0 }) | ct);
        if n >= 15 {
            write_uleb128(n as u64, &mut self.0);
        }
    }
    fn elem(&mut self, f: impl FnOnce(&mut Self)) {
        let saved = core::mem::replace(&mut self.1, 0);
        f(self);
        self.0.push(0);
        self.1 = saved;
    }
    fn fstruct(&mut self, fid: i16, f: impl FnOnce(&mut Self)) {
        self.hdr(fid, CT_STRUCT);
        self.elem(f);
    }
    fn finish(mut self) -> Vec<u8> {
        self.0.push(0);
        self.0
    }
}

// Pure no_std + alloc compression codecs (UNCOMPRESSED, SNAPPY, GZIP, ZSTD).
use crate::io::compress::{
    compress_snappy_fixed8, compress_snappy_parts, compress_snappy_varbytes,
};

#[cfg(all(test, feature = "io-zstd"))]
pub(super) use crate::io::compress::compress_zstd_pure_rust as compress_zstd_pure_rust_for_test;

fn compress_page<'a>(
    codec: CompressionCodec,
    src: &'a [u8],
    out: &'a mut Vec<u8>,
) -> Result<&'a [u8], WriteError> {
    to_i32(src.len(), "Parquet page > 2 GiB")?;
    match codec {
        CompressionCodec::Uncompressed => return Ok(src),
        CompressionCodec::Snappy => {
            let n = compress_snappy_parts::<1>(&[], src, out);
            return Ok(&out[..n]);
        }
        #[cfg(feature = "io-gzip")]
        CompressionCodec::Gzip => {
            crate::io::compress::compress_block(crate::io::compress::Codec::Gzip, src, out)
                .map_err(|_| WriteError::UnsupportedValue("Gzip compression failed"))?;
        }
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        CompressionCodec::Zstd => {
            *out = zstd::bulk::compress(src, 3)
                .map_err(|_| WriteError::UnsupportedValue("Zstd compression failed"))?;
        }
        #[cfg(all(
            feature = "io-zstd",
            not(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))
        ))]
        CompressionCodec::Zstd => crate::io::compress::compress_zstd_pure_rust(src, out),
        _ => return Err(WriteError::BadOption("unsupported Parquet codec")),
    }
    Ok(out)
}

// Column schema mapping, statistics, and page accumulator.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ColKind {
    Bool,
    Int32,
    Int64,
    UInt64,
    Float32,
    Float64,
    Date32,
    Timestamp64 { unit: TimeUnit, tz_id: u16 },
    Decimal { w: u8, p: u8, s: i8 },
    Utf8,
    Binary,
    Variant,
    Null,
}

impl ColKind {
    fn from_logical(lt: &LogicalType, as_f32: bool) -> Result<Self, WriteError> {
        use LogicalType as L;
        Ok(match *lt.unwrap_dict() {
            L::Null => Self::Null,
            L::Bool => Self::Bool,
            L::Int32 => Self::Int32,
            L::Int64 => Self::Int64,
            L::UInt64 => Self::UInt64,
            L::Float64 if as_f32 => Self::Float32,
            L::Float64 => Self::Float64,
            L::Date32 => Self::Date32,
            L::Timestamp64 { unit, tz_id } => Self::Timestamp64 { unit, tz_id },
            L::Decimal {
                precision: p,
                scale: s,
            } if p > 0 && p <= 38 && s >= 0 && (s as u8) <= p => Self::Decimal {
                w: if p <= 9 {
                    4
                } else if p <= 18 {
                    8
                } else {
                    16
                },
                p,
                s,
            },
            L::Utf8 => Self::Utf8,
            L::Binary => Self::Binary,
            L::Variant => Self::Variant,
            _ => {
                return Err(WriteError::UnsupportedValue(
                    "unsupported Parquet column type",
                ));
            }
        })
    }

    const fn physical(self) -> PhysicalType {
        match self {
            Self::Bool => PhysicalType::Boolean,
            Self::Int32 | Self::Date32 | Self::Decimal { w: 4, .. } | Self::Null => {
                PhysicalType::Int32
            }
            Self::Int64 | Self::UInt64 | Self::Timestamp64 { .. } | Self::Decimal { w: 8, .. } => {
                PhysicalType::Int64
            }
            Self::Float32 => PhysicalType::Float,
            Self::Float64 => PhysicalType::Double,
            Self::Decimal { .. } => PhysicalType::FixedLenByteArray,
            Self::Utf8 | Self::Binary | Self::Variant => PhysicalType::ByteArray,
        }
    }

    fn cmp_stat(self, a: &[u8], b: &[u8]) -> Ordering {
        macro_rules! c {
            ($t:ty, $f:ident, $m:ident) => {
                <$t>::$f(a.try_into().unwrap()).$m(&<$t>::$f(b.try_into().unwrap()))
            };
        }
        match self {
            Self::Bool => a[0].cmp(&b[0]),
            Self::Int32 | Self::Date32 | Self::Decimal { w: 4, .. } | Self::Null => {
                c!(i32, from_le_bytes, cmp)
            }
            Self::Int64 | Self::Timestamp64 { .. } | Self::Decimal { w: 8, .. } => {
                c!(i64, from_le_bytes, cmp)
            }
            Self::UInt64 => c!(u64, from_le_bytes, cmp),
            Self::Float32 => c!(f32, from_le_bytes, total_cmp),
            Self::Float64 => c!(f64, from_le_bytes, total_cmp),
            Self::Decimal { .. } => c!(i128, from_be_bytes, cmp),
            Self::Utf8 | Self::Binary | Self::Variant => a.cmp(b),
        }
    }
}

#[derive(Debug, Clone, Default)]
struct StatTracker {
    min: Option<Vec<u8>>,
    max: Option<Vec<u8>>,
    null_count: i64,
    bounds_invalid: bool,
    has_nan: bool,
}

impl StatTracker {
    fn set(&mut self, lo: &[u8], hi: &[u8]) {
        (self.min, self.max) = (Some(lo.to_vec()), Some(hi.to_vec()));
    }
    fn update(&mut self, kind: ColKind, lo: &[u8], hi: &[u8]) {
        for (slot, val, want) in [
            (&mut self.min, lo, Ordering::Less),
            (&mut self.max, hi, Ordering::Greater),
        ] {
            if slot
                .as_deref()
                .is_none_or(|c| kind.cmp_stat(val, c) == want)
            {
                let b = slot.get_or_insert_with(Vec::new);
                b.clear();
                b.extend_from_slice(val);
            }
        }
    }
    fn merge_from(&mut self, kind: ColKind, o: &StatTracker) {
        self.null_count += o.null_count;
        self.has_nan |= o.has_nan;
        if matches!(kind, ColKind::Utf8 | ColKind::Binary | ColKind::Variant)
            && (self.bounds_invalid || o.bounds_invalid)
        {
            (self.min, self.max, self.bounds_invalid) = (None, None, true);
        } else if let Some(lo) = &o.min {
            self.update(kind, lo, o.max.as_deref().unwrap_or(lo));
            self.bounds_invalid = false;
        } else {
            self.bounds_invalid |= o.bounds_invalid && self.min.is_none();
        }
    }
}

#[inline(always)]
fn cmp_short_bytes(a: &[u8], b: &[u8]) -> Ordering {
    let mut i = 0usize;
    let m = a.len().min(b.len());
    while i + 8 <= m {
        let wa = u64::from_be_bytes(a[i..i + 8].try_into().unwrap());
        let wb = u64::from_be_bytes(b[i..i + 8].try_into().unwrap());
        if wa != wb {
            return wa.cmp(&wb);
        }
        i += 8;
    }
    while i < m {
        if a[i] != b[i] {
            return a[i].cmp(&b[i]);
        }
        i += 1;
    }
    a.len().cmp(&b.len())
}

/// Column-major zero-allocation page statistics over `buf[start..start + n_valid]`.
fn compute_page_stats(
    buf: &ColBuffer,
    kind: ColKind,
    start: usize,
    n_valid: usize,
    null_count: i64,
) -> StatTracker {
    use ColKind as K;
    let mut st = StatTracker {
        null_count,
        ..StatTracker::default()
    };
    if n_valid == 0 {
        return st;
    }
    macro_rules! scan_i {
        ($s:expr, $n:expr, $t:ty, $f:ident, $to:ident) => {{
            let mut it = $s.as_chunks::<$n>().0.iter();
            let x0 = <$t>::$f(*it.next().unwrap());
            let (l, h) = it.fold((x0, x0), |(l, h), &c| {
                let v = <$t>::$f(c);
                (l.min(v), h.max(v))
            });
            st.set(&l.$to(), &h.$to());
        }};
    }
    macro_rules! scan_f {
        ($s:expr, $w:expr, $t:ty) => {{
            let (mut lo, mut hi, mut has_nan) = (<$t>::INFINITY, <$t>::NEG_INFINITY, false);
            for &ch in $s.as_chunks::<$w>().0 {
                let f = <$t>::from_le_bytes(ch);
                (has_nan, lo, hi) = (has_nan | f.is_nan(), lo.min(f), hi.max(f));
            }
            st.has_nan = has_nan;
            if lo <= hi {
                st.set(
                    &(if lo == 0.0 { -0.0 } else { lo }).to_le_bytes(),
                    &(if hi == 0.0 { 0.0 } else { hi }).to_le_bytes(),
                );
            } else {
                st.bounds_invalid = has_nan;
            }
        }};
    }
    match buf {
        ColBuffer::Fixed { width: w, data } => {
            let s = &data[start * *w..(start + n_valid) * *w];
            match kind {
                K::Bool => st.set(
                    &[u8::from(!s.contains(&0))],
                    &[u8::from(s.iter().any(|&b| b != 0))],
                ),
                K::Int32 | K::Date32 | K::Decimal { w: 4, .. } => {
                    scan_i!(s, 4, i32, from_le_bytes, to_le_bytes)
                }
                K::Int64 | K::Timestamp64 { .. } | K::Decimal { w: 8, .. } => {
                    scan_i!(s, 8, i64, from_le_bytes, to_le_bytes)
                }
                K::UInt64 => scan_i!(s, 8, u64, from_le_bytes, to_le_bytes),
                K::Float32 => scan_f!(s, 4, f32),
                K::Float64 => scan_f!(s, 8, f64),
                K::Decimal { .. } => scan_i!(s, 16, i128, from_be_bytes, to_be_bytes),
                _ => {}
            }
        }
        ColBuffer::VarBytes { data, offsets } => {
            let mut prev = offsets[start] as usize;
            let (mut lo, mut hi) = (
                &data[prev + 4..offsets[start + 1] as usize],
                &data[prev + 4..offsets[start + 1] as usize],
            );
            for (k, &end_u32) in offsets[start + 1..=start + n_valid].iter().enumerate() {
                let s = &data[prev + 4..end_u32 as usize];
                prev = end_u32 as usize;
                if s.len() > MAX_STAT_BYTES {
                    if k > 0 {
                        st.set(lo, hi);
                    }
                    let is_utf8 = kind == ColKind::Utf8;
                    let mut smax = [0u8; MAX_BOUND_PREFIX];
                    for w in offsets[start + k..=start + n_valid].windows(2) {
                        let raw = &data[w[0] as usize + 4..w[1] as usize];
                        if raw.len() <= MAX_STAT_BYTES {
                            st.update(kind, raw, raw);
                        } else if let Some((hi_len, _)) =
                            truncate_max_stack(raw, is_utf8, &mut smax)
                        {
                            let (lo, _) = truncate_min(raw, is_utf8);
                            st.update(kind, lo, &smax[..hi_len]);
                        } else {
                            (st.min, st.max, st.bounds_invalid) = (None, None, true);
                            break;
                        }
                    }
                    return st;
                }
                if cmp_short_bytes(s, lo) == Ordering::Less {
                    lo = s;
                } else if cmp_short_bytes(s, hi) == Ordering::Greater {
                    hi = s;
                }
            }
            st.set(lo, hi);
        }
        ColBuffer::VarDict(vd) => {
            let is_utf8 = kind == ColKind::Utf8;
            let mut smax = [0u8; MAX_BOUND_PREFIX];
            for &code in &vd.indices[start..start + n_valid] {
                let ent = &vd.entries[code as usize];
                let raw =
                    &vd.plain_bytes[ent.off as usize + 4..ent.off as usize + 4 + ent.len as usize];
                if raw.len() <= MAX_STAT_BYTES {
                    st.update(kind, raw, raw);
                } else if let Some((hi_len, _)) = truncate_max_stack(raw, is_utf8, &mut smax) {
                    let (lo, _) = truncate_min(raw, is_utf8);
                    st.update(kind, lo, &smax[..hi_len]);
                } else {
                    (st.min, st.max, st.bounds_invalid) = (None, None, true);
                    break;
                }
            }
        }
    }
    st
}

const DICT_PROBE_ROWS: usize = 256;
const DICT_FIB: u64 = 0x9E37_79B9_7F4A_7C15;

#[inline(always)]
fn ld8_le(b: &[u8]) -> u64 {
    u64::from_le_bytes(b.try_into().unwrap())
}

#[inline(always)]
fn hash_inline_view(w0: u64, w1: u64) -> usize {
    (((w0.rotate_left(32) ^ w0 ^ w1.rotate_left(17)).wrapping_mul(DICT_FIB)) >> 32) as usize
}

#[inline(always)]
fn hash_outline16(len: usize, w0: u64, w1: u64) -> usize {
    (((w0 ^ w1.rotate_left(17) ^ (len as u64)).wrapping_mul(DICT_FIB)) >> 32) as usize
}

#[inline(always)]
fn hash_outline_long(len: usize, w0: u64, w1: u64, mid: u64) -> usize {
    (((w0 ^ w1.rotate_left(17) ^ mid.rotate_left(33) ^ (len as u64)).wrapping_mul(DICT_FIB)) >> 32)
        as usize
}

#[derive(Debug, Clone, Copy)]
#[repr(C)]
struct DictSlot {
    w0: u64,
    w1: u64,
    len: u32,
    code: u32,
    off: u32,
    _pad: u32,
}

impl DictSlot {
    const EMPTY: Self = Self {
        w0: u64::MAX,
        w1: 0,
        len: u32::MAX,
        code: u32::MAX,
        off: 0,
        _pad: 0,
    };
}

#[derive(Debug, Clone, Copy)]
struct VarDictEntry {
    len: u32,
    off: u32,
}

#[derive(Debug, Clone, Default)]
struct VarDictBuilder {
    slots: Vec<DictSlot>,
    entries: Vec<VarDictEntry>,
    plain_bytes: Vec<u8>,
    indices: Vec<u32>,
}

#[cold]
fn vd_rehash(slots: &mut Vec<DictSlot>, plain_bytes: &[u8]) {
    let old = core::mem::take(slots);
    let nc = old.len() * 2;
    slots.resize(nc, DictSlot::EMPTY);
    let mask = nc - 1;
    for s in old {
        if s.code == u32::MAX {
            continue;
        }
        let len = s.len as usize;
        let h = if len <= 12 {
            hash_inline_view(s.w0, s.w1)
        } else if len <= 16 {
            hash_outline16(len, s.w0, s.w1)
        } else {
            let b = &plain_bytes[s.off as usize + 4..s.off as usize + 4 + len];
            let mid = ld8_le(&b[(len >> 1) - 4..(len >> 1) + 4]);
            hash_outline_long(len, s.w0, s.w1, mid)
        };
        let mut q = h & mask;
        while slots[q].code != u32::MAX {
            q = (q + 1) & mask;
        }
        slots[q] = s;
    }
}

#[cold]
#[allow(clippy::too_many_arguments)]
fn vd_insert_inline_miss(
    slots: &mut Vec<DictSlot>,
    entries: &mut Vec<VarDictEntry>,
    plain_bytes: &mut Vec<u8>,
    slot: usize,
    len: usize,
    w0: u64,
    w1: u64,
    cur_count: usize,
) -> Option<u32> {
    let c = entries.len();
    let next_bytes = plain_bytes.len() + 4 + len;
    if c >= MAX_DICT_ENTRIES
        || next_bytes > MAX_DICT_BYTES
        || (cur_count >= 1024 && c * 4 > (cur_count + 1) * 3)
    {
        return None;
    }
    let off = plain_bytes.len() as u32;
    let mut tmp = [0u8; 16];
    tmp[..8].copy_from_slice(&w0.to_le_bytes());
    tmp[8..16].copy_from_slice(&w1.to_le_bytes());
    plain_bytes.extend_from_slice(&tmp[..4 + len]);
    entries.push(VarDictEntry {
        len: len as u32,
        off,
    });
    slots[slot] = DictSlot {
        w0,
        w1,
        len: len as u32,
        code: c as u32,
        off,
        _pad: 0,
    };
    if entries.len() * 2 >= slots.len() {
        vd_rehash(slots, plain_bytes);
    }
    Some(c as u32)
}

#[cold]
#[allow(clippy::too_many_arguments)]
fn vd_insert_outline_miss(
    slots: &mut Vec<DictSlot>,
    entries: &mut Vec<VarDictEntry>,
    plain_bytes: &mut Vec<u8>,
    slot: usize,
    b: &[u8],
    w0: u64,
    w1: u64,
    cur_count: usize,
) -> Option<u32> {
    let len = b.len();
    let c = entries.len();
    let next_bytes = plain_bytes.len().saturating_add(4).saturating_add(len);
    if c >= MAX_DICT_ENTRIES
        || next_bytes > MAX_DICT_BYTES
        || (cur_count >= 1024 && c * 4 > (cur_count + 1) * 3)
    {
        return None;
    }
    let off = plain_bytes.len() as u32;
    plain_bytes.extend_from_slice(&(len as u32).to_le_bytes());
    plain_bytes.extend_from_slice(b);
    entries.push(VarDictEntry {
        len: len as u32,
        off,
    });
    slots[slot] = DictSlot {
        w0,
        w1,
        len: len as u32,
        code: c as u32,
        off,
        _pad: 0,
    };
    if entries.len() * 2 >= slots.len() {
        vd_rehash(slots, plain_bytes);
    }
    Some(c as u32)
}

impl VarDictBuilder {
    fn clear(&mut self) {
        self.slots.clear();
        self.entries.clear();
        self.plain_bytes.clear();
        self.indices.clear();
    }

    fn approx_bytes(&self) -> usize {
        self.plain_bytes.len()
            + self.indices.len() * 4
            + self.entries.len() * core::mem::size_of::<VarDictEntry>()
            + self.slots.len() * core::mem::size_of::<DictSlot>()
    }

    #[inline]
    fn ensure_slots(&mut self) {
        if self.slots.is_empty() {
            self.slots.resize(64, DictSlot::EMPTY);
        }
    }

    #[inline]
    fn probe_check(&self) -> bool {
        !(self.indices.len() == DICT_PROBE_ROWS && self.entries.len() * 4 > DICT_PROBE_ROWS * 3)
    }

    fn insert_bytes(&mut self, b: &[u8]) -> bool {
        if !self.probe_check() {
            return false;
        }
        self.ensure_slots();
        let cur = self.indices.len();
        let mask = self.slots.len() - 1;
        let code = if let Some(inl) = StringView::try_new_inline(b) {
            let (w0, w1) = inl.words_u64();
            let len = b.len() as u32;
            let mut p = hash_inline_view(w0, w1) & mask;
            loop {
                let s = self.slots[p];
                if s.len == len && s.w0 == w0 && s.w1 == w1 {
                    break s.code;
                }
                if s.code == u32::MAX {
                    let Some(c) = vd_insert_inline_miss(
                        &mut self.slots,
                        &mut self.entries,
                        &mut self.plain_bytes,
                        p,
                        b.len(),
                        w0,
                        w1,
                        cur,
                    ) else {
                        return false;
                    };
                    break c;
                }
                p = (p + 1) & mask;
            }
        } else {
            let len = b.len();
            let w0 = ld8_le(&b[..8]);
            let w1 = ld8_le(&b[len - 8..]);
            let h = if len <= 16 {
                hash_outline16(len, w0, w1)
            } else {
                hash_outline_long(len, w0, w1, ld8_le(&b[(len >> 1) - 4..(len >> 1) + 4]))
            };
            let mut p = h & mask;
            loop {
                let s = self.slots[p];
                if s.len == len as u32
                    && s.w0 == w0
                    && s.w1 == w1
                    && (len <= 16
                        || &self.plain_bytes[s.off as usize + 4..s.off as usize + 4 + len] == b)
                {
                    break s.code;
                }
                if s.code == u32::MAX {
                    let Some(c) = vd_insert_outline_miss(
                        &mut self.slots,
                        &mut self.entries,
                        &mut self.plain_bytes,
                        p,
                        b,
                        w0,
                        w1,
                        cur,
                    ) else {
                        return false;
                    };
                    break c;
                }
                p = (p + 1) & mask;
            }
        };
        self.indices.push(code);
        true
    }

    /// Inserts a contiguous slice of `StringView`s using single-load inline-key `DictSlot`s
    /// (zero secondary `entries` lookup and zero per-element `Vec::push` on cache hits).
    fn insert_views_chunk(
        &mut self,
        views: &[StringView],
        bufs: &[BufferBacking<'_>],
        b0: Option<&[u8]>,
    ) -> usize {
        let count = views.len();
        if count == 0 {
            return 0;
        }
        let base = self.indices.len();
        self.indices.resize(base + count, 0);
        let dst = &mut self.indices[base..base + count];
        let mut slots = self.slots.as_slice();
        assert!(!slots.is_empty());
        let mut mask = slots.len() - 1;
        macro_rules! probe_inline {
            ($w0:expr, $w1:expr, $len:expr, $cur:expr, $on_abort:expr) => {{
                let mut p = hash_inline_view($w0, $w1) & mask;
                loop {
                    let s = slots[p];
                    if s.len == $len && s.w0 == $w0 && s.w1 == $w1 {
                        break s.code;
                    }
                    if s.code == u32::MAX {
                        let Some(c) = vd_insert_inline_miss(
                            &mut self.slots,
                            &mut self.entries,
                            &mut self.plain_bytes,
                            p,
                            $len as usize,
                            $w0,
                            $w1,
                            $cur,
                        ) else {
                            return $on_abort;
                        };
                        slots = self.slots.as_slice();
                        mask = slots.len() - 1;
                        break c;
                    }
                    p = (p + 1) & mask;
                }
            }};
        }
        if bufs.is_empty() {
            for (k, (&v, out)) in views.iter().zip(dst.iter_mut()).enumerate() {
                let (w0, w1) = v.words_u64();
                let len = w0 as u32;
                debug_assert!(len <= 12);
                *out = probe_inline!(w0, w1, len, base + k, {
                    self.indices.truncate(base + k);
                    k
                });
            }
            return count;
        }
        for (k, (&v, out)) in views.iter().zip(dst.iter_mut()).enumerate() {
            let (w0, w1) = v.words_u64();
            let len = w0 as u32;
            *out = if len <= 12 {
                probe_inline!(w0, w1, len, base + k, {
                    self.indices.truncate(base + k);
                    k
                })
            } else {
                let len_u = len as usize;
                let b = match b0 {
                    Some(raw) => {
                        let off = (w1 >> 32) as usize;
                        &raw[off..off + len_u]
                    }
                    None => v.as_bytes(bufs),
                };
                let ow0 = ld8_le(&b[..8]);
                let ow1 = ld8_le(&b[len_u - 8..]);
                let h = if len_u <= 16 {
                    hash_outline16(len_u, ow0, ow1)
                } else {
                    hash_outline_long(
                        len_u,
                        ow0,
                        ow1,
                        ld8_le(&b[(len_u >> 1) - 4..(len_u >> 1) + 4]),
                    )
                };
                let mut p = h & mask;
                loop {
                    let s = slots[p];
                    if s.len == len
                        && s.w0 == ow0
                        && s.w1 == ow1
                        && (len_u <= 16
                            || &self.plain_bytes[s.off as usize + 4..s.off as usize + 4 + len_u]
                                == b)
                    {
                        break s.code;
                    }
                    if s.code == u32::MAX {
                        let Some(c) = vd_insert_outline_miss(
                            &mut self.slots,
                            &mut self.entries,
                            &mut self.plain_bytes,
                            p,
                            b,
                            ow0,
                            ow1,
                            base + k,
                        ) else {
                            self.indices.truncate(base + k);
                            return k;
                        };
                        slots = self.slots.as_slice();
                        mask = slots.len() - 1;
                        break c;
                    }
                    p = (p + 1) & mask;
                }
            };
        }
        count
    }

    /// Inserts contiguous `StringView`s into the dictionary, returning the number of views
    /// successfully inserted (equals `views.len()` unless dictionary encoding was abandoned).
    fn insert_views(&mut self, views: &[StringView], bufs: &[BufferBacking<'_>]) -> usize {
        if views.is_empty() {
            return 0;
        }
        self.ensure_slots();
        let b0 = (bufs.len() == 1).then(|| bufs[0].as_slice());
        let mut idx = 0usize;
        if self.indices.len() < DICT_PROBE_ROWS {
            let pre = (DICT_PROBE_ROWS - self.indices.len()).min(views.len());
            let done = self.insert_views_chunk(&views[..pre], bufs, b0);
            idx += done;
            if done < pre || idx == views.len() {
                return idx;
            }
        }
        if !self.probe_check() {
            return idx;
        }
        idx + self.insert_views_chunk(&views[idx..], bufs, b0)
    }

    fn insert_views_masked_chunk(
        &mut self,
        views: &[StringView],
        bufs: &[BufferBacking<'_>],
        b0: Option<&[u8]>,
        defs: &[u8],
        valid_def: u8,
        valid_count: usize,
    ) -> usize {
        if valid_count == 0 {
            return views.len();
        }
        let base = self.indices.len();
        self.indices.resize(base + valid_count, 0);
        let dst = &mut self.indices[base..base + valid_count];
        let mut slots = self.slots.as_slice();
        assert!(!slots.is_empty());
        let mut mask = slots.len() - 1;
        let mut out_k = 0usize;
        for (i, (&v, &d)) in views.iter().zip(defs).enumerate() {
            if d != valid_def {
                continue;
            }
            let (w0, w1) = v.words_u64();
            let len = w0 as u32;
            let code = if len <= 12 {
                let mut p = hash_inline_view(w0, w1) & mask;
                loop {
                    let s = slots[p];
                    if s.len == len && s.w0 == w0 && s.w1 == w1 {
                        break s.code;
                    }
                    if s.code == u32::MAX {
                        let Some(c) = vd_insert_inline_miss(
                            &mut self.slots,
                            &mut self.entries,
                            &mut self.plain_bytes,
                            p,
                            len as usize,
                            w0,
                            w1,
                            base + out_k,
                        ) else {
                            self.indices.truncate(base + out_k);
                            return i;
                        };
                        slots = self.slots.as_slice();
                        mask = slots.len() - 1;
                        break c;
                    }
                    p = (p + 1) & mask;
                }
            } else {
                let len_u = len as usize;
                let b = match b0 {
                    Some(raw) => {
                        let off = (w1 >> 32) as usize;
                        &raw[off..off + len_u]
                    }
                    None => v.as_bytes(bufs),
                };
                let ow0 = ld8_le(&b[..8]);
                let ow1 = ld8_le(&b[len_u - 8..]);
                let h = if len_u <= 16 {
                    hash_outline16(len_u, ow0, ow1)
                } else {
                    hash_outline_long(
                        len_u,
                        ow0,
                        ow1,
                        ld8_le(&b[(len_u >> 1) - 4..(len_u >> 1) + 4]),
                    )
                };
                let mut p = h & mask;
                loop {
                    let s = slots[p];
                    if s.len == len
                        && s.w0 == ow0
                        && s.w1 == ow1
                        && (len_u <= 16
                            || &self.plain_bytes[s.off as usize + 4..s.off as usize + 4 + len_u]
                                == b)
                    {
                        break s.code;
                    }
                    if s.code == u32::MAX {
                        let Some(c) = vd_insert_outline_miss(
                            &mut self.slots,
                            &mut self.entries,
                            &mut self.plain_bytes,
                            p,
                            b,
                            ow0,
                            ow1,
                            base + out_k,
                        ) else {
                            self.indices.truncate(base + out_k);
                            return i;
                        };
                        slots = self.slots.as_slice();
                        mask = slots.len() - 1;
                        break c;
                    }
                    p = (p + 1) & mask;
                }
            };
            dst[out_k] = code;
            out_k += 1;
        }
        views.len()
    }

    /// Inserts valid `StringView`s where `defs[i] == valid_def`, returning the index in `views`
    /// where processing stopped (`views.len()` if all succeeded, or the index of the view that
    /// triggered dictionary abandonment).
    fn insert_views_masked(
        &mut self,
        views: &[StringView],
        bufs: &[BufferBacking<'_>],
        defs: &[u8],
        valid_def: u8,
        valid_count: usize,
    ) -> usize {
        if valid_count == 0 {
            return views.len();
        }
        self.ensure_slots();
        let b0 = (bufs.len() == 1).then(|| bufs[0].as_slice());
        let mut start_i = 0usize;
        let mut rem_valid = valid_count;
        if self.indices.len() < DICT_PROBE_ROWS {
            let need = DICT_PROBE_ROWS - self.indices.len();
            if rem_valid <= need {
                return self.insert_views_masked_chunk(views, bufs, b0, defs, valid_def, rem_valid);
            }
            let (mut seen, mut split) = (0usize, 0usize);
            while seen < need {
                if defs[split] == valid_def {
                    seen += 1;
                }
                split += 1;
            }
            let stop = self.insert_views_masked_chunk(
                &views[..split],
                bufs,
                b0,
                &defs[..split],
                valid_def,
                need,
            );
            if stop < split {
                return stop;
            }
            start_i = split;
            rem_valid -= need;
        }
        if !self.probe_check() {
            // Find the first valid row at or after `start_i` as the abandonment index.
            while start_i < views.len() && defs[start_i] != valid_def {
                start_i += 1;
            }
            return start_i;
        }
        let stop = self.insert_views_masked_chunk(
            &views[start_i..],
            bufs,
            b0,
            &defs[start_i..],
            valid_def,
            rem_valid,
        );
        start_i + stop
    }

    fn materialize_to_varbytes(&self) -> Result<ColBuffer, WriteError> {
        let mut total_bytes = 0usize;
        for &code in &self.indices {
            let add = 4 + self.entries[code as usize].len as usize;
            total_bytes = total_bytes
                .checked_add(add)
                .ok_or(WriteError::UnsupportedValue("row group exceeds 4 GiB"))?;
        }
        u32::try_from(total_bytes)
            .map_err(|_| WriteError::UnsupportedValue("row group exceeds 4 GiB"))?;
        let mut data = Vec::with_capacity(total_bytes);
        let mut offsets = Vec::with_capacity(self.indices.len() + 1);
        offsets.push(0u32);
        for &code in &self.indices {
            let e = &self.entries[code as usize];
            let s = e.off as usize;
            let len = 4 + e.len as usize;
            data.extend_from_slice(&self.plain_bytes[s..s + len]);
            offsets.push(data.len() as u32);
        }
        Ok(ColBuffer::VarBytes { data, offsets })
    }

    fn build_var_rank(&self) -> Option<VarRank> {
        let n = self.entries.len();
        if n == 0 || self.entries.iter().any(|e| e.len as usize > MAX_STAT_BYTES) {
            return None;
        }
        let mut order: Vec<u32> = (0..n as u32).collect();
        order.sort_unstable_by(|&a, &b| {
            let (ea, eb) = (&self.entries[a as usize], &self.entries[b as usize]);
            let sa = ea.off as usize + 4;
            let sb = eb.off as usize + 4;
            self.plain_bytes[sa..sa + ea.len as usize]
                .cmp(&self.plain_bytes[sb..sb + eb.len as usize])
        });
        let mut rank = vec![0u32; n];
        let mut by_rank = Vec::with_capacity(n);
        for (r, &c) in order.iter().enumerate() {
            rank[c as usize] = r as u32;
            let e = &self.entries[c as usize];
            by_rank.push((e.off + 4, e.off + 4 + e.len));
        }
        Some((rank, by_rank))
    }
}

#[derive(Debug, Clone)]
enum ColBuffer {
    Fixed { width: usize, data: Vec<u8> },
    VarBytes { data: Vec<u8>, offsets: Vec<u32> },
    VarDict(VarDictBuilder),
}

#[inline]
fn cf<T: Copy, const N: usize>(dst: &mut Vec<u8>, src: &[T], conv: impl Fn(T) -> [u8; N]) {
    dst.reserve(src.len() * N);
    let mut tmp = [0u8; 512];
    let step = 512 / N;
    for chunk in src.chunks(step) {
        for (slot, &x) in tmp.as_chunks_mut::<N>().0.iter_mut().zip(chunk) {
            *slot = conv(x);
        }
        dst.extend_from_slice(&tmp[..chunk.len() * N]);
    }
}

#[inline]
fn cf_masked<T: Copy, const N: usize>(
    dst: &mut Vec<u8>,
    src: &[T],
    defs: &[u8],
    valid_def: u8,
    valid_count: usize,
    conv: impl Fn(T) -> [u8; N],
) {
    dst.reserve(valid_count * N);
    let mut tmp = [0u8; 512];
    let mut pos = 0usize;
    let limit = (512 / N) * N;
    for (&x, &d) in src.iter().zip(defs) {
        if d == valid_def {
            tmp[pos..pos + N].copy_from_slice(&conv(x));
            pos += N;
            if pos == limit {
                dst.extend_from_slice(&tmp[..pos]);
                pos = 0;
            }
        }
    }
    if pos > 0 {
        dst.extend_from_slice(&tmp[..pos]);
    }
}

#[inline(always)]
fn stage_view(
    v: StringView,
    bufs: &[BufferBacking<'_>],
    b0: Option<&[u8]>,
    stage: &mut [u8; 1024],
    sp: &mut usize,
    data: &mut Vec<u8>,
) {
    let len = v.len();
    if v.is_inline() {
        if *sp + 16 > stage.len() {
            data.extend_from_slice(&stage[..*sp]);
            *sp = 0;
        }
        let (lo, hi) = v.words_u64();
        stage[*sp..*sp + 8].copy_from_slice(&lo.to_le_bytes());
        stage[*sp + 8..*sp + 16].copy_from_slice(&hi.to_le_bytes());
        *sp += 4 + len;
    } else if let Some(raw) = b0
        && len <= 16
        && let Some(off) = v.offset()
        && (off as usize) + 16 <= raw.len()
    {
        if *sp + 20 > stage.len() {
            data.extend_from_slice(&stage[..*sp]);
            *sp = 0;
        }
        let o = off as usize;
        stage[*sp..*sp + 4].copy_from_slice(&(len as u32).to_le_bytes());
        stage[*sp + 4..*sp + 20].copy_from_slice(&raw[o..o + 16]);
        *sp += 4 + len;
    } else {
        let b = v.as_bytes(bufs);
        if *sp + 4 + len <= stage.len() {
            stage[*sp..*sp + 4].copy_from_slice(&(len as u32).to_le_bytes());
            stage[*sp + 4..*sp + 4 + len].copy_from_slice(b);
            *sp += 4 + len;
        } else {
            if *sp > 0 {
                data.extend_from_slice(&stage[..*sp]);
                *sp = 0;
            }
            data.extend_from_slice(&(len as u32).to_le_bytes());
            data.extend_from_slice(b);
        }
    }
}

fn append_views_to_varbytes(
    data: &mut Vec<u8>,
    offsets: &mut Vec<u32>,
    sl: &[StringView],
    bufs: &[BufferBacking<'_>],
) -> Result<(), WriteError> {
    if sl.is_empty() {
        return Ok(());
    }
    let add = sl
        .iter()
        .try_fold(0usize, |acc, v| {
            v.len().checked_add(4).and_then(|n| acc.checked_add(n))
        })
        .and_then(|a| data.len().checked_add(a))
        .and_then(|n| u32::try_from(n).ok())
        .map(|n| n as usize - data.len())
        .ok_or(WriteError::UnsupportedValue("row group exceeds 4 GiB"))?;
    data.reserve(add);
    let mut cur = data.len() as u32;
    offsets.extend(sl.iter().map(|v| {
        cur += 4 + v.len() as u32;
        cur
    }));
    let b0 = (bufs.len() == 1).then(|| bufs[0].as_slice());
    let mut stage = [0u8; 1024];
    let mut sp = 0usize;
    for &v in sl {
        stage_view(v, bufs, b0, &mut stage, &mut sp, data);
    }
    if sp > 0 {
        data.extend_from_slice(&stage[..sp]);
    }
    Ok(())
}

fn append_views_to_varbytes_masked(
    data: &mut Vec<u8>,
    offsets: &mut Vec<u32>,
    sl: &[StringView],
    bufs: &[BufferBacking<'_>],
    defs: &[u8],
    valid_def: u8,
) -> Result<(), WriteError> {
    let mut add = 0usize;
    let mut n_valid = 0usize;
    for (&v, &d) in sl.iter().zip(defs) {
        if d == valid_def {
            add = v
                .len()
                .checked_add(4)
                .and_then(|n| add.checked_add(n))
                .ok_or(WriteError::UnsupportedValue("row group exceeds 4 GiB"))?;
            n_valid += 1;
        }
    }
    if n_valid == 0 {
        return Ok(());
    }
    data.len()
        .checked_add(add)
        .and_then(|n| u32::try_from(n).ok())
        .ok_or(WriteError::UnsupportedValue("row group exceeds 4 GiB"))?;
    data.reserve(add);
    offsets.reserve(n_valid);
    let mut cur = data.len() as u32;
    let b0 = (bufs.len() == 1).then(|| bufs[0].as_slice());
    let mut stage = [0u8; 1024];
    let mut sp = 0usize;
    for (&v, &d) in sl.iter().zip(defs) {
        if d != valid_def {
            continue;
        }
        cur += 4 + v.len() as u32;
        offsets.push(cur);
        stage_view(v, bufs, b0, &mut stage, &mut sp, data);
    }
    if sp > 0 {
        data.extend_from_slice(&stage[..sp]);
    }
    Ok(())
}

enum RepInput<'a> {
    Zero,
    Slice(&'a [u8]),
    Owned(Vec<u8>),
}

impl<'a> RepInput<'a> {
    #[inline]
    fn as_deref(&self) -> Option<&[u8]> {
        match self {
            Self::Zero => None,
            Self::Slice(s) => Some(s),
            Self::Owned(v) => Some(v.as_slice()),
        }
    }

    #[inline]
    fn append_into(self, reps: &mut Option<Vec<u8>>, existing_len: usize, count: usize) {
        match self {
            Self::Zero => {
                reps.get_or_insert_with(|| vec![0u8; existing_len])
                    .resize(existing_len + count, 0);
            }
            Self::Slice(r) => {
                reps.get_or_insert_with(|| vec![0u8; existing_len])
                    .extend_from_slice(r);
            }
            Self::Owned(v) => {
                if reps.is_none() && existing_len == 0 {
                    *reps = Some(v);
                } else {
                    reps.get_or_insert_with(|| vec![0u8; existing_len])
                        .extend_from_slice(&v);
                }
            }
        }
    }
}

#[derive(Debug, Clone)]
struct ColAccumulator {
    name: String,
    path: Vec<String>,
    kind: ColKind,
    max_def: u8,
    max_rep: u8,
    required: bool,
    dict_enabled: bool,
    len: usize,
    def_levels: Option<Vec<u8>>, // None => all `len` values have def == `max_def` (valid).
    rep_levels: Option<Vec<u8>>, // None => `max_rep == 0` (all 0s).
    values: ColBuffer,
}

impl ColAccumulator {
    fn new(name: String, kind: ColKind, dict_enabled: bool) -> Self {
        let path = vec![name.clone()];
        Self::new_nested(name, path, kind, 1, 0, false, dict_enabled)
    }

    fn new_nested(
        name: String,
        path: Vec<String>,
        kind: ColKind,
        max_def: u8,
        max_rep: u8,
        required: bool,
        dict_enabled: bool,
    ) -> Self {
        let values = match kind.physical() {
            PhysicalType::ByteArray => {
                if dict_enabled && matches!(kind, ColKind::Utf8 | ColKind::Binary) {
                    ColBuffer::VarDict(VarDictBuilder::default())
                } else {
                    ColBuffer::VarBytes {
                        data: Vec::new(),
                        offsets: vec![0],
                    }
                }
            }
            p => ColBuffer::Fixed {
                width: match p {
                    PhysicalType::Boolean => 1,
                    PhysicalType::Int32 | PhysicalType::Float => 4,
                    PhysicalType::Int64 | PhysicalType::Double => 8,
                    _ => 16,
                },
                data: Vec::new(),
            },
        };
        Self {
            name,
            path,
            kind,
            max_def,
            max_rep,
            required,
            dict_enabled,
            len: 0,
            def_levels: None,
            rep_levels: None,
            values,
        }
    }

    fn clear(&mut self) {
        (self.len, self.def_levels, self.rep_levels) = (0, None, None);
        match &mut self.values {
            ColBuffer::Fixed { data, .. } => data.clear(),
            ColBuffer::VarDict(vd) => vd.clear(),
            ColBuffer::VarBytes { data, offsets } => {
                if self.dict_enabled && matches!(self.kind, ColKind::Utf8 | ColKind::Binary) {
                    self.values = ColBuffer::VarDict(VarDictBuilder::default());
                } else {
                    data.clear();
                    offsets.truncate(1);
                }
            }
        }
    }

    fn approx_bytes(&self) -> usize {
        self.def_levels.as_ref().map_or(0, Vec::len)
            + self.rep_levels.as_ref().map_or(0, Vec::len)
            + match &self.values {
                ColBuffer::Fixed { data, .. } => data.len(),
                ColBuffer::VarBytes { data, offsets } => data.len() + offsets.len() * 4,
                ColBuffer::VarDict(vd) => vd.approx_bytes(),
            }
    }

    #[inline]
    fn push_null(&mut self) {
        let md = self.max_def;
        self.def_levels
            .get_or_insert_with(|| vec![md; self.len])
            .push(0);
        self.len += 1;
    }

    #[inline]
    fn push_nested_null(&mut self, def: u8, rep: u8) {
        let md = self.max_def;
        if md > 0 {
            self.def_levels
                .get_or_insert_with(|| vec![md; self.len])
                .push(def);
        }
        if self.max_rep > 0 {
            self.rep_levels
                .get_or_insert_with(|| vec![0u8; self.len])
                .push(rep);
        }
        self.len += 1;
    }

    #[inline]
    fn push_nested_valid_meta(&mut self, rep: u8) {
        if let Some(d) = &mut self.def_levels {
            d.push(self.max_def);
        }
        if self.max_rep > 0 {
            self.rep_levels
                .get_or_insert_with(|| vec![0u8; self.len])
                .push(rep);
        }
        self.len += 1;
    }

    #[inline]
    fn push_valid_meta(&mut self, nested: Option<(u8, u8)>) {
        match nested {
            None => self.push_valid_n(1),
            Some((_, rep)) => self.push_nested_valid_meta(rep),
        }
    }

    #[inline]
    fn push_valid_n(&mut self, n: usize) {
        if let Some(d) = &mut self.def_levels {
            d.resize(d.len() + n, self.max_def);
        }
        self.len += n;
    }

    fn push_raw_bytes(&mut self, b: &[u8]) -> Result<(), WriteError> {
        if let ColBuffer::VarDict(vd) = &mut self.values {
            if vd.insert_bytes(b) {
                return Ok(());
            }
            self.values = vd.materialize_to_varbytes()?;
        }
        let ColBuffer::VarBytes { data, offsets } = &mut self.values else {
            return Err(MISMATCH);
        };
        let next = b
            .len()
            .checked_add(4)
            .and_then(|n| data.len().checked_add(n))
            .and_then(|n| u32::try_from(n).ok())
            .ok_or(WriteError::UnsupportedValue("row group exceeds 4 GiB"))?;
        data.extend_from_slice(&(b.len() as u32).to_le_bytes());
        data.extend_from_slice(b);
        offsets.push(next);
        Ok(())
    }

    fn push_bytes(&mut self, b: &[u8]) -> Result<(), WriteError> {
        self.push_raw_bytes(b)?;
        self.push_valid_n(1);
        Ok(())
    }

    fn append_values_contiguous(
        &mut self,
        col: &ColumnVector<'_>,
        start: usize,
        count: usize,
    ) -> Result<bool, WriteError> {
        use {ColKind as K, ColumnData as D};
        let (k, r) = (self.kind, start..start + count);
        if let (ColBuffer::VarDict(vd), D::StringView { views, buffers }) =
            (&mut self.values, &col.data)
            && matches!(k, K::Utf8 | K::Binary)
        {
            let sl = &views[r];
            let bufs = buffers.as_slice();
            let done = vd.insert_views(sl, bufs);
            if done == sl.len() {
                return Ok(true);
            }
            let mut vb = vd.materialize_to_varbytes()?;
            let ColBuffer::VarBytes { data, offsets } = &mut vb else {
                unreachable!();
            };
            append_views_to_varbytes(data, offsets, &sl[done..], bufs)?;
            self.values = vb;
            return Ok(true);
        }
        match &mut self.values {
            ColBuffer::Fixed { data: d, .. } => match (&col.data, k) {
                (D::FlatBool(v), K::Bool) => d.extend(v[r].iter().map(|&b| u8::from(b != 0))),
                (D::FlatI32(v), K::Int32 | K::Date32 | K::Decimal { w: 4, .. }) => {
                    cf(d, &v[r], i32::to_le_bytes)
                }
                (D::FlatI64(v), K::Int64 | K::Decimal { w: 8, .. } | K::UInt64) => {
                    cf(d, &v[r], i64::to_le_bytes)
                }
                (D::FlatI64(v), K::Timestamp64 { unit, .. }) => {
                    if unit == TimeUnit::Second {
                        cf(d, &v[r], |x: i64| x.saturating_mul(1_000).to_le_bytes());
                    } else {
                        cf(d, &v[r], i64::to_le_bytes);
                    }
                }
                (D::FlatU64(v), K::UInt64) => cf(d, &v[r], u64::to_le_bytes),
                (D::FlatF64(v), K::Float64) => cf(d, &v[r], f64::to_le_bytes),
                (D::FlatF64(v), K::Float32) => cf(d, &v[r], |x: f64| (x as f32).to_le_bytes()),
                (D::FlatI128(v), K::Decimal { w: 16, .. }) => cf(d, &v[r], i128::to_be_bytes),
                _ => return Ok(false),
            },
            ColBuffer::VarBytes { data, offsets } => match (&col.data, k) {
                (D::StringView { views, buffers }, K::Utf8 | K::Binary) => {
                    append_views_to_varbytes(data, offsets, &views[r], buffers.as_slice())?;
                }
                _ => return Ok(false),
            },
            ColBuffer::VarDict(_) => return Ok(false),
        }
        Ok(true)
    }

    fn append_values_masked(
        values: &mut ColBuffer,
        kind: ColKind,
        col: &ColumnVector<'_>,
        start: usize,
        defs: &[u8],
        valid_def: u8,
        valid_count: usize,
    ) -> Result<bool, WriteError> {
        use {ColKind as K, ColumnData as D};
        let r = start..start + defs.len();
        if let (ColBuffer::VarDict(vd), D::StringView { views, buffers }) =
            (&mut *values, &col.data)
            && matches!(kind, K::Utf8 | K::Binary)
        {
            let sl = &views[r];
            let bufs = buffers.as_slice();
            let stop = vd.insert_views_masked(sl, bufs, defs, valid_def, valid_count);
            if stop == sl.len() {
                return Ok(true);
            }
            let mut vb = vd.materialize_to_varbytes()?;
            let ColBuffer::VarBytes { data, offsets } = &mut vb else {
                unreachable!();
            };
            append_views_to_varbytes_masked(
                data,
                offsets,
                &sl[stop..],
                bufs,
                &defs[stop..],
                valid_def,
            )?;
            *values = vb;
            return Ok(true);
        }
        match values {
            ColBuffer::Fixed { data: d, .. } => match (&col.data, kind) {
                (D::FlatBool(v), K::Bool) => {
                    d.reserve(valid_count);
                    for (&b, &def) in v[r].iter().zip(defs) {
                        if def == valid_def {
                            d.push(u8::from(b != 0));
                        }
                    }
                }
                (D::FlatI32(v), K::Int32 | K::Date32 | K::Decimal { w: 4, .. }) => {
                    cf_masked(d, &v[r], defs, valid_def, valid_count, i32::to_le_bytes);
                }
                (D::FlatI64(v), K::Int64 | K::Decimal { w: 8, .. } | K::UInt64) => {
                    cf_masked(d, &v[r], defs, valid_def, valid_count, i64::to_le_bytes);
                }
                (D::FlatI64(v), K::Timestamp64 { unit, .. }) => {
                    if unit == TimeUnit::Second {
                        cf_masked(d, &v[r], defs, valid_def, valid_count, |x: i64| {
                            x.saturating_mul(1_000).to_le_bytes()
                        });
                    } else {
                        cf_masked(d, &v[r], defs, valid_def, valid_count, i64::to_le_bytes);
                    }
                }
                (D::FlatU64(v), K::UInt64) => {
                    cf_masked(d, &v[r], defs, valid_def, valid_count, u64::to_le_bytes);
                }
                (D::FlatF64(v), K::Float64) => {
                    cf_masked(d, &v[r], defs, valid_def, valid_count, f64::to_le_bytes);
                }
                (D::FlatF64(v), K::Float32) => {
                    cf_masked(d, &v[r], defs, valid_def, valid_count, |x: f64| {
                        (x as f32).to_le_bytes()
                    });
                }
                (D::FlatI128(v), K::Decimal { w: 16, .. }) => {
                    cf_masked(d, &v[r], defs, valid_def, valid_count, i128::to_be_bytes);
                }
                _ => return Ok(false),
            },
            ColBuffer::VarBytes { data, offsets } => match (&col.data, kind) {
                (D::StringView { views, buffers }, K::Utf8 | K::Binary) => {
                    append_views_to_varbytes_masked(
                        data,
                        offsets,
                        &views[r],
                        buffers.as_slice(),
                        defs,
                        valid_def,
                    )?;
                }
                _ => return Ok(false),
            },
            ColBuffer::VarDict(_) => return Ok(false),
        }
        Ok(true)
    }

    #[allow(clippy::too_many_arguments)]
    fn append_nested_bulk(
        &mut self,
        col: &ColumnVector<'_>,
        start: usize,
        count: usize,
        parent_def_arr: Option<&[u8]>,
        parent_def_const: u8,
        parent_rep: RepInput<'_>,
        scratch: &mut Vec<u8>,
    ) -> Result<(), WriteError> {
        if count == 0 {
            return Ok(());
        }
        if self.kind == ColKind::Null {
            if self.required {
                let any_parent_valid = match parent_def_arr {
                    None => true,
                    Some(p) => p.contains(&parent_def_const),
                };
                if any_parent_valid {
                    return Err(WriteError::UnsupportedValue(
                        "Parquet REQUIRED column (e.g. MAP key) cannot be null",
                    ));
                }
            }
            let md = self.max_def;
            if md > 0 {
                let defs = self.def_levels.get_or_insert_with(|| vec![md; self.len]);
                match parent_def_arr {
                    Some(p) => defs.extend_from_slice(p),
                    None => defs.resize(defs.len() + count, parent_def_const),
                }
            }
            if self.max_rep > 0 {
                parent_rep.append_into(&mut self.rep_levels, self.len, count);
            }
            self.len += count;
            return Ok(());
        }
        if matches!(
            col.data,
            ColumnData::Dictionary { .. } | ColumnData::Constant { .. }
        ) {
            let parent_rep_arr = parent_rep.as_deref();
            for i in 0..count {
                let rep = parent_rep_arr.map_or(0, |r| r[i]);
                let pdef = parent_def_arr.map_or(parent_def_const, |d| d[i]);
                if pdef < parent_def_const {
                    self.push_nested_null(pdef, rep);
                } else {
                    self.append_nested_row(col, start + i, parent_def_const, rep, scratch)?;
                }
            }
            return Ok(());
        }
        if parent_def_arr.is_none() && col.validity().is_none() {
            if self.append_values_contiguous(col, start, count)? {
                if let Some(d) = &mut self.def_levels {
                    d.resize(d.len() + count, self.max_def);
                }
                if self.max_rep > 0 {
                    parent_rep.append_into(&mut self.rep_levels, self.len, count);
                }
                self.len += count;
                return Ok(());
            }
            let parent_rep_arr = parent_rep.as_deref();
            for i in 0..count {
                let rep = parent_rep_arr.map_or(0, |r| r[i]);
                self.append_nested_row(col, start + i, parent_def_const, rep, scratch)?;
            }
            return Ok(());
        }

        // Masked path: at least one of parent or leaf may contain nulls.
        let md = self.max_def;
        let had_defs = self.def_levels.is_some();
        let defs_vec = self.def_levels.get_or_insert_with(|| vec![md; self.len]);
        let def_base = defs_vec.len();
        defs_vec.reserve(count);
        let mut valid_count = 0usize;
        match (parent_def_arr, col.validity()) {
            (Some(pdefs), None) => {
                let mut nulls = 0usize;
                defs_vec.extend(pdefs.iter().map(|&pd| {
                    if pd == parent_def_const {
                        md
                    } else {
                        nulls += 1;
                        pd
                    }
                }));
                valid_count = count - nulls;
            }
            (None, Some(bm)) => {
                if let Err(e) = fill_defs_from_bitmap(
                    bm,
                    start,
                    count,
                    md,
                    parent_def_const,
                    self.required,
                    defs_vec,
                    &mut valid_count,
                ) {
                    defs_vec.truncate(def_base);
                    if !had_defs {
                        self.def_levels = None;
                    }
                    return Err(e);
                }
            }
            (Some(pdefs), Some(bm)) => {
                for (i, &pd) in pdefs.iter().enumerate() {
                    if pd < parent_def_const {
                        defs_vec.push(pd);
                    } else if bm.is_valid(start + i) {
                        defs_vec.push(md);
                        valid_count += 1;
                    } else {
                        if self.required {
                            defs_vec.truncate(def_base);
                            if !had_defs {
                                self.def_levels = None;
                            }
                            return Err(WriteError::UnsupportedValue(
                                "Parquet REQUIRED column (e.g. MAP key) cannot be null",
                            ));
                        }
                        defs_vec.push(parent_def_const);
                    }
                }
            }
            (None, None) => unreachable!(),
        }

        if valid_count > 0 {
            let defs_slice = &self.def_levels.as_deref().unwrap()[def_base..def_base + count];
            let handled = Self::append_values_masked(
                &mut self.values,
                self.kind,
                col,
                start,
                defs_slice,
                md,
                valid_count,
            )?;
            if !handled {
                // Restore def_levels and fall back to row-by-row for uncommon type coercions.
                let defs_vec = self.def_levels.as_mut().unwrap();
                defs_vec.truncate(def_base);
                if !had_defs {
                    self.def_levels = None;
                }
                let parent_rep_arr = parent_rep.as_deref();
                for i in 0..count {
                    let rep = parent_rep_arr.map_or(0, |r| r[i]);
                    let pdef = parent_def_arr.map_or(parent_def_const, |d| d[i]);
                    if pdef < parent_def_const {
                        self.push_nested_null(pdef, rep);
                    } else {
                        self.append_nested_row(col, start + i, parent_def_const, rep, scratch)?;
                    }
                }
                return Ok(());
            }
        }
        if !had_defs && valid_count == count {
            self.def_levels = None;
        }
        if self.max_rep > 0 {
            parent_rep.append_into(&mut self.rep_levels, self.len, count);
        }
        self.len += count;
        Ok(())
    }

    fn append_batch(
        &mut self,
        col: &ColumnVector<'_>,
        sel: Option<&[u32]>,
        start: usize,
        count: usize,
        scratch: &mut Vec<u8>,
    ) -> Result<(), WriteError> {
        if count == 0 {
            return Ok(());
        }
        if sel.is_none() {
            return self.append_nested_bulk(col, start, count, None, 0, RepInput::Zero, scratch);
        }
        if self.kind == ColKind::Null {
            self.def_levels
                .get_or_insert_with(|| vec![1u8; self.len])
                .resize(self.len + count, 0);
            self.len += count;
            return Ok(());
        }
        let s = sel.unwrap();
        for &phys in &s[start..start + count] {
            self.append_row(col, phys as usize, scratch)?;
        }
        Ok(())
    }

    fn append_row(
        &mut self,
        col: &ColumnVector<'_>,
        phys: usize,
        scratch: &mut Vec<u8>,
    ) -> Result<(), WriteError> {
        self.append_row_inner(col, phys, None, scratch)
    }

    fn append_nested_row(
        &mut self,
        col: &ColumnVector<'_>,
        phys: usize,
        parent_def: u8,
        rep: u8,
        scratch: &mut Vec<u8>,
    ) -> Result<(), WriteError> {
        self.append_row_inner(col, phys, Some((parent_def, rep)), scratch)
    }

    fn append_row_inner(
        &mut self,
        col: &ColumnVector<'_>,
        phys: usize,
        nested: Option<(u8, u8)>,
        scratch: &mut Vec<u8>,
    ) -> Result<(), WriteError> {
        if !col.is_valid(phys) || self.kind == ColKind::Null {
            return match nested {
                None => {
                    self.push_null();
                    Ok(())
                }
                Some((parent_def, rep)) => {
                    if self.required {
                        return Err(WriteError::UnsupportedValue(
                            "Parquet REQUIRED column (e.g. MAP key) cannot be null",
                        ));
                    }
                    self.push_nested_null(parent_def, rep);
                    Ok(())
                }
            };
        }
        let emit_bytes = |acc: &mut Self, b: &[u8]| -> Result<(), WriteError> {
            acc.push_raw_bytes(b)?;
            acc.push_valid_meta(nested);
            Ok(())
        };
        if let ColBuffer::Fixed { data: d, .. } = &mut self.values {
            match (&col.data, self.kind) {
                (ColumnData::FlatBool(v), ColKind::Bool) => {
                    d.push(u8::from(v[phys] != 0));
                    self.push_valid_meta(nested);
                    return Ok(());
                }
                (
                    ColumnData::FlatI32(v),
                    ColKind::Int32 | ColKind::Date32 | ColKind::Decimal { w: 4, .. },
                ) => {
                    d.extend_from_slice(&v[phys].to_le_bytes());
                    self.push_valid_meta(nested);
                    return Ok(());
                }
                (
                    ColumnData::FlatI64(v),
                    ColKind::Int64 | ColKind::UInt64 | ColKind::Decimal { w: 8, .. },
                ) => {
                    d.extend_from_slice(&v[phys].to_le_bytes());
                    self.push_valid_meta(nested);
                    return Ok(());
                }
                (ColumnData::FlatI64(v), ColKind::Timestamp64 { unit, .. }) => {
                    let t = if unit == TimeUnit::Second {
                        v[phys].saturating_mul(1_000)
                    } else {
                        v[phys]
                    };
                    d.extend_from_slice(&t.to_le_bytes());
                    self.push_valid_meta(nested);
                    return Ok(());
                }
                (ColumnData::FlatU64(v), ColKind::UInt64) => {
                    d.extend_from_slice(&v[phys].to_le_bytes());
                    self.push_valid_meta(nested);
                    return Ok(());
                }
                (ColumnData::FlatF64(v), ColKind::Float64) => {
                    d.extend_from_slice(&v[phys].to_le_bytes());
                    self.push_valid_meta(nested);
                    return Ok(());
                }
                (ColumnData::FlatF64(v), ColKind::Float32) => {
                    d.extend_from_slice(&(v[phys] as f32).to_le_bytes());
                    self.push_valid_meta(nested);
                    return Ok(());
                }
                (ColumnData::FlatI128(v), ColKind::Decimal { w: 16, .. }) => {
                    d.extend_from_slice(&v[phys].to_be_bytes());
                    self.push_valid_meta(nested);
                    return Ok(());
                }
                _ => {}
            }
        }
        match &col.data {
            ColumnData::Dictionary { keys, values } => {
                self.append_row_inner(values, keys.get(phys), nested, scratch)
            }
            ColumnData::StringView { views, buffers }
                if matches!(self.kind, ColKind::Utf8 | ColKind::Binary) =>
            {
                emit_bytes(self, views[phys].as_bytes(buffers.as_slice()))
            }
            ColumnData::Variant(vc) if self.kind == ColKind::Variant => {
                scratch.clear();
                frame_variant_into(vc.meta_for_row(phys), vc.raw_value(phys), scratch);
                emit_bytes(self, scratch)
            }
            ColumnData::Constant { value, .. } => match nested {
                None => self.append_scalar(value),
                Some((pd, rep)) => self.append_nested_scalar(value, pd, rep),
            },
            _ => {
                let s = col.slice_row_typed_scalar(phys);
                match nested {
                    None => self.append_scalar(&s),
                    Some((pd, rep)) => self.append_nested_scalar(&s, pd, rep),
                }
            }
        }
    }

    fn append_scalar(&mut self, val: &ScalarValue) -> Result<(), WriteError> {
        use {ColKind as K, ScalarValue as S};
        let k = self.kind;
        if val.is_null_or_absent() || k == K::Null {
            self.push_null();
            return Ok(());
        }
        match &mut self.values {
            ColBuffer::Fixed { data: d, .. } => match (k, val) {
                (K::Bool, S::Bool(b)) => d.push(u8::from(*b)),
                (K::Int32 | K::Date32, S::Int32(x)) | (K::Date32, S::Date32(x)) => {
                    d.extend_from_slice(&x.to_le_bytes())
                }
                (K::Int64, S::Int32(x)) => d.extend_from_slice(&i64::from(*x).to_le_bytes()),
                (K::Int64, S::Int64(x)) => d.extend_from_slice(&x.to_le_bytes()),
                (K::UInt64, S::Int64(x)) => d.extend_from_slice(&(*x as u64).to_le_bytes()),
                (K::UInt64, S::UInt64(x)) => d.extend_from_slice(&x.to_le_bytes()),
                (K::Timestamp64 { unit: u, .. }, S::Timestamp64 { ticks, unit, .. })
                    if u == *unit =>
                {
                    let t = if u == TimeUnit::Second {
                        ticks.saturating_mul(1_000)
                    } else {
                        *ticks
                    };
                    d.extend_from_slice(&t.to_le_bytes());
                }
                (
                    K::Decimal { w, .. },
                    S::Int32(_) | S::Int64(_) | S::Int128(_) | S::Decimal128 { .. },
                ) => {
                    const OVF: WriteError = WriteError::UnsupportedValue("Decimal overflows width");
                    let x = match *val {
                        S::Int32(v) => i128::from(v),
                        S::Int64(v) => i128::from(v),
                        S::Int128(v) | S::Decimal128 { value: v, .. } => v,
                        _ => unreachable!(),
                    };
                    match w {
                        4 => d.extend_from_slice(&i32::try_from(x).map_err(|_| OVF)?.to_le_bytes()),
                        8 => d.extend_from_slice(&i64::try_from(x).map_err(|_| OVF)?.to_le_bytes()),
                        _ => d.extend_from_slice(&x.to_be_bytes()),
                    }
                }
                (K::Float32, S::Float64(f)) => d.extend_from_slice(&(*f as f32).to_le_bytes()),
                (K::Float64, S::Float64(f)) => d.extend_from_slice(&f.to_le_bytes()),
                _ => return Err(MISMATCH),
            },
            ColBuffer::VarBytes { .. } | ColBuffer::VarDict(_) => match (k, val) {
                (K::Utf8, S::Utf8(s)) => return self.push_bytes(s.as_bytes()),
                (K::Binary, S::Binary(b)) | (K::Variant, S::Variant(b)) => {
                    return self.push_bytes(b);
                }
                _ => return Err(MISMATCH),
            },
        }
        self.push_valid_n(1);
        Ok(())
    }

    fn append_nested_scalar(
        &mut self,
        val: &ScalarValue,
        parent_def: u8,
        rep: u8,
    ) -> Result<(), WriteError> {
        if val.is_null_or_absent() || self.kind == ColKind::Null {
            if self.required {
                return Err(WriteError::UnsupportedValue(
                    "Parquet REQUIRED column (e.g. MAP key) cannot be null",
                ));
            }
            self.push_nested_null(parent_def, rep);
            return Ok(());
        }
        let prev_len = self.len;
        let prev_def_len = self.def_levels.as_ref().map(Vec::len);
        self.append_scalar(val)?;
        // Restore flat metadata updates and apply exact nested `(max_def, rep)` metadata.
        self.len = prev_len;
        if let (Some(d), Some(old)) = (&mut self.def_levels, prev_def_len) {
            d.truncate(old);
        }
        self.push_nested_valid_meta(rep);
        Ok(())
    }
}

// Nested write schema tree and Dremel shredding (`Struct`, 3-level `List`, `Map`).

#[derive(Debug, Clone)]
enum WriteNodeKind {
    Leaf {
        leaf_idx: usize,
        kind: ColKind,
    },
    Struct {
        fields: Vec<WriteNode>,
    },
    List {
        inner_def: u8,
        inner_rep: u8,
        elem: Box<WriteNode>,
    },
    Map {
        inner_def: u8,
        inner_rep: u8,
        key: Box<WriteNode>,
        val: Box<WriteNode>,
    },
}

#[derive(Debug, Clone)]
struct WriteNode {
    name: String,
    def_level: u8,
    required: bool,
    leaf_lo: usize,
    leaf_hi: usize,
    kind: WriteNodeKind,
}

impl WriteNode {
    fn schema_elem_count(&self) -> usize {
        match &self.kind {
            WriteNodeKind::Leaf { .. } => 1,
            WriteNodeKind::Struct { fields } => {
                1 + fields.iter().map(Self::schema_elem_count).sum::<usize>()
            }
            WriteNodeKind::List { elem, .. } => 2 + elem.schema_elem_count(),
            WriteNodeKind::Map { key, val, .. } => {
                2 + key.schema_elem_count() + val.schema_elem_count()
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn build_write_node(
    name: &str,
    lt: &LogicalType,
    as_f32: bool,
    is_map: bool,
    required: bool,
    dict_enabled: bool,
    parent_def: u8,
    parent_rep: u8,
    path_prefix: &mut Vec<String>,
    leaves: &mut Vec<ColAccumulator>,
    depth: usize,
) -> Result<WriteNode, WriteError> {
    if depth > MAX_WRITE_DEPTH {
        return Err(WriteError::UnsupportedValue(
            "Parquet schema nesting depth exceeds limit",
        ));
    }
    let cur_def = parent_def
        .checked_add(u8::from(!required))
        .ok_or(WriteError::UnsupportedValue("Parquet def level overflow"))?;

    match lt.unwrap_dict() {
        LogicalType::Struct(fields) => {
            if is_map {
                return Err(WriteError::BadOption(
                    "Parquet map_columns index does not have List<Struct<key, value>> type",
                ));
            }
            if fields.is_empty() {
                return Err(WriteError::UnsupportedValue(
                    "Parquet Struct must have at least one field",
                ));
            }
            let leaf_lo = leaves.len();
            path_prefix.push(String::from(name));
            let mut child_nodes = Vec::with_capacity(fields.len());
            for (fname, fty) in fields.iter() {
                child_nodes.push(build_write_node(
                    fname,
                    fty,
                    false,
                    false,
                    false,
                    dict_enabled,
                    cur_def,
                    parent_rep,
                    path_prefix,
                    leaves,
                    depth + 1,
                )?);
            }
            path_prefix.pop();
            let leaf_hi = leaves.len();
            Ok(WriteNode {
                name: String::from(name),
                def_level: cur_def,
                required,
                leaf_lo,
                leaf_hi,
                kind: WriteNodeKind::Struct {
                    fields: child_nodes,
                },
            })
        }
        LogicalType::List(elem_ty) => {
            let inner_def = cur_def
                .checked_add(1)
                .ok_or(WriteError::UnsupportedValue("Parquet def level overflow"))?;
            let inner_rep = parent_rep
                .checked_add(1)
                .ok_or(WriteError::UnsupportedValue("Parquet rep level overflow"))?;
            let leaf_lo = leaves.len();
            path_prefix.push(String::from(name));
            let kind = if is_map {
                let LogicalType::Struct(kv_fields) = elem_ty.unwrap_dict() else {
                    return Err(WriteError::BadOption(
                        "Parquet map_columns target must be List<Struct<key, value>>",
                    ));
                };
                if kv_fields.len() != 2 {
                    return Err(WriteError::BadOption(
                        "Parquet MAP entry struct must have exactly 2 fields (key, value)",
                    ));
                }
                path_prefix.push(String::from("key_value"));
                let key = build_write_node(
                    "key",
                    &kv_fields[0].1,
                    false,
                    false,
                    true,
                    dict_enabled,
                    inner_def,
                    inner_rep,
                    path_prefix,
                    leaves,
                    depth + 1,
                )?;
                let val = build_write_node(
                    "value",
                    &kv_fields[1].1,
                    false,
                    false,
                    false,
                    dict_enabled,
                    inner_def,
                    inner_rep,
                    path_prefix,
                    leaves,
                    depth + 1,
                )?;
                WriteNodeKind::Map {
                    inner_def,
                    inner_rep,
                    key: Box::new(key),
                    val: Box::new(val),
                }
            } else {
                path_prefix.push(String::from("list"));
                let elem = build_write_node(
                    "element",
                    elem_ty,
                    false,
                    false,
                    false,
                    dict_enabled,
                    inner_def,
                    inner_rep,
                    path_prefix,
                    leaves,
                    depth + 1,
                )?;
                WriteNodeKind::List {
                    inner_def,
                    inner_rep,
                    elem: Box::new(elem),
                }
            };
            path_prefix.pop();
            path_prefix.pop();
            Ok(WriteNode {
                name: String::from(name),
                def_level: cur_def,
                required,
                leaf_lo,
                leaf_hi: leaves.len(),
                kind,
            })
        }
        _ => {
            if is_map {
                return Err(WriteError::BadOption(
                    "Parquet map_columns index does not have List<Struct<key, value>> type",
                ));
            }
            let kind = ColKind::from_logical(lt, as_f32)?;
            let leaf_idx = leaves.len();
            let mut full_path = path_prefix.clone();
            full_path.push(String::from(name));
            leaves.push(ColAccumulator::new_nested(
                String::from(name),
                full_path,
                kind,
                cur_def,
                parent_rep,
                required,
                dict_enabled,
            ));
            Ok(WriteNode {
                name: String::from(name),
                def_level: cur_def,
                required,
                leaf_lo: leaf_idx,
                leaf_hi: leaf_idx + 1,
                kind: WriteNodeKind::Leaf { leaf_idx, kind },
            })
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn fill_defs_from_bitmap(
    bm: &ValidityBitmap,
    start: usize,
    count: usize,
    valid_def: u8,
    null_def: u8,
    required: bool,
    out: &mut Vec<u8>,
    valid_count: &mut usize,
) -> Result<(), WriteError> {
    out.reserve(count);
    let mut vc = 0usize;
    if (start & 63) == 0 {
        let words = bm.words();
        let full_words = count >> 6;
        let w0 = start >> 6;
        for &w in &words[w0..w0 + full_words] {
            if w == u64::MAX {
                out.extend_from_slice(&[valid_def; 64]);
                vc += 64;
            } else {
                if required {
                    return Err(WriteError::UnsupportedValue(
                        "Parquet REQUIRED column (e.g. MAP key) cannot be null",
                    ));
                }
                if w == 0 {
                    out.extend_from_slice(&[null_def; 64]);
                } else {
                    let mut blk = [valid_def; 64];
                    let mut nulls = !w;
                    while nulls != 0 {
                        blk[nulls.trailing_zeros() as usize] = null_def;
                        nulls &= nulls - 1;
                    }
                    out.extend_from_slice(&blk);
                    vc += w.count_ones() as usize;
                }
            }
        }
        let done = full_words << 6;
        for i in done..count {
            if bm.is_valid(start + i) {
                out.push(valid_def);
                vc += 1;
            } else {
                if required {
                    return Err(WriteError::UnsupportedValue(
                        "Parquet REQUIRED column (e.g. MAP key) cannot be null",
                    ));
                }
                out.push(null_def);
            }
        }
    } else {
        for i in 0..count {
            if bm.is_valid(start + i) {
                out.push(valid_def);
                vc += 1;
            } else {
                if required {
                    return Err(WriteError::UnsupportedValue(
                        "Parquet REQUIRED column (e.g. MAP key) cannot be null",
                    ));
                }
                out.push(null_def);
            }
        }
    }
    *valid_count = vc;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn shred_col_bulk(
    node: &WriteNode,
    col: &ColumnVector<'_>,
    start: usize,
    count: usize,
    parent_def_arr: Option<&[u8]>,
    parent_def_const: u8,
    parent_rep: RepInput<'_>,
    leaves: &mut [ColAccumulator],
    scratch: &mut Vec<u8>,
) -> Result<(), WriteError> {
    if count == 0 {
        return Ok(());
    }
    if matches!(
        col.data,
        ColumnData::Dictionary { .. } | ColumnData::Constant { .. }
    ) {
        let parent_rep_arr = parent_rep.as_deref();
        for i in 0..count {
            let rep = parent_rep_arr.map_or(0, |r| r[i]);
            let pdef = parent_def_arr.map_or(parent_def_const, |d| d[i]);
            if pdef < parent_def_const {
                shred_null_subtree(node, pdef, rep, leaves)?;
            } else {
                shred_col_row(node, col, start + i, rep, parent_def_const, leaves, scratch)?;
            }
        }
        return Ok(());
    }
    match &node.kind {
        WriteNodeKind::Leaf { leaf_idx, .. } => leaves[*leaf_idx].append_nested_bulk(
            col,
            start,
            count,
            parent_def_arr,
            parent_def_const,
            parent_rep,
            scratch,
        ),
        WriteNodeKind::Struct { fields } => {
            let ColumnData::Struct {
                fields: col_fields, ..
            } = &col.data
            else {
                return Err(MISMATCH);
            };
            if col_fields.len() != fields.len() {
                return Err(MISMATCH);
            }
            let child_defs: Option<Vec<u8>> = match (parent_def_arr, col.validity()) {
                (None, None) => None,
                (None, Some(bm)) => {
                    let mut out = Vec::with_capacity(count);
                    let mut valid_count = 0usize;
                    fill_defs_from_bitmap(
                        bm,
                        start,
                        count,
                        node.def_level,
                        parent_def_const,
                        node.required,
                        &mut out,
                        &mut valid_count,
                    )?;
                    (valid_count < count).then_some(out)
                }
                (Some(pdefs), None) => {
                    let mut out = Vec::with_capacity(count);
                    let nd = node.def_level;
                    out.extend(
                        pdefs
                            .iter()
                            .map(|&pd| if pd == parent_def_const { nd } else { pd }),
                    );
                    Some(out)
                }
                (Some(pdefs), Some(bm)) => {
                    let mut out = Vec::with_capacity(count);
                    for (i, &pd) in pdefs.iter().enumerate() {
                        if pd < parent_def_const {
                            out.push(pd);
                        } else if bm.is_valid(start + i) {
                            out.push(node.def_level);
                        } else {
                            if node.required {
                                return Err(WriteError::UnsupportedValue(
                                    "Parquet REQUIRED column (e.g. MAP key) cannot be null",
                                ));
                            }
                            out.push(parent_def_const);
                        }
                    }
                    Some(out)
                }
            };
            let rep_slice = parent_rep.as_deref();
            for (cn, (_, child_col)) in fields.iter().zip(col_fields.iter()) {
                let child_rep = match rep_slice {
                    None => RepInput::Zero,
                    Some(s) => RepInput::Slice(s),
                };
                shred_col_bulk(
                    cn,
                    child_col,
                    start,
                    count,
                    child_defs.as_deref(),
                    node.def_level,
                    child_rep,
                    leaves,
                    scratch,
                )?;
            }
            Ok(())
        }
        WriteNodeKind::List {
            inner_def,
            inner_rep,
            elem,
        } => {
            let ColumnData::List { offsets, values } = &col.data else {
                return Err(MISMATCH);
            };
            let parent_rep_arr = parent_rep.as_deref();
            if parent_def_arr.is_none()
                && col.validity().is_none()
                && offsets[start..start + count]
                    .iter()
                    .zip(&offsets[start + 1..=start + count])
                    .all(|(&a, &b)| a < b)
            {
                let elem_start = offsets[start] as usize;
                let elem_end = offsets[start + count] as usize;
                let elem_count = elem_end - elem_start;
                let mut child_reps = vec![*inner_rep; elem_count];
                match parent_rep_arr {
                    None => {
                        for &o in &offsets[start..start + count] {
                            child_reps[(o as usize) - elem_start] = 0;
                        }
                    }
                    Some(preps) => {
                        for (&o, &pr) in offsets[start..start + count].iter().zip(preps) {
                            child_reps[(o as usize) - elem_start] = pr;
                        }
                    }
                }
                return shred_col_bulk(
                    elem,
                    values,
                    elem_start,
                    elem_count,
                    None,
                    *inner_def,
                    RepInput::Owned(child_reps),
                    leaves,
                    scratch,
                );
            }
            for i in 0..count {
                let rep = parent_rep_arr.map_or(0, |r| r[i]);
                let pdef = parent_def_arr.map_or(parent_def_const, |d| d[i]);
                if pdef < parent_def_const {
                    shred_null_subtree(node, pdef, rep, leaves)?;
                } else {
                    shred_col_row(node, col, start + i, rep, parent_def_const, leaves, scratch)?;
                }
            }
            Ok(())
        }
        WriteNodeKind::Map {
            inner_def,
            inner_rep,
            key,
            val,
        } => {
            let ColumnData::List { offsets, values } = &col.data else {
                return Err(MISMATCH);
            };
            let parent_rep_arr = parent_rep.as_deref();
            if parent_def_arr.is_none()
                && col.validity().is_none()
                && values.validity().is_none()
                && offsets[start..start + count]
                    .iter()
                    .zip(&offsets[start + 1..=start + count])
                    .all(|(&a, &b)| a < b)
            {
                let ColumnData::Struct {
                    fields: kv_fields, ..
                } = &values.data
                else {
                    return Err(MISMATCH);
                };
                if kv_fields.len() != 2 {
                    return Err(MISMATCH);
                }
                let elem_start = offsets[start] as usize;
                let elem_end = offsets[start + count] as usize;
                let elem_count = elem_end - elem_start;
                let mut child_reps = vec![*inner_rep; elem_count];
                match parent_rep_arr {
                    None => {
                        for &o in &offsets[start..start + count] {
                            child_reps[(o as usize) - elem_start] = 0;
                        }
                    }
                    Some(preps) => {
                        for (&o, &pr) in offsets[start..start + count].iter().zip(preps) {
                            child_reps[(o as usize) - elem_start] = pr;
                        }
                    }
                }
                shred_col_bulk(
                    key,
                    &kv_fields[0].1,
                    elem_start,
                    elem_count,
                    None,
                    *inner_def,
                    RepInput::Slice(&child_reps),
                    leaves,
                    scratch,
                )?;
                return shred_col_bulk(
                    val,
                    &kv_fields[1].1,
                    elem_start,
                    elem_count,
                    None,
                    *inner_def,
                    RepInput::Owned(child_reps),
                    leaves,
                    scratch,
                );
            }
            for i in 0..count {
                let rep = parent_rep_arr.map_or(0, |r| r[i]);
                let pdef = parent_def_arr.map_or(parent_def_const, |d| d[i]);
                if pdef < parent_def_const {
                    shred_null_subtree(node, pdef, rep, leaves)?;
                } else {
                    shred_col_row(node, col, start + i, rep, parent_def_const, leaves, scratch)?;
                }
            }
            Ok(())
        }
    }
}

fn shred_null_subtree(
    node: &WriteNode,
    def: u8,
    rep: u8,
    leaves: &mut [ColAccumulator],
) -> Result<(), WriteError> {
    for lf in &mut leaves[node.leaf_lo..node.leaf_hi] {
        lf.push_nested_null(def, rep);
    }
    Ok(())
}

fn shred_scalar(
    node: &WriteNode,
    val: &ScalarValue,
    rep_level: u8,
    parent_def: u8,
    leaves: &mut [ColAccumulator],
) -> Result<(), WriteError> {
    if val.is_null_or_absent() {
        if node.required {
            return Err(WriteError::UnsupportedValue(
                "Parquet REQUIRED column (e.g. MAP key) cannot be null",
            ));
        }
        return shred_null_subtree(node, parent_def, rep_level, leaves);
    }
    match &node.kind {
        WriteNodeKind::Leaf { leaf_idx, .. } => {
            leaves[*leaf_idx].append_nested_scalar(val, parent_def, rep_level)
        }
        WriteNodeKind::Struct { fields } => {
            let ScalarValue::Struct(sv_fields) = val else {
                return Err(MISMATCH);
            };
            if sv_fields.len() != fields.len() {
                return Err(MISMATCH);
            }
            for (cn, (_, fv)) in fields.iter().zip(sv_fields.iter()) {
                shred_scalar(cn, fv, rep_level, node.def_level, leaves)?;
            }
            Ok(())
        }
        WriteNodeKind::List {
            inner_def,
            inner_rep,
            elem,
        } => {
            let ScalarValue::List(items) = val else {
                return Err(MISMATCH);
            };
            if items.is_empty() {
                return shred_null_subtree(node, node.def_level, rep_level, leaves);
            }
            for (i, item) in items.iter().enumerate() {
                let er = if i == 0 { rep_level } else { *inner_rep };
                shred_scalar(elem, item, er, *inner_def, leaves)?;
            }
            Ok(())
        }
        WriteNodeKind::Map {
            inner_def,
            inner_rep,
            key,
            val: val_node,
        } => {
            let ScalarValue::List(entries) = val else {
                return Err(MISMATCH);
            };
            if entries.is_empty() {
                return shred_null_subtree(node, node.def_level, rep_level, leaves);
            }
            for (i, entry) in entries.iter().enumerate() {
                let ScalarValue::Struct(kv) = entry else {
                    return Err(MISMATCH);
                };
                if kv.len() != 2 {
                    return Err(MISMATCH);
                }
                let er = if i == 0 { rep_level } else { *inner_rep };
                shred_scalar(key, &kv[0].1, er, *inner_def, leaves)?;
                shred_scalar(val_node, &kv[1].1, er, *inner_def, leaves)?;
            }
            Ok(())
        }
    }
}

fn shred_col_row(
    node: &WriteNode,
    col: &ColumnVector<'_>,
    phys: usize,
    rep_level: u8,
    parent_def: u8,
    leaves: &mut [ColAccumulator],
    scratch: &mut Vec<u8>,
) -> Result<(), WriteError> {
    if !col.is_valid(phys) {
        if node.required {
            return Err(WriteError::UnsupportedValue(
                "Parquet REQUIRED column (e.g. MAP key) cannot be null",
            ));
        }
        return shred_null_subtree(node, parent_def, rep_level, leaves);
    }
    if let ColumnData::Dictionary { keys, values } = &col.data {
        return shred_col_row(
            node,
            values,
            keys.get(phys),
            rep_level,
            parent_def,
            leaves,
            scratch,
        );
    }
    if let ColumnData::Constant { value, .. } = &col.data {
        return shred_scalar(node, value, rep_level, parent_def, leaves);
    }
    match &node.kind {
        WriteNodeKind::Leaf { leaf_idx, .. } => {
            leaves[*leaf_idx].append_nested_row(col, phys, parent_def, rep_level, scratch)
        }
        WriteNodeKind::Struct { fields } => {
            let ColumnData::Struct {
                fields: col_fields, ..
            } = &col.data
            else {
                return Err(MISMATCH);
            };
            if col_fields.len() != fields.len() {
                return Err(MISMATCH);
            }
            for (cn, (_, child_col)) in fields.iter().zip(col_fields.iter()) {
                shred_col_row(
                    cn,
                    child_col,
                    phys,
                    rep_level,
                    node.def_level,
                    leaves,
                    scratch,
                )?;
            }
            Ok(())
        }
        WriteNodeKind::List {
            inner_def,
            inner_rep,
            elem,
        } => {
            let ColumnData::List { offsets, values } = &col.data else {
                return Err(MISMATCH);
            };
            let start = offsets[phys] as usize;
            let end = offsets[phys + 1] as usize;
            if start == end {
                return shred_null_subtree(node, node.def_level, rep_level, leaves);
            }
            for (i, ei) in (start..end).enumerate() {
                let er = if i == 0 { rep_level } else { *inner_rep };
                shred_col_row(elem, values, ei, er, *inner_def, leaves, scratch)?;
            }
            Ok(())
        }
        WriteNodeKind::Map {
            inner_def,
            inner_rep,
            key,
            val,
        } => {
            let ColumnData::List { offsets, values } = &col.data else {
                return Err(MISMATCH);
            };
            let start = offsets[phys] as usize;
            let end = offsets[phys + 1] as usize;
            if start == end {
                return shred_null_subtree(node, node.def_level, rep_level, leaves);
            }
            let ColumnData::Struct {
                fields: kv_fields, ..
            } = &values.data
            else {
                return Err(MISMATCH);
            };
            if kv_fields.len() != 2 {
                return Err(MISMATCH);
            }
            for (i, ei) in (start..end).enumerate() {
                if !values.is_valid(ei) {
                    return Err(WriteError::UnsupportedValue(
                        "Parquet MAP entry struct cannot be null",
                    ));
                }
                let er = if i == 0 { rep_level } else { *inner_rep };
                shred_col_row(key, &kv_fields[0].1, ei, er, *inner_def, leaves, scratch)?;
                shred_col_row(val, &kv_fields[1].1, ei, er, *inner_def, leaves, scratch)?;
            }
            Ok(())
        }
    }
}

// Dictionary builder for RLE_DICTIONARY encoding (specialized open-addressed hash tables).

type VarRank = (Vec<u32>, Vec<(u32, u32)>);

struct BuiltDict {
    plain_dict_bytes: Vec<u8>,
    num_entries: usize,
    var_rank: Option<VarRank>,
}

#[derive(Debug, Clone, Default)]
struct EncodeScratch {
    page_buf: Vec<u8>,
    comp_buf: Vec<u8>,
    dict_indices: Vec<u32>,
    dict_slots: Vec<u32>,
    rep_rle: Vec<u8>,
    def_rle: Vec<u8>,
    val_bytes: Vec<u8>,
}

fn build_dict<K: Copy>(
    total: usize,
    sc: &mut EncodeScratch,
    at: impl Fn(usize) -> K,
    eb: impl Fn(K) -> usize,
    hash: impl Fn(K) -> u64,
    eq: impl Fn(K, K) -> bool,
    emit: impl Fn(K, &mut Vec<u8>),
) -> Option<BuiltDict> {
    const PROBE_ROWS: usize = 256;
    let (indices, slots) = (&mut sc.dict_indices, &mut sc.dict_slots);
    let init_slots = (total.min(256) * 2).next_power_of_two().max(64);
    slots.clear();
    slots.resize(init_slots, u32::MAX);
    let (mut uniq, mut bytes) = (Vec::with_capacity(total.min(256)), 0usize);
    indices.clear();
    indices.reserve(total.min(PROBE_ROWS));
    for i in 0..total {
        if i == PROBE_ROWS {
            if uniq.len() * 4 > PROBE_ROWS * 3 {
                return None;
            }
            indices.reserve(total - PROBE_ROWS);
        }
        let (k, mask) = (at(i), slots.len() - 1);
        let mut p = (hash(k) as usize) & mask;
        let code = loop {
            let e = slots[p];
            if e == u32::MAX {
                bytes += eb(k);
                let c = uniq.len();
                if c >= MAX_DICT_ENTRIES
                    || bytes > MAX_DICT_BYTES
                    || (i >= 1024 && c * 4 > (i + 1) * 3)
                {
                    return None;
                }
                uniq.push(k);
                slots[p] = c as u32;
                if uniq.len() * 2 >= slots.len() {
                    let nc = slots.len() * 2;
                    slots.clear();
                    slots.resize(nc, u32::MAX);
                    for (idx, &uk) in uniq.iter().enumerate() {
                        let mut q = (hash(uk) as usize) & (nc - 1);
                        while slots[q] != u32::MAX {
                            q = (q + 1) & (nc - 1);
                        }
                        slots[q] = idx as u32;
                    }
                }
                break c as u32;
            }
            if eq(uniq[e as usize], k) {
                break e;
            }
            p = (p + 1) & mask;
        };
        indices.push(code);
    }
    let mut plain_dict_bytes = Vec::with_capacity(bytes);
    uniq.iter().for_each(|&uk| emit(uk, &mut plain_dict_bytes));
    Some(BuiltDict {
        plain_dict_bytes,
        num_entries: uniq.len(),
        var_rank: None,
    })
}

fn try_build_dictionary(
    buf: &ColBuffer,
    kind: ColKind,
    sc: &mut EncodeScratch,
) -> Option<BuiltDict> {
    let n = match buf {
        ColBuffer::Fixed { width, data } => data.len() / *width,
        ColBuffer::VarBytes { offsets, .. } => offsets.len().saturating_sub(1),
        ColBuffer::VarDict(_) => return None,
    };
    if n == 0 || matches!(kind, ColKind::Bool | ColKind::Null) {
        return None;
    }
    const FIB: u64 = 0x9E37_79B9_7F4A_7C15;
    match buf {
        ColBuffer::Fixed { width: 8, data: d } => {
            let chunks = d.as_chunks::<8>().0;
            build_dict(
                n,
                sc,
                |i| u64::from_le_bytes(chunks[i]),
                |_| 8,
                |v| v.wrapping_mul(FIB) >> 32,
                |a, b| a == b,
                |v, o| o.extend_from_slice(&v.to_le_bytes()),
            )
        }
        ColBuffer::VarBytes {
            data: d,
            offsets: o,
        } => {
            let ld4 = |b: &[u8]| u64::from(u32::from_le_bytes(b.try_into().unwrap()));
            let ld8 = |b: &[u8]| u64::from_le_bytes(b.try_into().unwrap());
            let mut bd = build_dict(
                n,
                sc,
                |i| {
                    let (s, e) = (o[i] + 4, o[i + 1]);
                    let b = &d[s as usize..e as usize];
                    let n = b.len();
                    let tag = if (4..=8).contains(&n) {
                        ld4(&b[..4]) | (ld4(&b[n - 4..]) << 32)
                    } else if n > 16 {
                        ld8(&b[..8])
                            ^ ld8(&b[n - 8..]).rotate_left(17)
                            ^ ld8(&b[(n >> 1) - 4..(n >> 1) + 4]).rotate_left(33)
                    } else if n > 8 {
                        ld8(&b[..8]) ^ ld8(&b[n - 8..]).rotate_left(17)
                    } else {
                        b.iter()
                            .enumerate()
                            .fold(0u64, |a, (k, &c)| a | (u64::from(c) << (k * 8)))
                    };
                    (s, e, tag)
                },
                |(s, e, _)| (e - s) as usize + 4,
                |(s, e, tag)| {
                    (tag.rotate_left(32) ^ tag ^ u64::from(e - s)).wrapping_mul(FIB) >> 32
                },
                |(a, b, ta), (c, e, tc)| {
                    ta == tc
                        && (b - a) == (e - c)
                        && ((b - a) <= 8 || d[a as usize..b as usize] == d[c as usize..e as usize])
                },
                |(s, e, _), out| {
                    out.extend_from_slice(&d[s as usize - 4..e as usize]);
                },
            )?;
            let (mut spans, mut off, mut all_short) =
                (Vec::with_capacity(bd.num_entries), 0usize, true);
            while off + 4 <= bd.plain_dict_bytes.len() {
                let l = ld4(&bd.plain_dict_bytes[off..off + 4]) as usize;
                all_short &= l <= MAX_STAT_BYTES;
                spans.push(((off + 4) as u32, (off + 4 + l) as u32));
                off += 4 + l;
            }
            if all_short && spans.len() == bd.num_entries {
                let mut order: Vec<u32> = (0..bd.num_entries as u32).collect();
                order.sort_unstable_by(|&a, &b| {
                    let ((sa, ea), (sb, eb)) = (spans[a as usize], spans[b as usize]);
                    bd.plain_dict_bytes[sa as usize..ea as usize]
                        .cmp(&bd.plain_dict_bytes[sb as usize..eb as usize])
                });
                let mut rank = vec![0u32; bd.num_entries];
                for (r, &c) in order.iter().enumerate() {
                    rank[c as usize] = r as u32;
                }
                bd.var_rank = Some((rank, order.iter().map(|&c| spans[c as usize]).collect()));
            }
            Some(bd)
        }
        ColBuffer::Fixed { width: w, data: d } => build_dict(
            n,
            sc,
            |i| i,
            |_| *w,
            |i| hash_bytes(&d[i * *w..(i + 1) * *w], DICT_HASH_SEED),
            |a, b| d[a * *w..(a + 1) * *w] == d[b * *w..(b + 1) * *w],
            |i, out| out.extend_from_slice(&d[i * *w..(i + 1) * *w]),
        ),
        ColBuffer::VarDict(_) => None,
    }
}

fn encode_plain_values(buf: &ColBuffer, start: usize, count: usize, out: &mut Vec<u8>) {
    if count == 0 {
        return;
    }
    match buf {
        ColBuffer::Fixed { width: 1, data } => {
            out.reserve(count.div_ceil(8));
            for ch in data[start..start + count].chunks(8) {
                out.push(
                    ch.iter()
                        .enumerate()
                        .fold(0u8, |b, (k, &x)| b | (u8::from(x != 0) << k)),
                );
            }
        }
        ColBuffer::Fixed { width, data } => {
            out.extend_from_slice(&data[start * *width..(start + count) * *width]);
        }
        ColBuffer::VarBytes { data, offsets } => {
            out.extend_from_slice(&data[offsets[start] as usize..offsets[start + count] as usize]);
        }
        ColBuffer::VarDict(_) => {}
    }
}

fn plain_slice(buf: &ColBuffer, start: usize, count: usize) -> Option<&[u8]> {
    if count == 0 {
        return Some(&[]);
    }
    match buf {
        ColBuffer::Fixed { width: 1, .. } | ColBuffer::VarDict(_) => None,
        ColBuffer::Fixed { width, data } => Some(&data[start * *width..(start + count) * *width]),
        ColBuffer::VarBytes { data, offsets } => {
            Some(&data[offsets[start] as usize..offsets[start + count] as usize])
        }
    }
}

// Metadata records & Thrift encoding.

#[derive(Debug, Clone)]
struct PageIdx((i64, i32, i64), bool, Vec<u8>, Vec<u8>, i64);

#[derive(Debug, Clone)]
struct ColumnChunkRecord {
    sizes: (i64, i64),
    num_values: i64,
    encoding: Encoding,
    data_off: i64,
    dict_off: Option<i64>,
    stats: StatTracker,
    pages: Vec<PageIdx>,
    valid_page_stats: bool,
    idx: [Option<(i64, i32)>; 2],
}

#[derive(Debug, Clone)]
struct RowGroupRecord {
    columns: Vec<ColumnChunkRecord>,
    num_rows: i64,
    file_offset: i64,
}

fn finish_page_frame(
    w: Cw,
    raw_len: usize,
    parts: &[&[u8]],
    bytes: &mut Vec<u8>,
    tots: &mut (i64, i64),
) -> Result<(i64, i32), WriteError> {
    let hdr = w.finish();
    let payload_len: usize = parts.iter().map(|p| p.len()).sum();
    let (off, comp) = (
        bytes.len() as i64,
        to_i32(hdr.len() + payload_len, "Parquet page > 2 GiB")?,
    );
    tots.0 += (hdr.len() + raw_len) as i64;
    tots.1 += i64::from(comp);
    bytes.extend_from_slice(&hdr);
    for p in parts {
        bytes.extend_from_slice(p);
    }
    Ok((off, comp))
}

fn push_page(
    pt: PageType,
    raw_len: usize,
    payload: &[u8],
    body: (i16, &[i32]),
    bytes: &mut Vec<u8>,
    tots: &mut (i64, i64),
) -> Result<(i64, i32), WriteError> {
    let mut w = Cw::default();
    w.f32(1, pt as i32);
    w.f32(2, to_i32(raw_len, "Parquet page > 2 GiB")?);
    w.f32(3, to_i32(payload.len(), "Parquet page > 2 GiB")?);
    w.fstruct(body.0, |s| {
        for (i, &v) in body.1.iter().enumerate() {
            s.f32((i + 1) as i16, v);
        }
    });
    finish_page_frame(w, raw_len, &[payload], bytes, tots)
}

#[allow(clippy::too_many_arguments)]
fn push_page_v2(
    num_values: i32,
    num_nulls: i32,
    num_rows: i32,
    encoding: Encoding,
    rep_bytes: &[u8],
    def_bytes: &[u8],
    uncomp_val_len: usize,
    comp_vals: &[u8],
    is_compressed: bool,
    bytes: &mut Vec<u8>,
    tots: &mut (i64, i64),
) -> Result<(i64, i32), WriteError> {
    let levels_len = rep_bytes.len() + def_bytes.len();
    let raw_len = levels_len
        .checked_add(uncomp_val_len)
        .ok_or(WriteError::UnsupportedValue("Parquet V2 page > 2 GiB"))?;
    let comp_len = levels_len
        .checked_add(comp_vals.len())
        .ok_or(WriteError::UnsupportedValue("Parquet V2 page > 2 GiB"))?;
    let mut w = Cw::default();
    w.f32(1, PageType::DataPageV2 as i32);
    w.f32(2, to_i32(raw_len, "Parquet page > 2 GiB")?);
    w.f32(3, to_i32(comp_len, "Parquet page > 2 GiB")?);
    w.fstruct(8, |s| {
        s.f32(1, num_values);
        s.f32(2, num_nulls);
        s.f32(3, num_rows);
        s.f32(4, encoding as i32);
        s.f32(5, def_bytes.len() as i32);
        s.f32(6, rep_bytes.len() as i32);
        s.hdr(7, if is_compressed { CT_TRUE } else { CT_FALSE });
    });
    finish_page_frame(w, raw_len, &[rep_bytes, def_bytes, comp_vals], bytes, tots)
}

fn encode_column_index(kind: ColKind, pages: &[PageIdx]) -> Vec<u8> {
    let (mut prev, mut asc, mut desc, mut nn) = (None::<(&[u8], &[u8])>, true, true, 0usize);
    for p in pages.iter().filter(|p| !p.1) {
        nn += 1;
        if let Some((plo, phi)) = prev {
            asc &= kind.cmp_stat(plo, &p.2) != Ordering::Greater
                && kind.cmp_stat(phi, &p.3) != Ordering::Greater;
            desc &= kind.cmp_stat(plo, &p.2) != Ordering::Less
                && kind.cmp_stat(phi, &p.3) != Ordering::Less;
        }
        prev = Some((&p.2, &p.3));
    }
    let ord = if nn <= 1 {
        0
    } else if asc {
        1
    } else {
        i32::from(desc) * 2
    };
    let mut w = Cw::default();
    w.flist(1, CT_TRUE, pages.len());
    pages.iter().for_each(|p| w.0.push(u8::from(p.1)));
    w.flist(2, CT_BIN, pages.len());
    pages.iter().for_each(|p| w.bin(&p.2));
    w.flist(3, CT_BIN, pages.len());
    pages.iter().for_each(|p| w.bin(&p.3));
    w.f32(4, ord);
    w.flist(5, CT_I64, pages.len());
    pages.iter().for_each(|p| w.zz(p.4));
    w.finish()
}

fn write_schema_element(w: &mut Cw, name: &str, kind: ColKind, required: bool) {
    w.elem(|w| {
        w.f32(1, kind.physical() as i32);
        if matches!(kind, ColKind::Decimal { w: 16, .. }) {
            w.f32(2, 16);
        }
        let rep = if required {
            RepetitionType::Required
        } else {
            RepetitionType::Optional
        };
        w.f32(3, rep as i32);
        w.fbin(4, name.as_bytes());
        let lt = |w: &mut Cw, u: i16, f: &dyn Fn(&mut Cw)| w.fstruct(10, |w| w.fstruct(u, f));
        match kind {
            ColKind::Utf8 => {
                w.f32(6, 0);
                lt(w, 1, &|_| {});
            }
            ColKind::Decimal { p, s, .. } => {
                w.f32(6, 5);
                w.f32(7, i32::from(s));
                w.f32(8, i32::from(p));
                lt(w, 5, &|dw| {
                    dw.f32(1, i32::from(s));
                    dw.f32(2, i32::from(p));
                });
            }
            ColKind::Date32 => {
                w.f32(6, 6);
                lt(w, 6, &|_| {});
            }
            ColKind::Timestamp64 { unit, tz_id } => {
                let (ct, uf) = match unit {
                    TimeUnit::Second | TimeUnit::Millisecond => (Some(9), 1),
                    TimeUnit::Microsecond => (Some(10), 2),
                    TimeUnit::Nanosecond => (None, 3),
                };
                if let Some(c) = ct.filter(|_| tz_id != 0) {
                    w.f32(6, c);
                }
                lt(w, 8, &|tw| {
                    tw.hdr(1, if tz_id != 0 { CT_TRUE } else { CT_FALSE });
                    tw.fstruct(2, |uw| uw.fstruct(uf, |_| {}));
                });
            }
            ColKind::UInt64 => {
                w.f32(6, 14);
                lt(w, 10, &|iw| {
                    iw.hdr(1, CT_BYTE);
                    iw.0.push(64);
                    iw.hdr(2, CT_FALSE);
                });
            }
            ColKind::Null => lt(w, 11, &|_| {}),
            _ => {}
        }
    });
}

fn write_node_schema_elements(w: &mut Cw, node: &WriteNode) {
    let rep = if node.required {
        RepetitionType::Required
    } else {
        RepetitionType::Optional
    };
    match &node.kind {
        WriteNodeKind::Leaf { kind, .. } => {
            write_schema_element(w, &node.name, *kind, node.required);
        }
        WriteNodeKind::Struct { fields } => {
            w.elem(|w| {
                w.f32(3, rep as i32);
                w.fbin(4, node.name.as_bytes());
                w.f32(5, fields.len() as i32);
            });
            for f in fields {
                write_node_schema_elements(w, f);
            }
        }
        WriteNodeKind::List { .. } | WriteNodeKind::Map { .. } => {
            let (ct, lt, rep_name, n_kids) = match &node.kind {
                WriteNodeKind::List { .. } => (3, 3, &b"list"[..], 1),
                WriteNodeKind::Map { .. } => (1, 2, &b"key_value"[..], 2),
                _ => unreachable!(),
            };
            w.elem(|w| {
                w.f32(3, rep as i32);
                w.fbin(4, node.name.as_bytes());
                w.f32(5, 1);
                w.f32(6, ct);
                w.fstruct(10, |w| w.fstruct(lt, |_| {}));
            });
            w.elem(|w| {
                w.f32(3, RepetitionType::Repeated as i32);
                w.fbin(4, rep_name);
                w.f32(5, n_kids);
            });
            match &node.kind {
                WriteNodeKind::List { elem, .. } => write_node_schema_elements(w, elem),
                WriteNodeKind::Map { key, val, .. } => {
                    write_node_schema_elements(w, key);
                    write_node_schema_elements(w, val);
                }
                _ => unreachable!(),
            }
        }
    }
}

fn encode_file_metadata(
    top_nodes: &[WriteNode],
    cols: &[ColAccumulator],
    codec: CompressionCodec,
    total_rows: i64,
    rgs: &[RowGroupRecord],
) -> Vec<u8> {
    let mut w = Cw::default();
    w.f32(1, 2);
    let total_elems: usize = if top_nodes.is_empty() {
        1 + cols.len()
    } else {
        1 + top_nodes
            .iter()
            .map(WriteNode::schema_elem_count)
            .sum::<usize>()
    };
    let root_children = if top_nodes.is_empty() {
        cols.len()
    } else {
        top_nodes.len()
    };
    w.flist(2, CT_STRUCT, total_elems);
    w.elem(|w| {
        w.fbin(4, b"schema");
        w.f32(5, root_children as i32);
    });
    if top_nodes.is_empty() {
        for c in cols {
            write_schema_element(&mut w, &c.name, c.kind, c.required);
        }
    } else {
        for n in top_nodes {
            write_node_schema_elements(&mut w, n);
        }
    }
    w.f64(3, total_rows);
    w.flist(4, CT_STRUCT, rgs.len());
    for (ord, rg) in rgs.iter().enumerate() {
        w.elem(|w| {
            w.flist(1, CT_STRUCT, rg.columns.len());
            for (ci, cc) in rg.columns.iter().enumerate() {
                let col = &cols[ci];
                let encs: &[Encoding] = if cc.dict_off.is_some() {
                    &[Encoding::Rle, Encoding::Plain, Encoding::RleDictionary]
                } else {
                    match cc.encoding {
                        Encoding::DeltaBinaryPacked => {
                            &[Encoding::Rle, Encoding::DeltaBinaryPacked]
                        }
                        Encoding::ByteStreamSplit => &[Encoding::Rle, Encoding::ByteStreamSplit],
                        _ => &[Encoding::Rle, Encoding::Plain],
                    }
                };
                w.elem(|w| {
                    w.f64(2, cc.dict_off.unwrap_or(cc.data_off));
                    w.fstruct(3, |m| {
                        m.f32(1, col.kind.physical() as i32);
                        m.flist(2, CT_I32, encs.len());
                        encs.iter().for_each(|&e| m.zz(i64::from(e as i32)));
                        m.flist(3, CT_BIN, col.path.len());
                        for seg in &col.path {
                            m.bin(seg.as_bytes());
                        }
                        m.f32(4, codec as i32);
                        m.f64(5, cc.num_values);
                        m.f64(6, cc.sizes.0);
                        m.f64(7, cc.sizes.1);
                        m.f64(9, cc.data_off);
                        if let Some(d) = cc.dict_off {
                            m.f64(11, d);
                        }
                        m.fstruct(12, |s| {
                            s.f64(3, cc.stats.null_count);
                            if !cc.stats.has_nan
                                && let (Some(lo), Some(hi)) = (&cc.stats.min, &cc.stats.max)
                            {
                                s.fbin(5, hi);
                                s.fbin(6, lo);
                            }
                        });
                    });
                    for (fid, loc) in [(4, cc.idx[0]), (6, cc.idx[1])] {
                        if let Some((o, n)) = loc {
                            w.f64(fid, o);
                            w.f32(fid + 1, n);
                        }
                    }
                });
            }
            w.f64(2, rg.columns.iter().map(|c| c.sizes.0).sum());
            w.f64(3, rg.num_rows);
            w.f64(5, rg.file_offset);
            w.f64(6, rg.columns.iter().map(|c| c.sizes.1).sum());
            w.fi(7, CT_I16, ord as i64);
        });
    }
    w.fbin(6, b"stury");
    w.finish()
}

// Column-chunk encoder + worker-local parallel BatchChunkBuilder.

struct EncodedRg(usize, Vec<u8>, Vec<ColumnChunkRecord>);

fn encode_levels_rle_append(levels: Option<&[u8]>, count: usize, max_level: u8, out: &mut Vec<u8>) {
    if max_level == 0 || count == 0 {
        return;
    }
    let bw = bit_width_u32(u32::from(max_level));
    if let Some(vals) = levels {
        encode_rle_hybrid_u8(vals, bw, out);
    } else {
        write_uleb128((count as u64) << 1, out);
        out.push(max_level);
    }
}

fn encode_levels_rle(levels: Option<&[u8]>, count: usize, max_level: u8, out: &mut Vec<u8>) {
    out.clear();
    encode_levels_rle_append(levels, count, max_level, out);
}

#[inline]
fn find_rep_page_end(
    reps: &[u8],
    val_pos: usize,
    max_rep: u8,
    target_rows: usize,
) -> (usize, usize) {
    let len = reps.len();
    let (mut e, mut pr) = (val_pos, 0usize);
    if max_rep == 1 {
        while e + 8 <= len && pr + 8 <= target_rows {
            let w = u64::from_le_bytes(reps[e..e + 8].try_into().unwrap());
            let ones = (w.wrapping_mul(0x0101_0101_0101_0101) >> 56) as usize;
            pr += 8 - ones;
            e += 8;
        }
    }
    while e < len {
        if reps[e] == 0 {
            if pr >= target_rows && e > val_pos {
                break;
            }
            pr += 1;
        }
        e += 1;
    }
    (e, pr)
}

fn encode_delta_values(
    buf: &ColBuffer,
    kind: ColKind,
    start: usize,
    count: usize,
    out: &mut Vec<u8>,
) {
    let ColBuffer::Fixed { width, data } = buf else {
        return;
    };
    let slice = &data[start * *width..(start + count) * *width];
    match kind.physical() {
        PhysicalType::Int32 => {
            let vals: Vec<i32> = slice
                .as_chunks::<4>()
                .0
                .iter()
                .map(|&c| i32::from_le_bytes(c))
                .collect();
            encode_delta_binary_packed_i32(&vals, out);
        }
        PhysicalType::Int64 => {
            let vals: Vec<i64> = slice
                .as_chunks::<8>()
                .0
                .iter()
                .map(|&c| i64::from_le_bytes(c))
                .collect();
            encode_delta_binary_packed_i64(&vals, out);
        }
        _ => {}
    }
}

fn encode_column_into(
    col: &ColAccumulator,
    _rg_rows: usize,
    opts: &ParquetWriteOptions,
    sc: &mut EncodeScratch,
    bytes: &mut Vec<u8>,
) -> Result<ColumnChunkRecord, WriteError> {
    let (kind, codec) = (col.kind, opts.compression);
    let use_delta = opts.delta_binary_packed
        && matches!(kind.physical(), PhysicalType::Int32 | PhysicalType::Int64);
    let use_bss = opts.byte_stream_split && matches!(kind, ColKind::Float32 | ColKind::Float64);
    let is_v1 = !opts.data_page_v2 && !use_delta && !use_bss;
    let is_flat_v1 = col.max_rep == 0 && col.max_def == 1;

    let mut owned_dict: Option<BuiltDict> = None;
    let mut borrowed_var_rank: Option<VarRank> = None;
    let borrowed_vd: Option<&VarDictBuilder> = match &col.values {
        ColBuffer::VarDict(vd) if !use_delta && !use_bss && opts.dictionary_encoding => {
            if vd.indices.is_empty() {
                None
            } else {
                borrowed_var_rank = vd.build_var_rank();
                Some(vd)
            }
        }
        ColBuffer::VarBytes { .. }
            if col.dict_enabled && matches!(kind, ColKind::Utf8 | ColKind::Binary) =>
        {
            None
        }
        _ => {
            if !use_delta && !use_bss && opts.dictionary_encoding {
                owned_dict = try_build_dictionary(&col.values, kind, sc);
            }
            None
        }
    };

    let (page_buf, comp_buf, sc_dict_indices, rep_rle, def_rle, val_bytes) = (
        &mut sc.page_buf,
        &mut sc.comp_buf,
        &sc.dict_indices,
        &mut sc.rep_rle,
        &mut sc.def_rle,
        &mut sc.val_bytes,
    );
    let (has_dict, dict_plain, dict_n, dict_indices, var_rank): (
        bool,
        &[u8],
        usize,
        &[u32],
        Option<&VarRank>,
    ) = if let Some(vd) = borrowed_vd {
        (
            true,
            vd.plain_bytes.as_slice(),
            vd.entries.len(),
            vd.indices.as_slice(),
            borrowed_var_rank.as_ref(),
        )
    } else if let Some(d) = &owned_dict {
        (
            true,
            d.plain_dict_bytes.as_slice(),
            d.num_entries,
            sc_dict_indices.as_slice(),
            d.var_rank.as_ref(),
        )
    } else {
        (false, &[], 0, &[], None)
    };

    let (mut dict_off, mut sizes) = (None, (0i64, 0i64));
    if has_dict {
        dict_off = Some(bytes.len() as i64);
        let p = compress_page(codec, dict_plain, comp_buf)?;
        let n = to_i32(dict_n, "Parquet dict > i32::MAX")?;
        push_page(
            PageType::DictionaryPage,
            dict_plain.len(),
            p,
            (7, &[n, Encoding::Plain as i32]),
            bytes,
            &mut sizes,
        )?;
    }
    let data_enc = if has_dict {
        Encoding::RleDictionary
    } else if use_delta {
        Encoding::DeltaBinaryPacked
    } else if use_bss {
        Encoding::ByteStreamSplit
    } else {
        Encoding::Plain
    };
    let (data_off, mut stats, mut pages, mut valid_page_stats) =
        (bytes.len() as i64, StatTracker::default(), Vec::new(), true);
    let (mut nn, mut val_pos, mut row_idx) = (0usize, 0usize, 0usize);
    let dbw = if has_dict {
        (32 - (dict_n.saturating_sub(1) as u32).leading_zeros()).max(1) as u8
    } else {
        0u8
    };

    while val_pos < col.len {
        let (end, page_rows) = if let Some(reps) = col.rep_levels.as_deref() {
            find_rep_page_end(reps, val_pos, col.max_rep, opts.page_rows)
        } else {
            let e = (val_pos + opts.page_rows).min(col.len);
            (e, e - val_pos)
        };
        let cnt = end - val_pos;
        let (defs, nv) = match col.def_levels.as_deref() {
            None => (None, cnt),
            Some(all) => {
                let s = &all[val_pos..end];
                let md = col.max_def;
                (Some(s), s.iter().map(|&d| usize::from(d == md)).sum())
            }
        };
        let ps = if nv > 0
            && let Some((rank, by_rank)) = var_rank
        {
            let (lo_r, hi_r) = if rank.len() <= 64 {
                let mut seen = 0u64;
                for &c in &dict_indices[nn..nn + nv] {
                    seen |= 1u64 << (c & 63);
                }
                let (mut lo, mut hi) = (u32::MAX, 0u32);
                while seen != 0 {
                    let c = seen.trailing_zeros() as usize;
                    let r = rank[c];
                    lo = lo.min(r);
                    hi = hi.max(r);
                    seen &= seen - 1;
                }
                (lo, hi)
            } else {
                dict_indices[nn..nn + nv]
                    .iter()
                    .fold((u32::MAX, 0u32), |(lo, hi), &c| {
                        let r = rank[c as usize];
                        (lo.min(r), hi.max(r))
                    })
            };
            let ((ls, le), (hs, he)) = (by_rank[lo_r as usize], by_rank[hi_r as usize]);
            let mut st = StatTracker {
                null_count: (cnt - nv) as i64,
                ..Default::default()
            };
            st.set(
                &dict_plain[ls as usize..le as usize],
                &dict_plain[hs as usize..he as usize],
            );
            st
        } else {
            compute_page_stats(&col.values, kind, nn, nv, (cnt - nv) as i64)
        };
        stats.merge_from(kind, &ps);
        valid_page_stats &= !ps.bounds_invalid;

        let nr_vals = to_i32(cnt, "Parquet page values > i32::MAX")?;
        let rle = Encoding::Rle as i32;
        let (off, size) = if is_v1 {
            page_buf.clear();
            if col.max_rep > 0 {
                let reps_slice = col.rep_levels.as_deref().map(|r| &r[val_pos..end]);
                let hdr_pos = page_buf.len();
                page_buf.extend_from_slice(&[0; 4]);
                encode_levels_rle_append(reps_slice, cnt, col.max_rep, page_buf);
                let rl = u32::try_from(page_buf.len() - hdr_pos - 4)
                    .map_err(|_| WriteError::UnsupportedValue("Parquet rep levels > 4 GiB"))?;
                page_buf[hdr_pos..hdr_pos + 4].copy_from_slice(&rl.to_le_bytes());
            }
            if col.max_def > 0 {
                let hdr_pos = page_buf.len();
                page_buf.extend_from_slice(&[0; 4]);
                encode_levels_rle_append(defs, cnt, col.max_def, page_buf);
                let dl = u32::try_from(page_buf.len() - hdr_pos - 4)
                    .map_err(|_| WriteError::UnsupportedValue("Parquet def levels > 4 GiB"))?;
                page_buf[hdr_pos..hdr_pos + 4].copy_from_slice(&dl.to_le_bytes());
            }
            let (raw_len, p) = if has_dict {
                page_buf.push(dbw);
                if nv > 0 {
                    encode_rle_hybrid(&dict_indices[nn..nn + nv], dbw, page_buf);
                }
                (page_buf.len(), compress_page(codec, page_buf, comp_buf)?)
            } else if is_flat_v1
                && codec == CompressionCodec::Snappy
                && let Some(plain) = plain_slice(&col.values, nn, nv)
            {
                let raw_len = page_buf
                    .len()
                    .checked_add(plain.len())
                    .ok_or(WriteError::UnsupportedValue("Parquet page > 2 GiB"))?;
                to_i32(raw_len, "Parquet page > 2 GiB")?;
                let n = match &col.values {
                    ColBuffer::Fixed { width, .. } if *width >= 4 => {
                        let fast8 = *width == 8
                            && matches!(
                                kind,
                                ColKind::Int64
                                    | ColKind::UInt64
                                    | ColKind::Timestamp64 { .. }
                                    | ColKind::Decimal { w: 8, .. }
                            )
                            && plain.len() >= 16
                            && ps.min.as_deref().is_some_and(|lo| {
                                ps.max.as_deref().is_some_and(|hi| {
                                    lo.len() == 8 && hi.len() == 8 && lo[4..8] == hi[4..8]
                                })
                            });
                        if fast8 {
                            compress_snappy_fixed8(page_buf, plain, comp_buf)
                        } else if *width == 8 {
                            compress_snappy_parts::<8>(page_buf, plain, comp_buf)
                        } else {
                            compress_snappy_parts::<4>(page_buf, plain, comp_buf)
                        }
                    }
                    ColBuffer::VarBytes { data, offsets } if nv >= 64 => {
                        compress_snappy_varbytes(page_buf, data, &offsets[nn..=nn + nv], comp_buf)
                            .unwrap_or_else(|| {
                                compress_snappy_parts::<1>(page_buf, plain, comp_buf)
                            })
                    }
                    _ => compress_snappy_parts::<1>(page_buf, plain, comp_buf),
                };
                (raw_len, &comp_buf[..n])
            } else {
                encode_plain_values(&col.values, nn, nv, page_buf);
                (page_buf.len(), compress_page(codec, page_buf, comp_buf)?)
            };
            push_page(
                PageType::DataPage,
                raw_len,
                p,
                (5, &[nr_vals, data_enc as i32, rle, rle]),
                bytes,
                &mut sizes,
            )?
        } else {
            let reps_slice = col.rep_levels.as_deref().map(|r| &r[val_pos..end]);
            encode_levels_rle(reps_slice, cnt, col.max_rep, rep_rle);
            encode_levels_rle(defs, cnt, col.max_def, def_rle);
            val_bytes.clear();
            if has_dict {
                val_bytes.push(dbw);
                if nv > 0 {
                    encode_rle_hybrid(&dict_indices[nn..nn + nv], dbw, val_bytes);
                }
            } else if use_delta {
                encode_delta_values(&col.values, kind, nn, nv, val_bytes);
            } else if use_bss {
                if let Some(plain) = plain_slice(&col.values, nn, nv) {
                    let w = if kind == ColKind::Float32 { 4 } else { 8 };
                    encode_byte_stream_split(plain, w, val_bytes);
                }
            } else {
                encode_plain_values(&col.values, nn, nv, val_bytes);
            }
            if opts.data_page_v2 {
                let is_comp = codec != CompressionCodec::Uncompressed && !val_bytes.is_empty();
                let comp_vals = if is_comp {
                    compress_page(codec, val_bytes, comp_buf)?
                } else {
                    val_bytes.as_slice()
                };
                push_page_v2(
                    nr_vals,
                    to_i32(cnt - nv, "Parquet page nulls > i32::MAX")?,
                    to_i32(page_rows, "Parquet page rows > i32::MAX")?,
                    data_enc,
                    rep_rle,
                    def_rle,
                    val_bytes.len(),
                    comp_vals,
                    is_comp,
                    bytes,
                    &mut sizes,
                )?
            } else {
                page_buf.clear();
                for (max_l, rle_b, msg) in [
                    (
                        col.max_rep,
                        rep_rle.as_slice(),
                        "Parquet rep levels > 4 GiB",
                    ),
                    (
                        col.max_def,
                        def_rle.as_slice(),
                        "Parquet def levels > 4 GiB",
                    ),
                ] {
                    if max_l > 0 {
                        let l = u32::try_from(rle_b.len())
                            .map_err(|_| WriteError::UnsupportedValue(msg))?;
                        page_buf.extend_from_slice(&l.to_le_bytes());
                        page_buf.extend_from_slice(rle_b);
                    }
                }
                page_buf.extend_from_slice(val_bytes);
                let p = compress_page(codec, page_buf, comp_buf)?;
                push_page(
                    PageType::DataPage,
                    page_buf.len(),
                    p,
                    (5, &[nr_vals, data_enc as i32, rle, rle]),
                    bytes,
                    &mut sizes,
                )?
            }
        };
        pages.push(PageIdx(
            (off, size, row_idx as i64),
            nv == 0,
            ps.min.unwrap_or_default(),
            ps.max.unwrap_or_default(),
            ps.null_count,
        ));
        nn += nv;
        val_pos = end;
        row_idx += page_rows;
    }

    Ok(ColumnChunkRecord {
        sizes,
        num_values: col.len as i64,
        encoding: data_enc,
        data_off,
        dict_off,
        stats,
        pages,
        valid_page_stats,
        idx: [None, None],
    })
}

#[derive(Debug, Clone, Default)]
struct ParquetChunkBuilder {
    opts: ParquetWriteOptions,
    cols: Vec<ColAccumulator>,
    top_nodes: Vec<WriteNode>,
    top_schema: Vec<LogicalType>,
    has_nested: bool,
    rg_rows: usize,
    scratch: Vec<u8>,
    enc: EncodeScratch,
}

impl ParquetChunkBuilder {
    fn encode_rg_into(
        &mut self,
        rg_bytes: &mut Vec<u8>,
    ) -> Result<(usize, Vec<ColumnChunkRecord>), WriteError> {
        rg_bytes.clear();
        let (rg_rows, mut cols) = (self.rg_rows, Vec::with_capacity(self.cols.len()));
        for col in &self.cols {
            let rec = encode_column_into(col, rg_rows, &self.opts, &mut self.enc, rg_bytes)?;
            cols.push(rec);
        }
        self.cols.iter_mut().for_each(ColAccumulator::clear);
        self.rg_rows = 0;
        Ok((rg_rows, cols))
    }

    fn encode_chunk(&mut self) -> Result<EncodedChunk, WriteError> {
        let est: usize = self.cols.iter().map(ColAccumulator::approx_bytes).sum();
        let mut rg_bytes = Vec::with_capacity(est.min(4 << 20));
        let (rg_rows, cols) = self.encode_rg_into(&mut rg_bytes)?;
        Ok(EncodedChunk {
            rows: rg_rows,
            payload: Box::new(EncodedRg(rg_rows, rg_bytes, cols)),
        })
    }
    fn push_batch_with(
        &mut self,
        batch: &VectorBatch<'_>,
        mut on_full: impl FnMut(&mut Self) -> Result<(), WriteError>,
    ) -> Result<(), WriteError> {
        let expected_cols = if self.has_nested {
            self.top_nodes.len()
        } else {
            self.cols.len()
        };
        if batch.columns.len() != expected_cols {
            return Err(WriteError::BadOption("batch column count mismatch"));
        }
        for (ci, col) in batch.columns.iter().enumerate() {
            let ok = if self.has_nested {
                col.logical_type.unwrap_dict() == self.top_schema[ci].unwrap_dict()
            } else {
                ColKind::from_logical(&col.logical_type, self.opts.float32_columns.contains(&ci))?
                    == self.cols[ci].kind
            };
            if !ok {
                return Err(WriteError::BadOption("batch column logical type mismatch"));
            }
        }
        let sel = batch.sel.as_deref();
        let mut off = 0usize;
        while off < batch.len() {
            let take = (batch.len() - off)
                .min(self.opts.row_group_rows.saturating_sub(self.rg_rows).max(1));
            for (ci, col) in batch.columns.iter().enumerate() {
                if !self.has_nested {
                    self.cols[ci].append_batch(col, sel, off, take, &mut self.scratch)?;
                } else if let WriteNodeKind::Leaf { leaf_idx, .. } = self.top_nodes[ci].kind {
                    self.cols[leaf_idx].append_batch(col, sel, off, take, &mut self.scratch)?;
                } else if sel.is_none() {
                    shred_col_bulk(
                        &self.top_nodes[ci],
                        col,
                        off,
                        take,
                        None,
                        0,
                        RepInput::Zero,
                        &mut self.cols,
                        &mut self.scratch,
                    )?;
                } else {
                    for row in off..off + take {
                        let phys = sel.map_or(row, |s| s[row] as usize);
                        shred_col_row(
                            &self.top_nodes[ci],
                            col,
                            phys,
                            0,
                            0,
                            &mut self.cols,
                            &mut self.scratch,
                        )?;
                    }
                }
            }
            self.rg_rows += take;
            off += take;
            let bytes: usize = self.cols.iter().map(ColAccumulator::approx_bytes).sum();
            if self.rg_rows >= self.opts.row_group_rows || bytes >= self.opts.max_row_group_bytes {
                on_full(self)?;
            }
        }
        Ok(())
    }
}

impl BatchChunkBuilder for ParquetChunkBuilder {
    fn push_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        done: &mut Vec<EncodedChunk>,
    ) -> Result<(), WriteError> {
        self.push_batch_with(batch, |b| {
            done.push(b.encode_chunk()?);
            Ok(())
        })
    }
    fn finish_chunk(&mut self) -> Result<Option<EncodedChunk>, WriteError> {
        (self.rg_rows > 0).then(|| self.encode_chunk()).transpose()
    }
}

/// Streaming Apache Parquet [`FormatBatchWriter`] flushing row groups in bounded `O(row_group)`
/// RAM directly to [`ByteWrite`].
#[derive(Debug, Clone)]
pub struct ParquetBatchWriter {
    builder: ParquetChunkBuilder,
    rg_buf: Vec<u8>,
    col_names: Vec<String>,
    row_groups: Vec<RowGroupRecord>,
    total_rows: i64,
    bytes_written: u64,
    finished: bool,
}

impl ParquetBatchWriter {
    /// Creates a new [`ParquetBatchWriter`] from shared [`WriteOptions`].
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        Self::with_options(ParquetWriteOptions {
            max_row_group_bytes: opts.max_row_group_bytes.max(1024),
            ..ParquetWriteOptions::default()
        })
    }

    /// Creates a new [`ParquetBatchWriter`] with explicit [`ParquetWriteOptions`].
    pub fn with_options(opts: ParquetWriteOptions) -> Result<Self, WriteError> {
        use CompressionCodec as C;
        if opts.row_group_rows == 0
            || opts.page_rows == 0
            || !matches!(
                opts.compression,
                C::Uncompressed | C::Snappy | C::Gzip | C::Zstd
            )
        {
            return Err(WriteError::BadOption("invalid ParquetWriteOptions"));
        }
        Ok(Self {
            builder: ParquetChunkBuilder {
                opts,
                ..ParquetChunkBuilder::default()
            },
            rg_buf: Vec::new(),
            col_names: Vec::new(),
            row_groups: Vec::new(),
            total_rows: 0,
            bytes_written: 0,
            finished: false,
        })
    }

    fn write_raw(&mut self, out: &mut dyn ByteWrite, b: &[u8]) -> Result<(), WriteError> {
        if self.bytes_written == 0 {
            out.write_all(b"PAR1")?;
            self.bytes_written = 4;
        }
        if !b.is_empty() {
            out.write_all(b)?;
            self.bytes_written += b.len() as u64;
        }
        Ok(())
    }

    fn init_columns(&mut self, schema: &[LogicalType]) -> Result<(), WriteError> {
        if !self.builder.cols.is_empty() {
            return Ok(());
        }
        let has_nested = schema.iter().any(|lt| {
            matches!(
                lt.unwrap_dict(),
                LogicalType::Struct(_) | LogicalType::List(_)
            )
        }) || !self.builder.opts.map_columns.is_empty();
        let dict_enabled = self.builder.opts.dictionary_encoding;
        let (mut leaves, mut nodes, mut path_prefix) = (Vec::new(), Vec::new(), Vec::new());
        for (i, lt) in schema.iter().enumerate() {
            let name = self
                .col_names
                .get(i)
                .filter(|s| !s.is_empty())
                .cloned()
                .unwrap_or_else(|| alloc::format!("col_{i}"));
            let f32c = self.builder.opts.float32_columns.contains(&i);
            if !has_nested {
                self.builder.cols.push(ColAccumulator::new(
                    name,
                    ColKind::from_logical(lt, f32c)?,
                    dict_enabled,
                ));
            } else {
                nodes.push(build_write_node(
                    &name,
                    lt,
                    f32c,
                    self.builder.opts.map_columns.contains(&i),
                    false,
                    dict_enabled,
                    0,
                    0,
                    &mut path_prefix,
                    &mut leaves,
                    0,
                )?);
            }
        }
        if has_nested {
            self.builder.cols = leaves;
            self.builder.top_nodes = nodes;
            self.builder.top_schema = schema.to_vec();
            self.builder.has_nested = true;
        }
        Ok(())
    }

    fn commit_rg_parts(
        &mut self,
        rg_rows: usize,
        rg_bytes: &[u8],
        mut columns: Vec<ColumnChunkRecord>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if rg_rows == 0 {
            return Ok(());
        }
        if self.row_groups.len() >= i16::MAX as usize {
            return Err(WriteError::UnsupportedValue(
                "Parquet row groups > i16::MAX",
            ));
        }
        self.write_raw(out, &[])?;
        let file_offset = self.bytes_written as i64;
        for rec in &mut columns {
            rec.data_off += file_offset;
            if let Some(ref mut d) = rec.dict_off {
                *d += file_offset;
            }
            rec.pages.iter_mut().for_each(|p| p.0.0 += file_offset);
        }
        self.write_raw(out, rg_bytes)?;
        self.row_groups.push(RowGroupRecord {
            columns,
            num_rows: rg_rows as i64,
            file_offset,
        });
        self.total_rows += rg_rows as i64;
        Ok(())
    }

    fn flush_buffered_rg(&mut self, out: &mut dyn ByteWrite) -> Result<(), WriteError> {
        if self.builder.rg_rows == 0 {
            return Ok(());
        }
        let mut buf = core::mem::take(&mut self.rg_buf);
        let res = self.builder.encode_rg_into(&mut buf);
        let commit = res.and_then(|(rows, cols)| self.commit_rg_parts(rows, &buf, cols, out));
        self.rg_buf = buf;
        commit
    }

    fn commit_rg(&mut self, ch: EncodedChunk, out: &mut dyn ByteWrite) -> Result<(), WriteError> {
        let Ok(rg) = ch.payload.downcast::<EncodedRg>() else {
            return Err(WriteError::BadOption("invalid Parquet EncodedChunk"));
        };
        self.commit_rg_parts(rg.0, &rg.1, rg.2, out)
    }
}

impl FormatBatchWriter for ParquetBatchWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Parquet
    }
    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        self.col_names = column_names.iter().map(|&s| String::from(s)).collect();
        if !schema.is_empty() {
            self.init_columns(schema)?;
        }
        self.write_raw(out, &[])
    }
    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if self.finished {
            return Err(WriteError::BadOption("ParquetBatchWriter finished"));
        }
        self.write_raw(out, &[])?;
        if self.builder.cols.is_empty() && !batch.columns.is_empty() {
            let inferred: Vec<_> = batch
                .columns
                .iter()
                .map(|c| c.logical_type.clone())
                .collect();
            self.init_columns(&inferred)?;
        }
        let mut builder = core::mem::take(&mut self.builder);
        let res = builder.push_batch_with(batch, |b| {
            let mut buf = core::mem::take(&mut self.rg_buf);
            let r = b.encode_rg_into(&mut buf);
            let c = r.and_then(|(rows, cols)| self.commit_rg_parts(rows, &buf, cols, out));
            self.rg_buf = buf;
            c
        });
        self.builder = builder;
        res
    }
    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        if !self.finished {
            self.write_raw(out, &[])?;
            self.flush_buffered_rg(out)?;
            if self.builder.opts.write_page_index {
                let mut off = self.bytes_written;
                let mut emit = |b: &[u8]| -> Result<(i64, i32), WriteError> {
                    let m = (off as i64, to_i32(b.len(), "Parquet PageIndex > 2 GiB")?);
                    out.write_all(b)?;
                    off += b.len() as u64;
                    Ok(m)
                };
                for rg in &mut self.row_groups {
                    for (ci, cc) in rg.columns.iter_mut().enumerate() {
                        if cc.pages.is_empty() {
                            continue;
                        }
                        if cc.valid_page_stats {
                            let ci_b = encode_column_index(self.builder.cols[ci].kind, &cc.pages);
                            cc.idx[1] = Some(emit(&ci_b)?);
                        }
                        let mut ow = Cw::default();
                        ow.flist(1, CT_STRUCT, cc.pages.len());
                        for p in &cc.pages {
                            ow.elem(|s| {
                                s.f64(1, p.0.0);
                                s.f32(2, p.0.1);
                                s.f64(3, p.0.2);
                            });
                        }
                        cc.idx[0] = Some(emit(&ow.finish())?);
                    }
                }
                self.bytes_written = off;
            }
            let mut footer = encode_file_metadata(
                &self.builder.top_nodes,
                &self.builder.cols,
                self.builder.opts.compression,
                self.total_rows,
                &self.row_groups,
            );
            let flen = u32::try_from(footer.len())
                .map_err(|_| WriteError::UnsupportedValue("Parquet footer > 4 GiB"))?;
            footer.extend_from_slice(&flen.to_le_bytes());
            footer.extend_from_slice(b"PAR1");
            self.write_raw(out, &footer)?;
            out.flush()?;
            self.finished = true;
        }
        Ok(WriteReport {
            bytes_written: self.bytes_written,
            dropped_facts: FactMask::NONE,
        })
    }
    fn new_chunk_builder(&self) -> Option<Box<dyn BatchChunkBuilder>> {
        (!self.builder.cols.is_empty()).then(|| {
            let cols = self
                .builder
                .cols
                .iter()
                .map(|c| {
                    ColAccumulator::new_nested(
                        c.name.clone(),
                        c.path.clone(),
                        c.kind,
                        c.max_def,
                        c.max_rep,
                        c.required,
                        c.dict_enabled,
                    )
                })
                .collect();
            Box::new(ParquetChunkBuilder {
                opts: self.builder.opts.clone(),
                cols,
                top_nodes: self.builder.top_nodes.clone(),
                top_schema: self.builder.top_schema.clone(),
                has_nested: self.builder.has_nested,
                ..ParquetChunkBuilder::default()
            }) as Box<dyn BatchChunkBuilder>
        })
    }
    fn commit_chunk(
        &mut self,
        chunk: EncodedChunk,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if self.finished {
            return Err(WriteError::BadOption("ParquetBatchWriter finished"));
        }
        self.flush_buffered_rg(out)?;
        self.commit_rg(chunk, out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::formats::parquet::{ParquetReadOptions, ParquetSource};
    use crate::host::OwnedReadAt;
    use crate::io::compress::decompress_snappy;
    use crate::model::columnar::{BufferBacking, BufferBackingList, StringView, TrackedBuf};
    use alloc::sync::Arc;

    #[test]
    fn snappy_fixed8_roundtrips_all_branches() {
        let vals: &[u64] = &[
            0x1234_5678_9ABC_0000,
            0x1234_5678_9ABC_0000, // diff == 0
            0x1234_5678_9ABC_00FF, // m == 7
            0x1234_5678_9ABC_55FF, // m == 6
            0x1234_5678_9A11_55FF, // m == 5
            0x1234_5678_2211_55FF, // m == 4
            0x1234_5699_2211_55FF, // m == 3 (< 4)
            0x1234_AA99_2211_55FF, // m == 2 (< 4)
            0x8834_AA99_2211_55FF, // m == 0 (< 4)
            0x8834_AA99_2211_55FF, // diff == 0 again
        ];
        let mut body = Vec::with_capacity(vals.len() * 8);
        for &v in vals {
            body.extend_from_slice(&v.to_le_bytes());
        }
        for (hdr, slice) in [
            (&b""[..], &body[..]),
            (&b"\x04\x00\x00\x00\x14\x01"[..], &body[..]),
            (&b"\x01\x02\x03"[..], &b""[..]),
        ] {
            let mut comp = Vec::new();
            let n = compress_snappy_fixed8(hdr, slice, &mut comp);
            let mut expected = Vec::with_capacity(hdr.len() + slice.len());
            expected.extend_from_slice(hdr);
            expected.extend_from_slice(slice);
            let mut dec = Vec::new();
            decompress_snappy(&comp[..n], &mut dec, expected.len()).unwrap();
            assert_eq!(dec, expected);
        }
    }

    #[test]
    fn snappy_varbytes_roundtrips_prefixes_short_long_and_multipage() {
        let mut data = Vec::new();
        let mut offsets = vec![0u32];
        let mut push_rec = |s: &[u8]| {
            data.extend_from_slice(&(s.len() as u32).to_le_bytes());
            data.extend_from_slice(s);
            offsets.push(data.len() as u32);
        };
        // Page 1 (offsets[0] == 0): shared prefixes (ext_off >= 3), 0/1..=3B strings, >65536B record.
        // Keep average record size <= 52B so the prefix compressor's size heuristic triggers.
        for i in 0..2400usize {
            let s = alloc::format!("pfx_us_east_{i:04}");
            push_rec(s.as_bytes());
        }
        for short in [&b""[..], b"a", b"ab", b"abc"] {
            push_rec(short);
        }
        let huge = vec![b'Z'; 70_000];
        push_rec(&huge);
        let p1_count = 2400 + 4 + 1;

        // Page 2 (offsets[0] > 0): second page with shorter shared prefix.
        for i in 0..72usize {
            let s = alloc::format!("item_{i:03}_tail");
            push_rec(s.as_bytes());
        }

        let hdr = b"\x02\x00\x00\x00\xA0\x01";
        for (slice_offs, label) in [(&offsets[..=p1_count], "p1"), (&offsets[p1_count..], "p2")] {
            let mut comp = Vec::new();
            let n = compress_snappy_varbytes(hdr, &data, slice_offs, &mut comp)
                .expect("varbytes compressor must trigger for shared prefixes");
            let mut expected = Vec::from(&hdr[..]);
            let (base, end) = (slice_offs[0] as usize, *slice_offs.last().unwrap() as usize);
            expected.extend_from_slice(&data[base..end]);
            let mut dec = Vec::new();
            decompress_snappy(&comp[..n], &mut dec, expected.len()).unwrap();
            assert_eq!(dec, expected, "mismatch on {label}");
        }
    }

    #[test]
    fn string_view_outline_13_to_16_staging_single_tail_and_multi_buf() {
        // Single-buffer batch with inline (0..=12B), 13..=16B fast-copy, 13B exact-tail
        // (off + 16 > raw.len()), and >1024B string.
        let mut raw0 = Vec::new();
        let s_fast13 = b"thirteen_char"; // 13B
        let s_fast16 = b"sixteen_char_str"; // 16B
        let s_long = vec![b'L'; 1200];
        let s_tail13 = b"tail_thirteen"; // 13B at very end of raw0 => off + 16 > raw0.len()
        let off_fast13 = raw0.len() as u32;
        raw0.extend_from_slice(s_fast13);
        let off_fast16 = raw0.len() as u32;
        raw0.extend_from_slice(s_fast16);
        let off_long = raw0.len() as u32;
        raw0.extend_from_slice(&s_long);
        let off_tail13 = raw0.len() as u32;
        raw0.extend_from_slice(s_tail13);
        assert!(off_tail13 as usize + 16 > raw0.len());

        let views0 = vec![
            StringView::new_inline(b""),
            StringView::new_inline(b"inline_12_by"),
            StringView::new_outline(s_fast13, 0, off_fast13),
            StringView::new_outline(s_fast16, 0, off_fast16),
            StringView::new_outline(&s_long, 0, off_long),
            StringView::new_outline(s_tail13, 0, off_tail13),
        ];
        let b0 = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: views0,
                    buffers: BufferBackingList::One(BufferBacking::from_tracked(Arc::new(
                        TrackedBuf::new(raw0),
                    ))),
                },
            )],
            6,
            0,
        );

        // Multi-buffer batch with 14B and 16B outline strings across 2 buffers.
        let raw_a = b"fourteen_bytes".to_vec();
        let raw_b = b"sixteen_bytes_b2".to_vec();
        let views1 = vec![
            StringView::new_outline(&raw_a, 0, 0),
            StringView::new_outline(&raw_b, 1, 0),
        ];
        let b1 = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: views1,
                    buffers: BufferBackingList::Many(vec![
                        BufferBacking::from_tracked(Arc::new(TrackedBuf::new(raw_a.clone()))),
                        BufferBacking::from_tracked(Arc::new(TrackedBuf::new(raw_b.clone()))),
                    ]),
                },
            )],
            2,
            1,
        );

        let expected: Vec<String> = vec![
            String::new(),
            String::from("inline_12_by"),
            String::from_utf8(s_fast13.to_vec()).unwrap(),
            String::from_utf8(s_fast16.to_vec()).unwrap(),
            String::from_utf8(s_long).unwrap(),
            String::from_utf8(s_tail13.to_vec()).unwrap(),
            String::from_utf8(raw_a).unwrap(),
            String::from_utf8(raw_b).unwrap(),
        ];

        for dict_enc in [false, true] {
            let mut out = Vec::new();
            let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions {
                compression: CompressionCodec::Snappy,
                dictionary_encoding: dict_enc,
                ..ParquetWriteOptions::default()
            })
            .unwrap();
            w.begin(&["s"], &[LogicalType::Utf8], &mut out).unwrap();
            w.write_batch(&b0, &mut out).unwrap();
            w.write_batch(&b1, &mut out).unwrap();
            w.finish(&mut out).unwrap();

            let src = ParquetSource::with_options(
                Arc::new(OwnedReadAt::from_vec(out)),
                ParquetReadOptions::default(),
            )
            .unwrap();
            let mut got = Vec::new();
            let mut st = src.new_worker_state();
            while let Some(mut m) = src.claim_morsel() {
                let mut batch = VectorBatch::new_with_schema(&[LogicalType::Utf8], 0);
                while src.next_batch(&mut m, &mut st, &mut batch).unwrap() {
                    for r in 0..batch.len() {
                        let ScalarValue::Utf8(s) = batch.columns[0].slice_row_typed_scalar(r)
                        else {
                            panic!("expected Utf8");
                        };
                        got.push(s);
                    }
                }
            }
            assert_eq!(got, expected, "mismatch with dict_enc={dict_enc}");
        }
    }

    #[test]
    fn var_dict_abandonment_unmasked_masked_multibatch_and_long_strings() {
        use crate::formats::parquet::read_parquet_batches;
        use crate::host::{InlineExecutor, NeverCancel};

        let make_sv_col = |vals: &[Option<String>]| -> ColumnVector<'static> {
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
            ColumnVector::with_validity(
                LogicalType::Utf8,
                ColumnData::StringView { views, buffers },
                has_null.then_some(bm),
            )
        };

        // 1. Unmasked + masked abandonment crossing DICT_PROBE_ROWS (256) in single and multi-batch
        //    with inline (<=12B), outline (13..=16B), and long (>16B and >64B) strings.
        let n = 340usize;
        let uniq_vals: Vec<Option<String>> = (0..n)
            .map(|i| {
                Some(match i % 3 {
                    0 => alloc::format!("k{i:04}"),        // inline <= 12B
                    1 => alloc::format!("outline_{i:06}"), // 14B outline
                    _ => alloc::format!("long_payload_value_{i:08}_tail"), // > 16B outline
                })
            })
            .collect();
        let masked_vals: Vec<Option<String>> = (0..n)
            .map(|i| {
                if i % 9 == 0 {
                    None
                } else {
                    Some(alloc::format!("masked_unique_str_{i:05}"))
                }
            })
            .collect();
        // Low-cardinality long strings (> MAX_STAT_BYTES = 64B) staying in VarDict (var_rank = None).
        let long_dict_vals: Vec<Option<String>> = (0..n)
            .map(|i| {
                if i % 11 == 0 {
                    None
                } else {
                    let ch = if i % 2 == 0 { 'A' } else { 'B' };
                    Some(core::iter::repeat_n(ch, 80).collect())
                }
            })
            .collect();

        // Nullable struct wrapping high-cardinality + low-cardinality strings (triggers masked
        // VarDict abandonment inside shred_col_bulk across 64-bit bitmap word boundaries!).
        let mut st_bm = ValidityBitmap::all_valid(n);
        for i in 0..n {
            if i % 13 == 0 || (64..128).contains(&i) {
                st_bm.set_null(i);
            }
        }
        let st_col = ColumnVector::with_validity(
            LogicalType::Struct(Arc::from([
                (Box::from("hi"), LogicalType::Utf8),
                (Box::from("lo"), LogicalType::Utf8),
            ])),
            ColumnData::Struct {
                fields: vec![
                    (Box::from("hi"), make_sv_col(&uniq_vals)),
                    (Box::from("lo"), make_sv_col(&long_dict_vals)),
                ],
                len: n,
            },
            Some(st_bm),
        );

        let batch_full = VectorBatch::dense(
            vec![
                make_sv_col(&uniq_vals),
                make_sv_col(&masked_vals),
                make_sv_col(&long_dict_vals),
                st_col,
            ],
            n,
            0,
        );
        // Also test multi-batch crossing row 256 (batch A = 256 rows, batch B = remaining 84 rows)
        // plus mixing StringView with Constant Utf8.
        let batch_a = VectorBatch::dense(
            vec![
                make_sv_col(&uniq_vals[..256]),
                make_sv_col(&masked_vals[..256]),
            ],
            256,
            0,
        );
        let batch_b = VectorBatch::dense(
            vec![
                make_sv_col(&uniq_vals[256..]),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::Constant {
                        value: ScalarValue::Utf8(String::from("const_val")),
                        len: n - 256,
                    },
                ),
            ],
            n - 256,
            1,
        );

        // Round-trip full batch with page_rows=100 (tests multi-page VarDict + VarBytes stats).
        let schema: Vec<LogicalType> = batch_full
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        let mut out = Vec::new();
        let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions {
            compression: CompressionCodec::Snappy,
            dictionary_encoding: true,
            page_rows: 100,
            row_group_rows: 200, // forces non-64-aligned `start = 200` on second RG!
            ..ParquetWriteOptions::default()
        })
        .unwrap();
        w.begin(&["u", "m", "l", "st"], &schema, &mut out).unwrap();
        w.write_batch(&batch_full, &mut out).unwrap();
        w.finish(&mut out).unwrap();

        let got = read_parquet_batches(
            Arc::new(OwnedReadAt::from_vec(out)),
            None,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let mut got_rows = Vec::new();
        for b in &got {
            for r in 0..b.len() {
                got_rows.push(
                    b.columns
                        .iter()
                        .map(|c| c.slice_row_typed_scalar(r))
                        .collect::<Vec<_>>(),
                );
            }
        }
        assert_eq!(got_rows.len(), n);
        for (r, row_vals) in got_rows.iter().enumerate() {
            for (ci, got_v) in row_vals.iter().enumerate() {
                assert_eq!(
                    *got_v,
                    batch_full.columns[ci].slice_row_typed_scalar(r),
                    "mismatch at row {r} col {ci}"
                );
            }
        }

        // Round-trip multi-batch crossing exact 256 boundary + Constant column.
        let schema_ab = vec![LogicalType::Utf8, LogicalType::Utf8];
        let mut out_ab = Vec::new();
        let mut w_ab = ParquetBatchWriter::with_options(ParquetWriteOptions {
            compression: CompressionCodec::Snappy,
            dictionary_encoding: true,
            ..ParquetWriteOptions::default()
        })
        .unwrap();
        w_ab.begin(&["a", "b"], &schema_ab, &mut out_ab).unwrap();
        w_ab.write_batch(&batch_a, &mut out_ab).unwrap();
        w_ab.write_batch(&batch_b, &mut out_ab).unwrap();
        w_ab.finish(&mut out_ab).unwrap();

        let got_ab = read_parquet_batches(
            Arc::new(OwnedReadAt::from_vec(out_ab)),
            None,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let mut row = 0usize;
        for b in &got_ab {
            for r in 0..b.len() {
                let (src_b, src_r) = if row < 256 {
                    (&batch_a, row)
                } else {
                    (&batch_b, row - 256)
                };
                assert_eq!(
                    b.columns[0].slice_row_typed_scalar(r),
                    src_b.columns[0].slice_row_typed_scalar(src_r)
                );
                assert_eq!(
                    b.columns[1].slice_row_typed_scalar(r),
                    src_b.columns[1].slice_row_typed_scalar(src_r)
                );
                row += 1;
            }
        }
        assert_eq!(row, n);
    }

    #[test]
    fn bulk_shred_nested_struct_list_map_multipage_and_all_primitives() {
        use crate::formats::parquet::read_parquet_batches;
        use crate::host::{InlineExecutor, NeverCancel};

        let n = 200usize;
        let mut bm = ValidityBitmap::all_valid(n);
        for i in 0..n {
            if i % 17 == 0 {
                bm.set_null(i);
            }
        }
        let bools: Vec<u8> = (0..n).map(|i| u8::from(i % 2 == 0)).collect();
        let i32s: Vec<i32> = (0..n).map(|i| i as i32 - 50).collect();
        let i64s: Vec<i64> = (0..n).map(|i| (i as i64) * 1000).collect();
        let u64s: Vec<u64> = (0..n).map(|i| (i as u64) + 1_000_000).collect();
        let f64s: Vec<f64> = (0..n).map(|i| (i as f64) * 0.5).collect();
        let decs: Vec<i128> = (0..n).map(|i| (i as i128) * 123_456_789).collect();
        let ts_s: Vec<i64> = (0..n).map(|i| 1_700_000_000 + i as i64).collect();
        let st_col = ColumnVector::with_validity(
            LogicalType::Struct(Arc::from([
                (Box::from("b"), LogicalType::Bool),
                (Box::from("i32"), LogicalType::Int32),
                (Box::from("i64"), LogicalType::Int64),
                (Box::from("u64"), LogicalType::UInt64),
                (Box::from("f64"), LogicalType::Float64),
                (
                    Box::from("dec"),
                    LogicalType::Decimal {
                        precision: 25,
                        scale: 4,
                    },
                ),
                (
                    Box::from("ts"),
                    LogicalType::Timestamp64 {
                        unit: TimeUnit::Second,
                        tz_id: 1,
                    },
                ),
                (Box::from("nil"), LogicalType::Null),
            ])),
            ColumnData::Struct {
                fields: vec![
                    (
                        Box::from("b"),
                        ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(bools)),
                    ),
                    (
                        Box::from("i32"),
                        ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(i32s)),
                    ),
                    (
                        Box::from("i64"),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(i64s)),
                    ),
                    (
                        Box::from("u64"),
                        ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(u64s)),
                    ),
                    (
                        Box::from("f64"),
                        ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(f64s)),
                    ),
                    (
                        Box::from("dec"),
                        ColumnVector::new(
                            LogicalType::Decimal {
                                precision: 25,
                                scale: 4,
                            },
                            ColumnData::FlatI128(decs),
                        ),
                    ),
                    (
                        Box::from("ts"),
                        ColumnVector::new(
                            LogicalType::Timestamp64 {
                                unit: TimeUnit::Second,
                                tz_id: 1,
                            },
                            ColumnData::FlatI64(ts_s),
                        ),
                    ),
                    (
                        Box::from("nil"),
                        ColumnVector::new(
                            LogicalType::Null,
                            ColumnData::Constant {
                                value: ScalarValue::Null,
                                len: n,
                            },
                        ),
                    ),
                ],
                len: n,
            },
            Some(bm),
        );

        // Non-empty List<Utf8> with nullable elements + non-empty Map<Utf8, Int64> with nullable vals.
        let mut list_offs = vec![0u32];
        let mut list_views = Vec::new();
        let mut list_bm = ValidityBitmap::with_capacity(n * 2);
        let mut map_offs = vec![0u32];
        let mut map_keys = Vec::new();
        let mut map_vals = Vec::new();
        let mut map_vbm = ValidityBitmap::with_capacity(n * 2);
        for i in 0..n {
            list_views.push(StringView::new_inline(if i % 2 == 0 {
                b"a"
            } else {
                b"bb"
            }));
            list_bm.push(true);
            if i % 3 != 0 {
                list_views.push(StringView::EMPTY);
                list_bm.push(false);
            }
            list_offs.push(list_views.len() as u32);

            map_keys.push(StringView::new_inline(b"k1"));
            map_vals.push(i as i64);
            map_vbm.push(i % 5 != 0);
            if i % 2 == 0 {
                map_keys.push(StringView::new_inline(b"k2"));
                map_vals.push((i as i64) * -3);
                map_vbm.push(true);
            }
            map_offs.push(map_keys.len() as u32);
        }
        let list_col = ColumnVector::new(
            LogicalType::List(Box::new(LogicalType::Utf8)),
            ColumnData::List {
                offsets: list_offs,
                values: Box::new(ColumnVector::with_validity(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views: list_views,
                        buffers: BufferBackingList::Empty,
                    },
                    Some(list_bm),
                )),
            },
        );
        let entry_lt = LogicalType::Struct(Arc::from([
            (Box::from("key"), LogicalType::Utf8),
            (Box::from("value"), LogicalType::Int64),
        ]));
        let map_len = map_keys.len();
        let map_col = ColumnVector::new(
            LogicalType::List(Box::new(entry_lt.clone())),
            ColumnData::List {
                offsets: map_offs,
                values: Box::new(ColumnVector::new(
                    entry_lt,
                    ColumnData::Struct {
                        fields: vec![
                            (
                                Box::from("key"),
                                ColumnVector::new(
                                    LogicalType::Utf8,
                                    ColumnData::StringView {
                                        views: map_keys,
                                        buffers: BufferBackingList::Empty,
                                    },
                                ),
                            ),
                            (
                                Box::from("value"),
                                ColumnVector::with_validity(
                                    LogicalType::Int64,
                                    ColumnData::FlatI64(map_vals),
                                    Some(map_vbm),
                                ),
                            ),
                        ],
                        len: map_len,
                    },
                )),
            },
        );

        let batch = VectorBatch::dense(vec![st_col, list_col, map_col], n, 0);
        let schema: Vec<LogicalType> = batch
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();

        // Write with small page_rows=37 to exercise multi-page SWAR rep-level splitting.
        let mut out = Vec::new();
        let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions {
            compression: CompressionCodec::Snappy,
            map_columns: vec![2],
            page_rows: 37,
            row_group_rows: 130,
            ..ParquetWriteOptions::default()
        })
        .unwrap();
        w.begin(&["st", "lst", "mp"], &schema, &mut out).unwrap();
        w.write_batch(&batch, &mut out).unwrap();
        w.finish(&mut out).unwrap();

        let got = read_parquet_batches(
            Arc::new(OwnedReadAt::from_vec(out)),
            None,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let mut row = 0usize;
        for b in &got {
            for r in 0..b.len() {
                for ci in 0..3 {
                    let got_v = b.columns[ci].slice_row_typed_scalar(r);
                    let exp_v = batch.columns[ci].slice_row_typed_scalar(row);
                    if ci == 0 {
                        // Timestamp64(Second) is normalized to Millisecond on Parquet write.
                        if let (ScalarValue::Struct(gv), ScalarValue::Struct(ev)) = (&got_v, &exp_v)
                        {
                            assert_eq!(gv.len(), ev.len());
                            for (fi, ((gn, gval), (en, eval))) in
                                gv.iter().zip(ev.iter()).enumerate()
                            {
                                assert_eq!(gn, en);
                                if fi == 6 {
                                    if let (
                                        ScalarValue::Timestamp64 {
                                            ticks: gt,
                                            unit: TimeUnit::Millisecond,
                                            tz_id: gtz,
                                        },
                                        ScalarValue::Timestamp64 {
                                            ticks: et,
                                            unit: TimeUnit::Second,
                                            tz_id: etz,
                                        },
                                    ) = (gval, eval)
                                    {
                                        assert_eq!(*gt, *et * 1_000);
                                        assert_eq!(gtz, etz);
                                    } else {
                                        panic!("unexpected timestamp field at row {row}: {gval:?}");
                                    }
                                } else {
                                    assert_eq!(gval, eval, "struct field {fi} mismatch row {row}");
                                }
                            }
                        } else {
                            assert_eq!(got_v, exp_v, "null struct mismatch row {row}");
                        }
                    } else {
                        assert_eq!(got_v, exp_v, "col {ci} mismatch row {row}");
                    }
                }
                row += 1;
            }
        }
        assert_eq!(row, n);
    }
}
