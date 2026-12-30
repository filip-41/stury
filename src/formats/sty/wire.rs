//! Fixed-size `.sty` (`STYF v1.0`) wire headers, trailers, `LeCursor`, declarative `wire_record!`,
//! safe LE/varbytes/bitpack codecs, masked CRC32C checks, and checked decompression
//! (`#![forbid(unsafe_code)]`, `no_std`).

use alloc::vec::Vec;

#[cfg(test)]
pub(crate) use crate::io::checksum::xxh64;
pub(crate) use crate::io::checksum::{compute_masked_crc, xxh64_seed0};
use crate::io::compress::{BlockDecompressor, Codec};
use crate::model::columnar::encoding::{self as col_enc, EncodingError};
use crate::model::columnar::{BufferBacking, StringView, TimeUnit, ValidityBitmap};
pub(crate) use col_enc::{pack32_u32 as pack32_u32_fast, pack32_u64 as pack32_u64_fast};

use super::StyError;

pub(crate) const HEADER_MAGIC: [u8; 4] = *b"STYF";
pub(crate) const PAGE_MAGIC: [u8; 4] = *b"STYP";
pub(crate) const FOOTER_MAGIC: [u8; 4] = *b"STFD";
pub(crate) const TRAILER_MAGIC: [u8; 4] = *b"FYTS";
pub(crate) const MAJOR_VERSION: u16 = 1;
pub(crate) const MINOR_VERSION: u16 = 0;
pub(crate) const HEADER_LEN: usize = 64;
pub(crate) const PAGE_HEADER_LEN: usize = 64;
pub(crate) const TRAILER_LEN: usize = 64;
pub(crate) const FOOTER_HEADER_LEN: usize = 192;
pub(crate) const MIN_FILE_SIZE: u64 = (HEADER_LEN + FOOTER_HEADER_LEN + TRAILER_LEN) as u64;
pub(crate) const DEFAULT_PAGE_ALIGN_EXP: u8 = 6;
pub(crate) const MIN_PAGE_ALIGN_EXP: u8 = 6;
pub(crate) const MAX_PAGE_ALIGN_EXP: u8 = 12;
pub(crate) const META_ALIGN_EXP: u8 = 3;
pub(crate) const ENDIAN_TAG_LE: u8 = 0x01;
pub(crate) const MAX_CASCADE: u8 = 2;
pub(crate) const MAX_FOOTER_UNCOMPRESSED_BYTES: usize = 64 * 1024 * 1024;
pub(crate) const MAX_PAGE_UNCOMPRESSED_BYTES: usize = 32 * 1024 * 1024;
pub(crate) const MAX_CST_SLAB_UNCOMPRESSED_BYTES: usize = 128 * 1024 * 1024;
pub(crate) const MAX_SCHEMA_COLUMNS: usize = 16_384;
pub(crate) const MAX_PAGES_PER_FILE: usize = 1_048_576;
pub(crate) const MAX_DECOMP_RATIO: usize = 256;
pub(crate) const MIN_DECOMP_ALLOWANCE: usize = 65_536;

pub(crate) mod cap_flags {
    pub(crate) const HAS_SHREDDED_VARIANT: u64 = 1 << 0;
    pub(crate) const HAS_ALP_FLOAT: u64 = 1 << 1;
    pub(crate) const HAS_CST: u64 = 1 << 2;
    pub(crate) const HAS_COMPRESSED_FOOTER: u64 = 1 << 3;
    pub(crate) const KNOWN_REQUIRED_MASK: u64 =
        HAS_SHREDDED_VARIANT | HAS_ALP_FLOAT | HAS_CST | HAS_COMPRESSED_FOOTER;
    pub(crate) const REQUIRED_REGION_MASK: u64 = 0x0000_0000_FFFF_FFFF;
    pub(crate) const HAS_SBBF_FILTERS: u64 = 1 << 32;
    pub(crate) const HAS_SKETCHES: u64 = 1 << 33;
    pub(crate) const HAS_AUX_STY_CST_SLAB: u64 = 1 << 34;
}

pub(crate) mod header_flags {
    pub(crate) const DETERMINISTIC_BUILD: u32 = 1 << 0;
    pub(crate) const SORTED_BY_PK: u32 = 1 << 1;
    pub(crate) const IMMUTABLE_DBSTY_SEGMENT: u32 = 1 << 2;
    pub(crate) const KNOWN_MASK: u32 = DETERMINISTIC_BUILD | SORTED_BY_PK | IMMUTABLE_DBSTY_SEGMENT;
}

pub(crate) mod footer_flags {
    pub(crate) const HAS_PAGE_ZONE_MAPS: u8 = 1 << 0;
    pub(crate) const KNOWN_MASK: u8 = HAS_PAGE_ZONE_MAPS;
}

pub(crate) mod page_flags {
    pub(crate) const ALL_NULL: u32 = 1 << 0;
    pub(crate) const NO_NULLS: u32 = 1 << 1;
    pub(crate) const DENSE_NULL_SLOTS: u32 = 1 << 2;
    pub(crate) const SORTED_ASC: u32 = 1 << 3;
    pub(crate) const HAS_ABSENT_BITMAP: u32 = 1 << 4;
    pub(crate) const KNOWN_MASK: u32 =
        ALL_NULL | NO_NULLS | DENSE_NULL_SLOTS | SORTED_ASC | HAS_ABSENT_BITMAP;
}

macro_rules! u8_enum {
    ($(#[$m:meta])* $v:vis enum $n:ident ($e:expr) { $($k:ident = $x:expr),+ $(,)? }) => {
        $(#[$m])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
        #[repr(u8)]
        $v enum $n { $($k = $x),+ }
        impl $n {
            #[inline]
            $v fn from_u8(v: u8) -> Result<Self, StyError> {
                match v { $($x => Ok(Self::$k),)+ _ => Err($e) }
            }
        }
    };
}
pub(crate) use u8_enum;

macro_rules! push_le {
    ($out:expr, $($v:expr),+ $(,)?) => {{ $($out.extend_from_slice(&($v).to_le_bytes());)+ }};
}
pub(crate) use push_le;

macro_rules! wire_read {
    ($c:expr, u8) => {
        $c.u8()?
    };
    ($c:expr, u16) => {
        $c.u16()?
    };
    ($c:expr, u32) => {
        $c.u32()?
    };
    ($c:expr, u64) => {
        $c.u64()?
    };
    ($c:expr, $t:ty) => {
        <$t>::from_u8($c.u8()?)?
    };
}
pub(crate) use wire_read;

macro_rules! wire_write {
    ($o:expr, $v:expr, u8) => {
        $o.push($v)
    };
    ($o:expr, $v:expr, u16) => {
        $o.extend_from_slice(&($v).to_le_bytes())
    };
    ($o:expr, $v:expr, u32) => {
        $o.extend_from_slice(&($v).to_le_bytes())
    };
    ($o:expr, $v:expr, u64) => {
        $o.extend_from_slice(&($v).to_le_bytes())
    };
    ($o:expr, $v:expr, $t:ty) => {
        $o.push($v as u8)
    };
}
pub(crate) use wire_write;

macro_rules! wire_record {
    (@body $(#[$m:meta])* pub(crate) struct $n:ident ($s:expr $(, pad = $p:expr, $pc:expr)?), $enc:ident $(, stride = $st:expr)?; { $($f:ident : $t:tt),+ $(,)? }) => {
        $(#[$m])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub(crate) struct $n { $(pub(crate) $f: $t,)+ }
        impl $n {
            $(#[allow(dead_code)] pub(crate) const STRIDE: usize = $st;)?
            #[allow(dead_code)]
            pub(crate) fn $enc(&self, out: &mut alloc::vec::Vec<u8>) {
                $(crate::formats::sty::wire::wire_write!(out, self.$f, $t);)+
                $(out.resize(out.len() + $p, 0);)?
            }
            pub(crate) fn decode_raw(src: &[u8; $s]) -> Result<Self, crate::formats::sty::StyError> {
                let mut c = crate::formats::sty::wire::LeCursor::new(src);
                let s = Self { $($f: crate::formats::sty::wire::wire_read!(c, $t),)+ };
                $(c.check_zeros($p, $pc)?;)?
                Ok(s)
            }
        }
    };
    (raw $(#[$m:meta])* pub(crate) struct $n:ident ($s:expr $(, pad = $p:expr, $pc:expr)?) { $($f:ident : $t:tt),+ $(,)? }) => {
        wire_record!(@body $(#[$m])* pub(crate) struct $n ($s $(, pad = $p, $pc)?), encode_raw; { $($f : $t),+ });
    };
    ($(#[$m:meta])* pub(crate) struct $n:ident ($s:expr $(, pad = $p:expr, $pc:expr)?) { $($f:ident : $t:tt),+ $(,)? }) => {
        wire_record!(@body $(#[$m])* pub(crate) struct $n ($s $(, pad = $p, $pc)?), encode, stride = $s; { $($f : $t),+ });
    };
}
pub(crate) use wire_record;

u8_enum!(pub(crate) enum PageKind (StyError::CorruptFormat("unknown sty page kind")) {
    Data = 1, Dict = 2, VarMeta = 3, CstSlab = 4, VariantShredded = 5, Sbbf = 6, Sketch = 7,
});
u8_enum!(pub(crate) enum Stage0Codec (StyError::InvalidCascadeSpec("unknown stage0 codec")) {
    Plain = 0, BitPackFoR = 1, DeltaBitPackFoR = 2, Alp = 3, AlpRd = 4,
    Dictionary = 5, RunEnd = 6, Constant = 7, VariantShredded = 8,
});
u8_enum!(pub(crate) enum BlockCodec (StyError::InvalidCascadeSpec("unknown stage1 codec")) {
    None = 0, Snappy = 1, Lz4Raw = 2, Zstd = 3, Gzip = 4,
});

impl BlockCodec {
    #[inline]
    pub(crate) fn from_footer_u8(v: u8) -> Result<Self, StyError> {
        match v {
            0 => Ok(Self::None),
            2 => Ok(Self::Lz4Raw),
            3 => Ok(Self::Zstd),
            _ => Err(StyError::UnsupportedCapability("invalid footer/slab codec")),
        }
    }
    #[inline]
    pub(crate) const fn to_io_codec(self) -> Codec {
        match self {
            Self::None => Codec::Uncompressed,
            Self::Snappy => Codec::Snappy,
            Self::Lz4Raw => Codec::Lz4Raw,
            Self::Zstd => Codec::Zstd,
            Self::Gzip => Codec::Gzip,
        }
    }
}

#[inline]
pub(crate) fn time_unit_from_u8(v: u8) -> Result<TimeUnit, StyError> {
    match v {
        0 => Ok(TimeUnit::Second),
        1 => Ok(TimeUnit::Millisecond),
        2 => Ok(TimeUnit::Microsecond),
        3 => Ok(TimeUnit::Nanosecond),
        _ => Err(StyError::CorruptFormat("invalid Timestamp64 unit")),
    }
}

#[inline]
pub(crate) fn verify_masked_crc(
    data: &[u8],
    expected: u32,
    ctx: &'static str,
) -> Result<(), StyError> {
    crate::io::checksum::verify_masked_crc(data, expected)
        .then_some(())
        .ok_or(StyError::ChecksumMismatch(ctx))
}

#[inline]
pub(crate) fn align_up(val: u64, align: u64) -> Result<u64, StyError> {
    if !align.is_power_of_two() {
        return Err(StyError::InvalidArgument("alignment must be power of two"));
    }
    val.checked_add(align - 1)
        .map(|v| v & !(align - 1))
        .ok_or(StyError::CorruptFormat("alignment overflow"))
}

#[inline]
pub(crate) fn align_up_8(val: u64) -> Result<u64, StyError> {
    align_up(val, 8)
}

#[inline]
pub(crate) fn align_up_usize(val: usize, align: usize) -> Result<usize, StyError> {
    if !align.is_power_of_two() {
        return Err(StyError::InvalidArgument("alignment must be power of two"));
    }
    val.checked_add(align - 1)
        .map(|v| v & !(align - 1))
        .ok_or(StyError::AddressSpaceOverflow)
}

#[inline]
pub(crate) fn pad_to_align(buf: &mut Vec<u8>, align: usize) -> Result<(), StyError> {
    let target = align_up_usize(buf.len(), align)?;
    if target > buf.len() {
        try_reserve_bytes(buf, target - buf.len())?;
        buf.resize(target, 0);
    }
    Ok(())
}

#[inline]
pub(crate) fn wire_len_to_usize(len: u64) -> Result<usize, StyError> {
    usize::try_from(len).map_err(|_| StyError::AddressSpaceOverflow)
}
#[inline]
pub(crate) fn try_reserve_bytes(buf: &mut Vec<u8>, add: usize) -> Result<(), StyError> {
    buf.try_reserve_exact(add)
        .map_err(|_| StyError::OutOfMemory)
}
#[inline]
pub(crate) fn try_vec<T>(cap: usize) -> Result<Vec<T>, StyError> {
    let mut v = Vec::new();
    v.try_reserve_exact(cap)
        .map_err(|_| StyError::OutOfMemory)?;
    Ok(v)
}
#[inline]
pub(crate) fn try_alloc_vec<T: Copy>(len: usize, fill: T) -> Result<Vec<T>, StyError> {
    let mut v = try_vec(len)?;
    v.resize(len, fill);
    Ok(v)
}
#[inline]
pub(crate) fn try_alloc_zeroed(len: usize) -> Result<Vec<u8>, StyError> {
    try_alloc_vec(len, 0u8)
}
#[inline]
pub(crate) fn try_bitmap_filled(len: usize, valid: bool) -> Result<ValidityBitmap, StyError> {
    Ok(ValidityBitmap::from_words(
        try_alloc_vec(len.div_ceil(64), if valid { u64::MAX } else { 0 })?,
        len,
    ))
}

#[inline]
pub(crate) fn checked_subslice<'a>(
    src: &'a [u8],
    start: usize,
    len: usize,
    ctx: &'static str,
) -> Result<&'a [u8], StyError> {
    let end = start
        .checked_add(len)
        .ok_or(StyError::AddressSpaceOverflow)?;
    src.get(start..end).ok_or(StyError::CorruptFormat(ctx))
}

#[inline]
pub(crate) fn ensure(ok: bool, ctx: &'static str) -> Result<(), StyError> {
    if ok {
        Ok(())
    } else {
        Err(StyError::CorruptFormat(ctx))
    }
}

#[inline]
pub(crate) fn ensure_zero(ok: bool, ctx: &'static str) -> Result<(), StyError> {
    if ok {
        Ok(())
    } else {
        Err(StyError::InvalidReservedBytes(ctx))
    }
}

#[inline]
pub(crate) fn check_all_zero(slice: &[u8], ctx: &'static str) -> Result<(), StyError> {
    ensure_zero(!slice.iter().any(|&b| b != 0), ctx)
}

#[inline]
pub(crate) fn check_decompression_budget(
    stored: usize,
    uncomp: usize,
    max_bytes: usize,
    ctx: &'static str,
) -> Result<(), StyError> {
    let ratio = stored
        .saturating_mul(MAX_DECOMP_RATIO)
        .max(MIN_DECOMP_ALLOWANCE);
    if uncomp > max_bytes || uncomp > ratio {
        return Err(StyError::DecompressionBombOrMismatch(ctx));
    }
    Ok(())
}

pub(crate) fn decompress_checked<'a>(
    codec: BlockCodec,
    stored: &'a [u8],
    expected: usize,
    max_bytes: usize,
    decompressor: &mut BlockDecompressor,
    scratch: &'a mut Vec<u8>,
    ctx: &'static str,
) -> Result<&'a [u8], StyError> {
    check_decompression_budget(stored.len(), expected, max_bytes, ctx)?;
    if codec == BlockCodec::None {
        return if stored.len() == expected {
            Ok(stored)
        } else {
            Err(StyError::DecompressionBombOrMismatch(ctx))
        };
    }
    decompressor.decompress_block(codec.to_io_codec(), stored, expected, scratch, max_bytes)?;
    if scratch.len() != expected {
        return Err(StyError::DecompressionBombOrMismatch(ctx));
    }
    Ok(scratch.as_slice())
}

#[inline]
pub(crate) fn validate_cascade(
    depth: u8,
    s0: Stage0Codec,
    s1: BlockCodec,
    max_cascade: u8,
) -> Result<(), StyError> {
    let expected = u8::from(s0 != Stage0Codec::Plain) + u8::from(s1 != BlockCodec::None);
    if max_cascade > MAX_CASCADE || depth > max_cascade || depth != expected {
        return Err(StyError::InvalidCascadeSpec("cascade_depth mismatch"));
    }
    Ok(())
}

#[inline]
#[must_use]
pub(crate) const fn compute_cascade_depth(s0: Stage0Codec, s1: BlockCodec) -> u8 {
    (!matches!(s0, Stage0Codec::Plain) as u8) + (!matches!(s1, BlockCodec::None) as u8)
}

#[inline]
pub(crate) fn check_disjoint(
    intervals: &mut [(u64, u64)],
    msg: &'static str,
) -> Result<(), StyError> {
    crate::model::sort_by_cold(intervals, &mut |a, b| a.0.cmp(&b.0));
    if intervals.windows(2).any(|w| w[0].1 > w[1].0) {
        return Err(StyError::CorruptFormat(msg));
    }
    Ok(())
}

#[derive(Clone, Copy)]
pub(crate) struct LeCursor<'a>(pub(crate) &'a [u8]);

impl<'a> LeCursor<'a> {
    #[inline]
    pub(crate) const fn new(src: &'a [u8]) -> Self {
        Self(src)
    }
    #[inline]
    pub(crate) fn take(&mut self, n: usize, ctx: &'static str) -> Result<&'a [u8], StyError> {
        let (h, t) = self
            .0
            .split_at_checked(n)
            .ok_or(StyError::CorruptFormat(ctx))?;
        self.0 = t;
        Ok(h)
    }
    #[inline]
    pub(crate) fn arr<const N: usize>(&mut self) -> Result<[u8; N], StyError> {
        Ok(self.take(N, "truncated field")?.as_chunks::<N>().0[0])
    }
    #[inline]
    pub(crate) fn u8(&mut self) -> Result<u8, StyError> {
        Ok(self.arr::<1>()?[0])
    }
    #[inline]
    pub(crate) fn u16(&mut self) -> Result<u16, StyError> {
        Ok(u16::from_le_bytes(self.arr::<2>()?))
    }
    #[inline]
    pub(crate) fn u32(&mut self) -> Result<u32, StyError> {
        Ok(u32::from_le_bytes(self.arr::<4>()?))
    }
    #[inline]
    pub(crate) fn u64(&mut self) -> Result<u64, StyError> {
        Ok(u64::from_le_bytes(self.arr::<8>()?))
    }
    #[inline]
    pub(crate) fn i64(&mut self) -> Result<i64, StyError> {
        Ok(i64::from_le_bytes(self.arr::<8>()?))
    }
    #[inline]
    pub(crate) fn i128(&mut self) -> Result<i128, StyError> {
        Ok(i128::from_le_bytes(self.arr::<16>()?))
    }
    #[inline]
    pub(crate) fn check_zeros(&mut self, n: usize, ctx: &'static str) -> Result<(), StyError> {
        check_all_zero(self.take(n, ctx)?, ctx)
    }
}

pub(crate) fn decode_le_vec<T, const N: usize>(
    src: &[u8],
    from_le: fn([u8; N]) -> T,
) -> Result<Vec<T>, StyError> {
    let (chunks, rem) = src.as_chunks::<N>();
    if !rem.is_empty() {
        return Err(StyError::CorruptFormat("LE slice misaligned"));
    }
    let mut out = try_vec(chunks.len())?;
    chunks.iter().for_each(|&c| out.push(from_le(c)));
    Ok(out)
}

#[inline]
pub(crate) fn encode_varbytes_table_by<'a>(
    count: usize,
    get: impl Fn(usize) -> &'a [u8],
    align_data: bool,
    out: &mut Vec<u8>,
) -> Result<(u32, u32), StyError> {
    let off_b = count
        .checked_add(1)
        .and_then(|n| n.checked_mul(4))
        .ok_or(StyError::AddressSpaceOverflow)?;
    let data_off = if align_data {
        align_up_usize(off_b, 8)?
    } else {
        off_b
    };
    let pay_len = (0..count)
        .try_fold(0usize, |a, i| a.checked_add(get(i).len()))
        .ok_or(StyError::AddressSpaceOverflow)?;
    let total = data_off
        .checked_add(pay_len)
        .ok_or(StyError::AddressSpaceOverflow)?;
    let start = out.len();
    try_reserve_bytes(out, total)?;
    let mut cur = 0u32;
    push_le!(out, 0u32);
    for i in 0..count {
        let len =
            u32::try_from(get(i).len()).map_err(|_| StyError::CorruptFormat("varbytes len"))?;
        cur = cur
            .checked_add(len)
            .ok_or(StyError::CorruptFormat("varbytes off"))?;
        push_le!(out, cur);
    }
    out.resize(start + data_off, 0);
    (0..count).for_each(|i| out.extend_from_slice(get(i)));
    Ok((
        u32::try_from(data_off).map_err(|_| StyError::CorruptFormat("aux_off"))?,
        u32::try_from(total).map_err(|_| StyError::CorruptFormat("varbytes total"))?,
    ))
}

#[inline(always)]
fn copy_bytes_fast(dst: &mut [u8], src: &[u8]) {
    let len = src.len();
    debug_assert_eq!(dst.len(), len);
    if len <= 32 {
        if len >= 16 {
            dst[..16].copy_from_slice(&src[..16]);
            dst[len - 16..].copy_from_slice(&src[len - 16..]);
        } else if len >= 8 {
            dst[..8].copy_from_slice(&src[..8]);
            dst[len - 8..].copy_from_slice(&src[len - 8..]);
        } else if len >= 4 {
            dst[..4].copy_from_slice(&src[..4]);
            dst[len - 4..].copy_from_slice(&src[len - 4..]);
        } else if len > 0 {
            dst[0] = src[0];
            dst[len >> 1] = src[len >> 1];
            dst[len - 1] = src[len - 1];
        }
    } else {
        dst.copy_from_slice(src);
    }
}

pub(crate) struct VarBytesZmResult {
    pub(crate) data_off: u32,
    pub(crate) total: u32,
    pub(crate) lo_span: Option<(usize, usize)>,
    pub(crate) hi_span: Option<(usize, usize)>,
}

#[inline]
pub(crate) fn encode_string_views_table_zm(
    views: &[StringView],
    bufs: &[BufferBacking<'_>],
    align_data: bool,
    want_zm: bool,
    out: &mut Vec<u8>,
    mut on_long: impl FnMut(&[u8]),
) -> Result<VarBytesZmResult, StyError> {
    let count = views.len();
    let off_b = count
        .checked_add(1)
        .and_then(|n| n.checked_mul(4))
        .ok_or(StyError::AddressSpaceOverflow)?;
    let data_off = if align_data {
        align_up_usize(off_b, 8)?
    } else {
        off_b
    };
    let mut pay_len = 0usize;
    for sv in views {
        pay_len = pay_len
            .checked_add(sv.len())
            .ok_or(StyError::AddressSpaceOverflow)?;
    }
    let _ = u32::try_from(pay_len).map_err(|_| StyError::CorruptFormat("varbytes off"))?;
    let total = data_off
        .checked_add(pay_len)
        .ok_or(StyError::AddressSpaceOverflow)?;
    let start = out.len();
    try_reserve_bytes(out, total)?;
    out.resize(start + total, 0);
    let (off_dst, pay_dst) = out[start..start + total].split_at_mut(data_off);
    off_dst[0..4].copy_from_slice(&0u32.to_le_bytes());
    let mut cur = 0usize;
    let mut lo_span: Option<(usize, usize)> = None;
    let mut hi_span: Option<(usize, usize)> = None;
    let (mut lo_pfx, mut hi_pfx) = (u32::MAX, 0u32);
    macro_rules! copy_loop {
        (|$sv:ident| $get:expr) => {
            if want_zm {
                for (i, $sv) in views.iter().enumerate() {
                    let b = $get;
                    let len = b.len();
                    let next = cur + len;
                    copy_bytes_fast(&mut pay_dst[cur..next], b);
                    if len <= 64 {
                        let p = u32::from_be_bytes($sv.prefix());
                        if p <= lo_pfx || p >= hi_pfx {
                            if lo_span.is_none_or(|(s, e)| b < &pay_dst[s..e]) {
                                lo_span = Some((cur, next));
                                lo_pfx = p;
                            }
                            if hi_span.is_none_or(|(s, e)| b > &pay_dst[s..e]) {
                                hi_span = Some((cur, next));
                                hi_pfx = p;
                            }
                        }
                    } else {
                        on_long(b);
                    }
                    cur = next;
                    let p = (i + 1) * 4;
                    off_dst[p..p + 4].copy_from_slice(&(cur as u32).to_le_bytes());
                }
            } else {
                for (i, $sv) in views.iter().enumerate() {
                    let b = $get;
                    let next = cur + b.len();
                    copy_bytes_fast(&mut pay_dst[cur..next], b);
                    cur = next;
                    let p = (i + 1) * 4;
                    off_dst[p..p + 4].copy_from_slice(&(cur as u32).to_le_bytes());
                }
            }
        };
    }
    if bufs.is_empty() {
        copy_loop!(|sv| sv.as_bytes(&[]));
    } else if bufs.len() == 1 {
        let buf0 = bufs[0].as_slice();
        copy_loop!(|sv| if sv.is_inline() {
            sv.as_bytes(&[])
        } else {
            let off = sv.offset().unwrap_or(0) as usize;
            &buf0[off..off + sv.len()]
        });
    } else {
        copy_loop!(|sv| sv.as_bytes(bufs));
    }
    Ok(VarBytesZmResult {
        data_off: u32::try_from(data_off).map_err(|_| StyError::CorruptFormat("aux_off"))?,
        total: u32::try_from(total).map_err(|_| StyError::CorruptFormat("varbytes total"))?,
        lo_span,
        hi_span,
    })
}

#[inline]
pub(crate) fn encode_varbytes_table(
    slices: &[&[u8]],
    align_data: bool,
    out: &mut Vec<u8>,
) -> Result<(u32, u32), StyError> {
    encode_varbytes_table_by(slices.len(), |i| slices[i], align_data, out)
}

pub(crate) fn decode_varbytes_table(
    src: &[u8],
    count: usize,
    align_data: bool,
    check_utf8: bool,
) -> Result<(Vec<u32>, &[u8], usize), StyError> {
    let off_b = count
        .checked_add(1)
        .and_then(|n| n.checked_mul(4))
        .ok_or(StyError::AddressSpaceOverflow)?;
    let data_start = if align_data {
        align_up_usize(off_b, 8)?
    } else {
        off_b
    };
    let off_slice = checked_subslice(src, 0, off_b, "varbytes offsets")?;
    if align_data {
        check_all_zero(
            checked_subslice(src, off_b, data_start - off_b, "varbytes pad")?,
            "varbytes pad",
        )?;
    }
    let offsets = decode_le_vec(off_slice, u32::from_le_bytes)?;
    if offsets.first().copied() != Some(0) || offsets.windows(2).any(|w| w[1] < w[0]) {
        return Err(StyError::CorruptFormat("invalid varbytes offsets"));
    }
    let total_bytes = wire_len_to_usize(u64::from(*offsets.last().unwrap_or(&0)))?;
    let payload = checked_subslice(src, data_start, total_bytes, "varbytes payload")?;
    if check_utf8 {
        let s =
            core::str::from_utf8(payload).map_err(|_| StyError::CorruptFormat("invalid UTF-8"))?;
        if offsets.iter().any(|&o| !s.is_char_boundary(o as usize)) {
            return Err(StyError::CorruptFormat("UTF-8 char boundary"));
        }
    }
    Ok((offsets, payload, data_start + total_bytes))
}

#[inline]
fn map_enc_err(e: EncodingError) -> StyError {
    match e {
        EncodingError::OutOfMemory => StyError::OutOfMemory,
        EncodingError::Corrupt(m) | EncodingError::UnexpectedEof(m) => StyError::CorruptFormat(m),
    }
}

#[inline]
pub(crate) fn pack_u32_groups(vals: &[u32], bw: u8, out: &mut Vec<u8>) -> Result<(), StyError> {
    col_enc::pack_u32_groups(vals, bw, out).map_err(map_enc_err)
}

#[inline]
pub(crate) fn pack_u64_groups(vals: &[u64], bw: u8, out: &mut Vec<u8>) -> Result<(), StyError> {
    col_enc::pack_u64_groups(vals, bw, out).map_err(map_enc_err)
}

#[inline]
pub(crate) fn unpack_u32_groups(src: &[u8], count: usize, bw: u8) -> Result<Vec<u32>, StyError> {
    col_enc::unpack_u32_groups(src, count, bw).map_err(map_enc_err)
}

#[inline]
pub(crate) fn unpack_u64_groups(src: &[u8], count: usize, bw: u8) -> Result<Vec<u64>, StyError> {
    col_enc::unpack_u64_groups(src, count, bw).map_err(map_enc_err)
}

#[inline]
pub(crate) fn read_u32_le(src: &[u8], off: usize) -> Result<u32, StyError> {
    LeCursor::new(checked_subslice(src, off, 4, "truncated u32")?).u32()
}

// ============================================================================
// StyHeader (64 B), StyPageFrameHeader (64 B), StyTrailer (64 B)
// ============================================================================

wire_record!(raw pub(crate) struct StyHeader (56, pad = 20, "sty header reserved") {
    major_version: u16, minor_version: u16, cap_flags: u64, header_flags: u32,
    page_align_exp: u8, meta_align_exp: u8, endian_tag: u8, max_cascade: u8,
    writer_epoch_or_seed: u64, schema_fingerprint_xxh64: u64,
});

impl StyHeader {
    #[inline]
    #[must_use]
    pub(crate) const fn page_align(&self) -> u64 {
        1u64 << self.page_align_exp
    }
    #[must_use]
    pub(crate) fn encode(&self) -> [u8; HEADER_LEN] {
        let mut v = Vec::with_capacity(HEADER_LEN);
        v.extend_from_slice(&HEADER_MAGIC);
        self.encode_raw(&mut v);
        push_le!(v, compute_masked_crc(&v));
        v.as_chunks::<HEADER_LEN>().0[0]
    }
    pub(crate) fn decode(bytes: &[u8]) -> Result<Self, StyError> {
        let h = checked_subslice(bytes, 0, HEADER_LEN, "truncated sty header")?;
        verify_masked_crc(&h[..60], read_u32_le(h, 60)?, "sty header")?;
        ensure(h[..4] == HEADER_MAGIC, "invalid sty header magic")?;
        let s = Self::decode_raw(h[4..60].try_into().unwrap())?;
        if s.major_version != MAJOR_VERSION
            || ((s.cap_flags & cap_flags::REQUIRED_REGION_MASK) & !cap_flags::KNOWN_REQUIRED_MASK)
                != 0
        {
            return Err(StyError::UnsupportedCapability("unsupported version/cap"));
        }
        ensure_zero(
            (s.header_flags & !header_flags::KNOWN_MASK) == 0,
            "sty header_flags",
        )?;
        ensure(
            (MIN_PAGE_ALIGN_EXP..=MAX_PAGE_ALIGN_EXP).contains(&s.page_align_exp)
                && s.meta_align_exp == META_ALIGN_EXP
                && s.endian_tag == ENDIAN_TAG_LE,
            "invalid sty header layout tags",
        )?;
        if s.max_cascade > MAX_CASCADE {
            return Err(StyError::InvalidCascadeSpec("header max_cascade > 2"));
        }
        Ok(s)
    }
}

wire_record!(raw pub(crate) struct StyPageFrameHeader (56) {
    page_kind: PageKind, cascade_depth: u8, stage0_codec: Stage0Codec, stage1_codec: BlockCodec,
    stripe_ordinal: u32, physical_col_id: u32, first_row_in_stripe: u32, row_count: u32,
    null_count: u32, stored_payload_len: u32, logical_stage_len: u32,
    uncompressed_logical_len: u32, validity_byte_len: u32, aux_buffer_offset: u32,
    page_flags: u32, _reserved: u32, payload_crc32c_masked: u32,
});

impl StyPageFrameHeader {
    #[must_use]
    pub(crate) fn encode(&self) -> [u8; PAGE_HEADER_LEN] {
        let mut b = [0u8; PAGE_HEADER_LEN];
        b[0..4].copy_from_slice(&PAGE_MAGIC);
        b[4] = self.page_kind as u8;
        b[5] = self.cascade_depth;
        b[6] = self.stage0_codec as u8;
        b[7] = self.stage1_codec as u8;
        b[8..12].copy_from_slice(&self.stripe_ordinal.to_le_bytes());
        b[12..16].copy_from_slice(&self.physical_col_id.to_le_bytes());
        b[16..20].copy_from_slice(&self.first_row_in_stripe.to_le_bytes());
        b[20..24].copy_from_slice(&self.row_count.to_le_bytes());
        b[24..28].copy_from_slice(&self.null_count.to_le_bytes());
        b[28..32].copy_from_slice(&self.stored_payload_len.to_le_bytes());
        b[32..36].copy_from_slice(&self.logical_stage_len.to_le_bytes());
        b[36..40].copy_from_slice(&self.uncompressed_logical_len.to_le_bytes());
        b[40..44].copy_from_slice(&self.validity_byte_len.to_le_bytes());
        b[44..48].copy_from_slice(&self.aux_buffer_offset.to_le_bytes());
        b[48..52].copy_from_slice(&self.page_flags.to_le_bytes());
        b[52..56].copy_from_slice(&self._reserved.to_le_bytes());
        b[56..60].copy_from_slice(&self.payload_crc32c_masked.to_le_bytes());
        let crc = compute_masked_crc(&b[..60]);
        b[60..64].copy_from_slice(&crc.to_le_bytes());
        b
    }
    pub(crate) fn decode(
        bytes: &[u8],
        max_cascade: u8,
        max_page_bytes: usize,
    ) -> Result<Self, StyError> {
        let h = checked_subslice(bytes, 0, PAGE_HEADER_LEN, "truncated page header")?;
        verify_masked_crc(&h[..60], read_u32_le(h, 60)?, "page frame header")?;
        ensure(h[..4] == PAGE_MAGIC, "invalid page magic")?;
        let s = Self::decode_raw(h[4..60].try_into().unwrap())?;
        validate_cascade(s.cascade_depth, s.stage0_codec, s.stage1_codec, max_cascade)?;
        ensure_zero(
            s._reserved == 0 && (s.page_flags & !page_flags::KNOWN_MASK) == 0,
            "page header reserved/flags",
        )?;
        ensure(
            s.null_count <= s.row_count
                && (s.stage1_codec != BlockCodec::None
                    || s.logical_stage_len == s.stored_payload_len),
            "invalid page counts/len",
        )?;
        let cap = max_page_bytes.min(MAX_PAGE_UNCOMPRESSED_BYTES);
        if wire_len_to_usize(u64::from(s.row_count))? > cap
            || wire_len_to_usize(u64::from(s.uncompressed_logical_len))? > cap
        {
            return Err(StyError::DecompressionBombOrMismatch("page exceeds cap"));
        }
        check_decompression_budget(
            wire_len_to_usize(u64::from(s.stored_payload_len))?,
            wire_len_to_usize(u64::from(s.logical_stage_len))?,
            cap,
            "page logical stage",
        )?;
        let exp_val = if s.null_count == 0 || s.null_count == s.row_count {
            0
        } else {
            align_up_8(u64::from(s.row_count).div_ceil(8))?
        };
        ensure(
            s.validity_byte_len <= s.logical_stage_len
                && (s.validity_byte_len & 7) == 0
                && s.aux_buffer_offset <= s.logical_stage_len
                && (s.aux_buffer_offset & 7) == 0
                && u64::from(s.validity_byte_len) == exp_val,
            "invalid page bitmap/aux offset",
        )?;
        Ok(s)
    }
}

wire_record!(raw pub(crate) struct StyTrailer (56, pad = 4, "sty trailer reserved") {
    footer_offset: u64, footer_stored_len: u32, footer_uncompressed_len: u32,
    footer_codec: BlockCodec, footer_flags: u8, major_version: u16, stripe_count: u32,
    column_count: u32, total_row_count: u64, aux_slab_count: u32,
    footer_crc32c_masked: u32, file_size_bytes: u64,
});

impl StyTrailer {
    #[must_use]
    pub(crate) fn encode(&self) -> [u8; TRAILER_LEN] {
        let mut v = Vec::with_capacity(TRAILER_LEN);
        self.encode_raw(&mut v);
        push_le!(v, compute_masked_crc(&v));
        v.extend_from_slice(&TRAILER_MAGIC);
        v.as_chunks::<TRAILER_LEN>().0[0]
    }
    pub(crate) fn decode(bytes: &[u8], max_footer_bytes: usize) -> Result<Self, StyError> {
        let tr = checked_subslice(bytes, 0, TRAILER_LEN, "truncated sty trailer")?;
        ensure(tr[60..64] == TRAILER_MAGIC, "invalid trailer magic")?;
        verify_masked_crc(&tr[..56], read_u32_le(tr, 56)?, "sty trailer")?;
        let s = Self::decode_raw(tr[..56].try_into().unwrap())?;
        let _ = BlockCodec::from_footer_u8(s.footer_codec as u8)?;
        ensure_zero(
            (s.footer_flags & !footer_flags::KNOWN_MASK) == 0,
            "footer_flags",
        )?;
        if s.major_version != MAJOR_VERSION {
            return Err(StyError::UnsupportedCapability("unsupported trailer ver"));
        }
        ensure(
            s.file_size_bytes >= MIN_FILE_SIZE
                && s.footer_offset >= HEADER_LEN as u64
                && (s.footer_offset & 7) == 0,
            "invalid trailer size/offset",
        )?;
        let cap = max_footer_bytes.min(MAX_FOOTER_UNCOMPRESSED_BYTES);
        let (uncomp, stored) = (
            wire_len_to_usize(u64::from(s.footer_uncompressed_len))?,
            wire_len_to_usize(u64::from(s.footer_stored_len))?,
        );
        if uncomp < FOOTER_HEADER_LEN || uncomp > cap {
            return Err(StyError::DecompressionBombOrMismatch("footer len OOB"));
        }
        ensure(
            s.footer_codec != BlockCodec::None || stored == uncomp,
            "uncompressed footer len mismatch",
        )?;
        check_decompression_budget(stored, uncomp, cap, "sty footer")?;
        let fend = s
            .footer_offset
            .checked_add(align_up_8(u64::from(s.footer_stored_len))?)
            .ok_or(StyError::CorruptFormat("footer end overflow"))?;
        ensure(
            fend == s.file_size_bytes - (TRAILER_LEN as u64)
                && wire_len_to_usize(u64::from(s.column_count))? <= MAX_SCHEMA_COLUMNS,
            "trailer alignment/col limit",
        )?;
        Ok(s)
    }
}
