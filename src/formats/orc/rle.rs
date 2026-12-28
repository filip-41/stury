//! Apache ORC v0.12 stream decoders and encoders:
//! - Byte RLE & MSB-first Boolean RLE (`PRESENT` / `BOOLEAN`)
//! - Integer RLEv1 (signed & unsigned)
//! - Integer RLEv2 (`SHORT_REPEAT`, `DIRECT`, `PATCHED_BASE`, `DELTA`)
//! - Unbounded zigzag varint decoding/encoding for `DECIMAL`

#![forbid(unsafe_code)]

use alloc::vec;
use alloc::vec::Vec;

use crate::model::columnar::ValidityBitmap;
use crate::model::wire::{
    read_uleb128, write_uleb128, zigzag_decode_64, zigzag_decode_128, zigzag_encode_64,
    zigzag_encode_128,
};

use super::OrcError;

/// Maximum single RLE run/literal batch size allowed before checking remaining output budget.
const MAX_RLE_CHUNK: usize = 512;

/// Maps ORC RLEv2 5-bit encoded bit-width `fb` (`0..=31`) to actual bit width (`1..=64`).
#[inline]
pub(crate) const fn fb_to_bits(fb: u8) -> u8 {
    match fb {
        0..=23 => fb + 1,
        24 => 26,
        25 => 28,
        26 => 30,
        27 => 32,
        28 => 40,
        29 => 48,
        30 => 56,
        _ => 64,
    }
}

/// Returns the smallest ORC RLEv2 encoded bit-width `fb` (`0..=31`) capable of holding `bits`.
#[inline]
pub(crate) const fn bits_to_fb(bits: u8) -> u8 {
    match bits {
        0..=1 => 0,
        2..=24 => bits - 1,
        25..=26 => 24,
        27..=28 => 25,
        29..=30 => 26,
        31..=32 => 27,
        33..=40 => 28,
        41..=48 => 29,
        49..=56 => 30,
        _ => 31,
    }
}

/// Minimum bit width (`1..=64`) needed to represent `v` in unsigned binary.
#[inline]
pub(crate) const fn closest_bits_unsigned(v: u64) -> u8 {
    let raw = if v == 0 {
        1
    } else {
        (64 - v.leading_zeros()) as u8
    };
    fb_to_bits(bits_to_fb(raw))
}

#[inline]
pub(crate) const fn zigzag_decode_u64(v: u64) -> i64 {
    zigzag_decode_64(v)
}

#[inline]
pub(crate) const fn zigzag_encode_i64(v: i64) -> u64 {
    zigzag_encode_64(v)
}

#[inline]
pub(crate) const fn zigzag_decode_u128(v: u128) -> i128 {
    zigzag_decode_128(v)
}

#[inline]
pub(crate) const fn zigzag_encode_i128(v: i128) -> u128 {
    zigzag_encode_128(v)
}

/// Reads an unsigned LEB128 `u64` varint from `src[pos..]`.
#[inline]
pub(crate) fn read_varint_u64(src: &[u8], pos: &mut usize) -> Result<u64, OrcError> {
    read_uleb128(src, pos).ok_or(OrcError::Corrupt("invalid or truncated ORC varint"))
}

/// Writes an unsigned LEB128 `u64` varint to `out`.
#[inline]
pub(crate) fn write_varint_u64(v: u64, out: &mut Vec<u8>) {
    write_uleb128(out, v);
}

/// Reads a signed zigzag-encoded unbounded varint into `i128` (for ORC `DECIMAL`).
pub(crate) fn read_varint_i128(src: &[u8], pos: &mut usize) -> Result<i128, OrcError> {
    let mut out = 0u128;
    let mut shift = 0u32;
    for _ in 0..19 {
        let &b = src
            .get(*pos)
            .ok_or(OrcError::Corrupt("truncated ORC decimal varint"))?;
        *pos += 1;
        if shift == 126 && (b & 0xFC) != 0 {
            return Err(OrcError::Corrupt("ORC decimal varint overflows i128"));
        }
        out |= u128::from(b & 0x7F) << shift;
        if (b & 0x80) == 0 {
            return Ok(zigzag_decode_u128(out));
        }
        shift += 7;
    }
    Err(OrcError::Corrupt("ORC decimal varint exceeds 128 bits"))
}

/// Writes a signed zigzag-encoded `i128` varint (for ORC `DECIMAL`).
pub(crate) fn write_varint_i128(v: i128, out: &mut Vec<u8>) {
    let mut u = zigzag_encode_i128(v);
    while u >= 0x80 {
        out.push((u as u8 & 0x7F) | 0x80);
        u >>= 7;
    }
    out.push(u as u8);
}

/// Decodes exactly `count` bytes from an ORC Byte RLE stream, strictly bounding output size.
pub(crate) fn decode_byte_rle(src: &[u8], count: usize) -> Result<Vec<u8>, OrcError> {
    let mut out = Vec::new();
    out.try_reserve(count.min(64 * 1024))
        .map_err(|_| OrcError::OutOfMemory)?;
    let mut pos = 0usize;
    while out.len() < count {
        let &ctrl = src
            .get(pos)
            .ok_or(OrcError::Corrupt("truncated ORC Byte RLE stream"))?;
        pos += 1;
        let rem = count - out.len();
        if ctrl <= 127 {
            let run = usize::from(ctrl) + 3;
            let &val = src
                .get(pos)
                .ok_or(OrcError::Corrupt("truncated ORC Byte RLE run value"))?;
            pos += 1;
            let take = run.min(rem);
            out.try_reserve(take).map_err(|_| OrcError::OutOfMemory)?;
            out.resize(out.len() + take, val);
        } else {
            let lit = 256 - usize::from(ctrl);
            let end = pos
                .checked_add(lit)
                .filter(|&e| e <= src.len())
                .ok_or(OrcError::Corrupt("truncated ORC Byte RLE literals"))?;
            let take = lit.min(rem);
            out.try_reserve(take).map_err(|_| OrcError::OutOfMemory)?;
            out.extend_from_slice(&src[pos..pos + take]);
            pos = end;
        }
    }
    Ok(out)
}

/// Encodes `bytes` using ORC Byte RLE.
pub(crate) fn encode_byte_rle(bytes: &[u8], out: &mut Vec<u8>) {
    let mut i = 0usize;
    let n = bytes.len();
    while i < n {
        let b = bytes[i];
        let mut run = 1usize;
        while i + run < n && bytes[i + run] == b && run < 130 {
            run += 1;
        }
        if run >= 3 {
            out.push((run - 3) as u8);
            out.push(b);
            i += run;
            continue;
        }
        let lit_start = i;
        while i < n && i - lit_start < 128 {
            if i + 2 < n && bytes[i] == bytes[i + 1] && bytes[i] == bytes[i + 2] {
                break;
            }
            i += 1;
        }
        let lit_len = i - lit_start;
        out.push((256 - lit_len) as u8);
        out.extend_from_slice(&bytes[lit_start..i]);
    }
}

/// Decodes exactly `count` booleans from an ORC MSB-first Byte RLE bitstream directly into an
/// LSB-ordered [`ValidityBitmap`] (8× less memory than `Vec<u8>`), returning `(bitmap, non_null)`.
/// Returns `(None, count)` when every row is valid.
pub(crate) fn decode_bool_rle_bitmap(
    src: &[u8],
    count: usize,
) -> Result<(Option<ValidityBitmap>, usize), OrcError> {
    if count == 0 {
        return Ok((None, 0));
    }
    let byte_count = count.div_ceil(8);
    let raw = decode_byte_rle(src, byte_count)?;
    let n_words = count.div_ceil(64);
    let mut words = Vec::new();
    words
        .try_reserve_exact(n_words)
        .map_err(|_| OrcError::OutOfMemory)?;
    let mut non_null = 0usize;
    let mut chunks = raw.chunks_exact(8);
    for c in &mut chunks {
        let word = u64::from_le_bytes([
            c[0].reverse_bits(),
            c[1].reverse_bits(),
            c[2].reverse_bits(),
            c[3].reverse_bits(),
            c[4].reverse_bits(),
            c[5].reverse_bits(),
            c[6].reverse_bits(),
            c[7].reverse_bits(),
        ]);
        non_null += word.count_ones() as usize;
        words.push(word);
    }
    let rem_bytes = chunks.remainder();
    if !rem_bytes.is_empty() {
        let mut buf = [0u8; 8];
        for (dst, &b) in buf.iter_mut().zip(rem_bytes) {
            *dst = b.reverse_bits();
        }
        let mut word = u64::from_le_bytes(buf);
        let rem_bits = count & 63;
        if rem_bits != 0 {
            word &= (1u64 << rem_bits) - 1;
        }
        non_null += word.count_ones() as usize;
        words.push(word);
    } else {
        let rem_bits = count & 63;
        if rem_bits != 0
            && let Some(last) = words.last_mut()
        {
            let before = last.count_ones() as usize;
            *last &= (1u64 << rem_bits) - 1;
            non_null -= before - last.count_ones() as usize;
        }
    }
    if non_null == count {
        Ok((None, count))
    } else {
        Ok((Some(ValidityBitmap::from_words(words, count)), non_null))
    }
}

/// Decodes exactly `count` booleans from an ORC MSB-first Byte RLE bitstream.
/// Returns `Vec<u8>` with `0` for `false` and `1` for `true`.
pub(crate) fn decode_bool_rle(src: &[u8], count: usize) -> Result<Vec<u8>, OrcError> {
    let byte_count = count.div_ceil(8);
    let raw = decode_byte_rle(src, byte_count)?;
    let mut out = Vec::new();
    out.try_reserve_exact(count)
        .map_err(|_| OrcError::OutOfMemory)?;
    for i in 0..count {
        let byte = raw[i / 8];
        let bit = (byte >> (7 - (i % 8))) & 1;
        out.push(bit);
    }
    Ok(out)
}

/// Encodes `bools` (`0`/`1` bytes) into an ORC MSB-first Byte RLE bitstream.
pub(crate) fn encode_bool_rle(bools: &[u8], out: &mut Vec<u8>) {
    let mut packed = vec![0u8; bools.len().div_ceil(8)];
    for (i, &b) in bools.iter().enumerate() {
        if b != 0 {
            packed[i / 8] |= 1 << (7 - (i % 8));
        }
    }
    encode_byte_rle(&packed, out);
}

/// Decodes exactly `count` integers from an ORC RLEv1 stream.
pub(crate) fn decode_rle_v1(src: &[u8], count: usize, signed: bool) -> Result<Vec<i64>, OrcError> {
    let mut out = Vec::new();
    out.try_reserve(count.min(64 * 1024))
        .map_err(|_| OrcError::OutOfMemory)?;
    let mut pos = 0usize;
    while out.len() < count {
        let &ctrl = src
            .get(pos)
            .ok_or(OrcError::Corrupt("truncated ORC RLEv1 header"))?;
        pos += 1;
        let rem = count - out.len();
        if ctrl <= 127 {
            let run = usize::from(ctrl) + 3;
            let &delta_b = src
                .get(pos)
                .ok_or(OrcError::Corrupt("truncated ORC RLEv1 delta"))?;
            pos += 1;
            let delta = i64::from(delta_b as i8);
            let raw_base = read_varint_u64(src, &mut pos)?;
            let mut val = if signed {
                zigzag_decode_u64(raw_base)
            } else {
                raw_base as i64
            };
            let take = run.min(rem);
            out.try_reserve(take).map_err(|_| OrcError::OutOfMemory)?;
            for _ in 0..take {
                out.push(val);
                val = val.wrapping_add(delta);
            }
        } else {
            let lit = 256 - usize::from(ctrl);
            let take = lit.min(rem);
            out.try_reserve(take).map_err(|_| OrcError::OutOfMemory)?;
            for i in 0..lit {
                let raw = read_varint_u64(src, &mut pos)?;
                if i < take {
                    let v = if signed {
                        zigzag_decode_u64(raw)
                    } else {
                        raw as i64
                    };
                    out.push(v);
                }
            }
        }
    }
    Ok(out)
}

/// Bit-packed big-endian integer reader over a byte slice (for ORC RLEv2).
struct BitReader<'a> {
    data: &'a [u8],
    pos: usize,
    cur: u8,
    bits_left: u8,
}

impl<'a> BitReader<'a> {
    const fn new(data: &'a [u8]) -> Self {
        Self {
            data,
            pos: 0,
            cur: 0,
            bits_left: 0,
        }
    }

    fn read_bits(&mut self, mut bits: u8) -> Result<u64, OrcError> {
        if bits == 0 {
            return Ok(0);
        }
        if bits > 64 {
            return Err(OrcError::Corrupt("ORC RLEv2 bit width exceeds 64"));
        }
        let mut out = 0u64;
        while bits > 0 {
            if self.bits_left == 0 {
                let &b = self
                    .data
                    .get(self.pos)
                    .ok_or(OrcError::Corrupt("truncated ORC RLEv2 bitstream"))?;
                self.pos += 1;
                self.cur = b;
                self.bits_left = 8;
            }
            let take = bits.min(self.bits_left);
            let shift = self.bits_left - take;
            let mask = ((1u16 << take) - 1) as u8;
            let chunk = (self.cur >> shift) & mask;
            out = (out << take) | u64::from(chunk);
            self.bits_left -= take;
            bits -= take;
        }
        Ok(out)
    }

    fn align_byte(&mut self) {
        self.bits_left = 0;
        self.cur = 0;
    }

    fn read_unpacked(&mut self, count: usize, width: u8, out: &mut [u64]) -> Result<(), OrcError> {
        if width == 0 {
            out[..count].fill(0);
            return Ok(());
        }
        let total_bits = count
            .checked_mul(usize::from(width))
            .ok_or(OrcError::Corrupt("ORC RLEv2 bit count overflow"))?;
        let need_bytes = total_bits.div_ceil(8);
        let avail = self.data.len().saturating_sub(self.pos);
        if self.bits_left == 0 && need_bytes > avail {
            return Err(OrcError::Corrupt("truncated ORC RLEv2 packed values"));
        }
        for slot in &mut out[..count] {
            *slot = self.read_bits(width)?;
        }
        self.align_byte();
        Ok(())
    }

    fn read_byte(&mut self) -> Result<u8, OrcError> {
        let &b = self
            .data
            .get(self.pos)
            .ok_or(OrcError::Corrupt("truncated ORC RLEv2 byte"))?;
        self.pos += 1;
        Ok(b)
    }

    fn read_be_bytes(&mut self, n: usize) -> Result<u64, OrcError> {
        if n == 0 || n > 8 {
            return Err(OrcError::Corrupt("ORC RLEv2 base byte width out of range"));
        }
        let end = self
            .pos
            .checked_add(n)
            .filter(|&e| e <= self.data.len())
            .ok_or(OrcError::Corrupt("truncated ORC RLEv2 base integer"))?;
        let mut v = 0u64;
        for &b in &self.data[self.pos..end] {
            v = (v << 8) | u64::from(b);
        }
        self.pos = end;
        Ok(v)
    }

    fn read_varint_u64(&mut self) -> Result<u64, OrcError> {
        read_varint_u64(self.data, &mut self.pos)
    }
}

/// Decodes exactly `count` integers from an ORC RLEv2 stream, covering all 4 sub-encodings:
/// `SHORT_REPEAT` (`00`), `DIRECT` (`01`), `PATCHED_BASE` (`10`), and `DELTA` (`11`).
pub(crate) fn decode_rle_v2(src: &[u8], count: usize, signed: bool) -> Result<Vec<i64>, OrcError> {
    let mut out = Vec::new();
    out.try_reserve(count.min(64 * 1024))
        .map_err(|_| OrcError::OutOfMemory)?;
    let mut br = BitReader::new(src);
    let mut scratch = [0u64; MAX_RLE_CHUNK];
    let mut patches = [0u64; MAX_RLE_CHUNK];

    while out.len() < count {
        let first = br.read_byte()?;
        let enc = (first >> 6) & 0x03;
        let rem = count - out.len();
        match enc {
            // SHORT_REPEAT (00)
            0 => {
                let width_bytes = usize::from((first >> 3) & 0x07) + 1;
                let run_len = usize::from(first & 0x07) + 3;
                let raw = br.read_be_bytes(width_bytes)?;
                let val = if signed {
                    zigzag_decode_u64(raw)
                } else {
                    raw as i64
                };
                let take = run_len.min(rem);
                out.try_reserve(take).map_err(|_| OrcError::OutOfMemory)?;
                out.resize(out.len() + take, val);
            }
            // DIRECT (01)
            1 => {
                let fb = (first >> 1) & 0x1F;
                let width = fb_to_bits(fb);
                let second = br.read_byte()?;
                let run_len = ((usize::from(first & 1) << 8) | usize::from(second)) + 1;
                br.read_unpacked(run_len, width, &mut scratch)?;
                let take = run_len.min(rem);
                out.try_reserve(take).map_err(|_| OrcError::OutOfMemory)?;
                for &raw in &scratch[..take] {
                    let v = if signed {
                        zigzag_decode_u64(raw)
                    } else {
                        raw as i64
                    };
                    out.push(v);
                }
            }
            // PATCHED_BASE (10)
            2 => {
                let fb = (first >> 1) & 0x1F;
                let width = fb_to_bits(fb);
                let second = br.read_byte()?;
                let run_len = ((usize::from(first & 1) << 8) | usize::from(second)) + 1;
                let third = br.read_byte()?;
                let bw = usize::from((third >> 5) & 0x07) + 1;
                let pw = fb_to_bits(third & 0x1F);
                let fourth = br.read_byte()?;
                let pgw = ((fourth >> 5) & 0x07) + 1;
                let pl = usize::from(fourth & 0x1F);

                let raw_base = br.read_be_bytes(bw)?;
                let sign_bit = 1u64 << (bw * 8 - 1);
                let is_neg = (raw_base & sign_bit) != 0;
                let mag = (raw_base & !sign_bit) as i64;
                let base = if is_neg { mag.wrapping_neg() } else { mag };

                br.read_unpacked(run_len, width, &mut scratch)?;

                let raw_gp = pgw
                    .checked_add(pw)
                    .filter(|&w| w <= 64)
                    .ok_or(OrcError::Corrupt("ORC PATCHED_BASE patch width overflow"))?;
                let gap_patch_bits = fb_to_bits(bits_to_fb(raw_gp));
                if pl > MAX_RLE_CHUNK {
                    return Err(OrcError::Corrupt("ORC PATCHED_BASE patch list too large"));
                }
                br.read_unpacked(pl, gap_patch_bits, &mut patches)?;

                let patch_mask = if pw >= 64 { u64::MAX } else { (1u64 << pw) - 1 };
                let mut cur_idx = 0usize;
                for &gp in &patches[..pl] {
                    let gap = (gp >> pw) as usize;
                    let patch_val = gp & patch_mask;
                    cur_idx = cur_idx
                        .checked_add(gap)
                        .filter(|&i| i < run_len)
                        .ok_or(OrcError::Corrupt("ORC PATCHED_BASE patch index OOB"))?;
                    if patch_val != 0 {
                        let used_bits = (64 - patch_val.leading_zeros()) as u8;
                        if width >= 64 || width.checked_add(used_bits).is_none_or(|s| s > 64) {
                            return Err(OrcError::Corrupt(
                                "ORC PATCHED_BASE patch overflows 64 bits",
                            ));
                        }
                        scratch[cur_idx] |= patch_val << width;
                    }
                }

                let take = run_len.min(rem);
                out.try_reserve(take).map_err(|_| OrcError::OutOfMemory)?;
                for &v in &scratch[..take] {
                    out.push(base.wrapping_add(v as i64));
                }
            }
            // DELTA (11)
            _ => {
                let fb = (first >> 1) & 0x1F;
                let width = if fb == 0 { 0 } else { fb_to_bits(fb) };
                let second = br.read_byte()?;
                let run_len = ((usize::from(first & 1) << 8) | usize::from(second)) + 1;

                let raw_base = br.read_varint_u64()?;
                let base = if signed {
                    zigzag_decode_u64(raw_base)
                } else {
                    raw_base as i64
                };
                let delta_base = zigzag_decode_u64(br.read_varint_u64()?);

                let take = run_len.min(rem);
                out.try_reserve(take).map_err(|_| OrcError::OutOfMemory)?;
                out.push(base);
                if run_len == 1 {
                    continue;
                }
                let mut prev = base.wrapping_add(delta_base);
                if take >= 2 {
                    out.push(prev);
                }
                if width == 0 {
                    for i in 2..run_len {
                        prev = prev.wrapping_add(delta_base);
                        if i < take {
                            out.push(prev);
                        }
                    }
                } else {
                    let delta_cnt = run_len - 2;
                    if delta_cnt > 0 {
                        br.read_unpacked(delta_cnt, width, &mut scratch)?;
                        for (j, &d) in scratch[..delta_cnt].iter().enumerate() {
                            let d_i64 = d as i64;
                            prev = if delta_base >= 0 {
                                prev.wrapping_add(d_i64)
                            } else {
                                prev.wrapping_sub(d_i64)
                            };
                            if j + 2 < take {
                                out.push(prev);
                            }
                        }
                    }
                }
            }
        }
    }
    Ok(out)
}

/// Dispatches between ORC RLEv1 (`Direct` / `Dictionary`) and RLEv2 (`DirectV2` / `DictionaryV2`).
pub(crate) fn decode_ints(
    src: &[u8],
    count: usize,
    signed: bool,
    v2: bool,
) -> Result<Vec<i64>, OrcError> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if v2 {
        decode_rle_v2(src, count, signed)
    } else {
        decode_rle_v1(src, count, signed)
    }
}

/// Bit-packed big-endian writer for ORC RLEv2 encoding.
struct BitWriter<'a> {
    out: &'a mut Vec<u8>,
    cur: u8,
    bits_used: u8,
}

impl<'a> BitWriter<'a> {
    fn new(out: &'a mut Vec<u8>) -> Self {
        Self {
            out,
            cur: 0,
            bits_used: 0,
        }
    }

    fn write_bits(&mut self, val: u64, mut bits: u8) {
        while bits > 0 {
            let space = 8 - self.bits_used;
            let take = bits.min(space);
            let shift = bits - take;
            let chunk = ((val >> shift) & ((1u64 << take) - 1)) as u8;
            self.cur |= chunk << (space - take);
            self.bits_used += take;
            bits -= take;
            if self.bits_used == 8 {
                self.out.push(self.cur);
                self.cur = 0;
                self.bits_used = 0;
            }
        }
    }

    fn flush(&mut self) {
        if self.bits_used > 0 {
            self.out.push(self.cur);
            self.cur = 0;
            self.bits_used = 0;
        }
    }
}

/// Encodes `values` as ORC RLEv2 (`SHORT_REPEAT`, `DELTA`, or `DIRECT`).
pub(crate) fn encode_rle_v2(values: &[i64], signed: bool, out: &mut Vec<u8>) {
    let mut i = 0usize;
    let n = values.len();
    while i < n {
        // Check SHORT_REPEAT run (3..=10 identical values).
        let first = values[i];
        let mut rep = 1usize;
        while i + rep < n && values[i + rep] == first && rep < MAX_RLE_CHUNK {
            rep += 1;
        }
        if (3..=10).contains(&rep) {
            let enc = if signed {
                zigzag_encode_i64(first)
            } else {
                first as u64
            };
            let w_bytes = if enc == 0 {
                1usize
            } else {
                ((64 - enc.leading_zeros()) as usize).div_ceil(8)
            };
            let hdr = (((w_bytes - 1) as u8) << 3) | ((rep - 3) as u8);
            out.push(hdr);
            for sh in (0..w_bytes).rev() {
                out.push((enc >> (sh * 8)) as u8);
            }
            i += rep;
            continue;
        }

        // Long constant run (>= 11) -> DELTA with fb = 0, delta_base = 0.
        if rep >= 11 {
            let len_m1 = rep - 1;
            out.push(0xC0 | (((len_m1 >> 8) & 1) as u8));
            out.push((len_m1 & 0xFF) as u8);
            let enc_base = if signed {
                zigzag_encode_i64(first)
            } else {
                first as u64
            };
            write_varint_u64(enc_base, out);
            write_varint_u64(0, out);
            i += rep;
            continue;
        }

        // Check linear arithmetic progression (DELTA with fb = 0) of length >= 4.
        let max_len = (n - i).min(MAX_RLE_CHUNK);
        if max_len >= 4 {
            let step = values[i + 1].wrapping_sub(first);
            let mut lin = 2usize;
            while lin < max_len && values[i + lin].wrapping_sub(values[i + lin - 1]) == step {
                lin += 1;
            }
            if lin >= 4 {
                let len_m1 = lin - 1;
                out.push(0xC0 | (((len_m1 >> 8) & 1) as u8));
                out.push((len_m1 & 0xFF) as u8);
                let enc_base = if signed {
                    zigzag_encode_i64(first)
                } else {
                    first as u64
                };
                write_varint_u64(enc_base, out);
                write_varint_u64(zigzag_encode_i64(step), out);
                i += lin;
                continue;
            }
        }

        // Otherwise emit DIRECT chunk up to 512 values, stopping early before a run >= 3.
        let mut end = i + 1;
        while end < n && end - i < MAX_RLE_CHUNK {
            if end + 2 < n && values[end] == values[end + 1] && values[end] == values[end + 2] {
                break;
            }
            end += 1;
        }
        let chunk = &values[i..end];
        let mut max_u = 0u64;
        for &v in chunk {
            let u = if signed {
                zigzag_encode_i64(v)
            } else {
                v as u64
            };
            max_u |= u;
        }
        let width = closest_bits_unsigned(max_u);
        let fb = bits_to_fb(width);
        let len_m1 = chunk.len() - 1;
        out.push(0x40 | (fb << 1) | (((len_m1 >> 8) & 1) as u8));
        out.push((len_m1 & 0xFF) as u8);
        let mut bw = BitWriter::new(out);
        for &v in chunk {
            let u = if signed {
                zigzag_encode_i64(v)
            } else {
                v as u64
            };
            bw.write_bits(u, width);
        }
        bw.flush();
        i = end;
    }
}
