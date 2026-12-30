//! Pure-Rust `no_std + alloc` XZ / LZMA2 (`.xz`) stream decoder (`#![forbid(unsafe_code)]`).
//!
//! Supports XZ 1.0.4 (`\xFD7zXZ\0`, `None`/`CRC32`/`CRC64`/`SHA-256` checks, VLI headers, LZMA2
//! uncompressed & range-coded LZMA chunks with `lc`/`lp`/`pb`, Index & Footer verification,
//! Stream Padding, concatenated streams) with strict `max_dict` and incremental `max_bytes` caps.

#![forbid(unsafe_code)]

use alloc::vec::Vec;
use core::fmt;

use crate::host::{ByteRead, IoError};
use crate::io::checksum::{Crc32, Sha256, crc32_ieee};
use crate::io::compress::{CompressError, drain_reader_to_vec, ok_io, read_exact_from, reserve_io};

/// Default maximum LZMA2 dictionary size (`64 MiB`, covering `xz -0` through `xz -9`).
pub const DEFAULT_XZ_MAX_DICT_BYTES: usize = 64 * 1024 * 1024;
/// Default maximum number of block index records retained per XZ stream.
const DEFAULT_XZ_MAX_BLOCKS: usize = 65_536;

const XZ_MAGIC: [u8; 6] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00];
const PROB_INIT: u16 = 1024;

/// ECMA-182 reflected CRC-64 table (`0xC96C_5795_D787_0F42`) used by XZ.
const CRC64_TABLE: [u64; 256] = {
    let (mut t, mut i) = ([0u64; 256], 0usize);
    while i < 256 {
        let (mut c, mut j) = (i as u64, 0);
        while j < 8 {
            c = (c >> 1) ^ (0xC96C_5795_D787_0F42 & (c & 1).wrapping_neg());
            j += 1;
        }
        t[i] = c;
        i += 1;
    }
    t
};

#[inline(always)]
fn le32(b: &[u8]) -> u32 {
    u32::from_le_bytes([b[0], b[1], b[2], b[3]])
}

enum CheckHasher {
    None,
    Crc32(Crc32),
    Crc64(u64),
    Sha256(Sha256),
}

impl CheckHasher {
    fn from_id(id: u8) -> Result<Self, IoError> {
        match id {
            0x00 => Ok(Self::None),
            0x01 => Ok(Self::Crc32(Crc32::new())),
            0x04 => Ok(Self::Crc64(!0u64)),
            0x0A => Ok(Self::Sha256(Sha256::new())),
            _ => Err(IoError::Unsupported),
        }
    }

    const fn size(id: u8) -> usize {
        match id {
            0x01 => 4,
            0x04 => 8,
            0x0A => 32,
            _ => 0,
        }
    }

    fn update(&mut self, data: &[u8]) {
        match self {
            Self::None => {}
            Self::Crc32(h) => h.update(data),
            Self::Crc64(c) => {
                for &b in data {
                    *c = CRC64_TABLE[((*c as u8) ^ b) as usize] ^ (*c >> 8);
                }
            }
            Self::Sha256(h) => h.update(data),
        }
    }

    fn verify(self, expected: &[u8]) -> bool {
        match self {
            Self::None => expected.is_empty(),
            Self::Crc32(h) => expected == h.finalize().to_le_bytes(),
            Self::Crc64(c) => expected == (!c).to_le_bytes(),
            Self::Sha256(h) => expected == h.finalize(),
        }
    }
}

struct RangeDec<'a> {
    src: &'a [u8],
    pos: usize,
    range: u32,
    code: u32,
}

impl<'a> RangeDec<'a> {
    fn new(src: &'a [u8]) -> Result<Self, IoError> {
        ok_io(src.len() >= 5 && src[0] == 0)?;
        let code = u32::from_be_bytes([src[1], src[2], src[3], src[4]]);
        Ok(Self {
            src,
            pos: 5,
            range: u32::MAX,
            code,
        })
    }

    #[inline(always)]
    fn norm(&mut self) -> Result<(), IoError> {
        if self.range < (1 << 24) {
            let &b = self.src.get(self.pos).ok_or(IoError::Corrupt)?;
            (self.pos, self.range, self.code) = (
                self.pos + 1,
                self.range << 8,
                (self.code << 8) | u32::from(b),
            );
        }
        Ok(())
    }

    #[inline(always)]
    fn bit(&mut self, prob: &mut u16) -> Result<u32, IoError> {
        let (p, bound) = (u32::from(*prob), (self.range >> 11) * u32::from(*prob));
        let bit = if self.code < bound {
            (self.range, *prob) = (bound, (p + ((2048 - p) >> 5)) as u16);
            0
        } else {
            (self.range, self.code, *prob) =
                (self.range - bound, self.code - bound, (p - (p >> 5)) as u16);
            1
        };
        self.norm()?;
        Ok(bit)
    }

    fn direct(&mut self, count: u32) -> Result<u32, IoError> {
        let mut res = 0u32;
        for _ in 0..count {
            (self.range, res) = (self.range >> 1, res << 1);
            if self.code >= self.range {
                (self.code, res) = (self.code - self.range, res | 1);
            }
            self.norm()?;
        }
        Ok(res)
    }

    fn tree(&mut self, probs: &mut [u16], bits: u32, rev: bool) -> Result<u32, IoError> {
        let (mut m, mut sym) = (1usize, 0u32);
        for i in 0..bits {
            let b = self.bit(&mut probs[m])?;
            (m, sym) = ((m << 1) | b as usize, sym | (b << i));
        }
        Ok(if rev { sym } else { (m - (1 << bits)) as u32 })
    }
}

struct LenDec {
    c: [u16; 2],
    lm: [[[u16; 8]; 16]; 2],
    hi: [u16; 256],
}

impl LenDec {
    const fn new() -> Self {
        Self {
            c: [PROB_INIT; 2],
            lm: [[[PROB_INIT; 8]; 16]; 2],
            hi: [PROB_INIT; 256],
        }
    }

    fn decode(&mut self, rc: &mut RangeDec<'_>, ps: usize) -> Result<usize, IoError> {
        if rc.bit(&mut self.c[0])? == 0 {
            Ok(rc.tree(&mut self.lm[0][ps], 3, false)? as usize)
        } else if rc.bit(&mut self.c[1])? == 0 {
            Ok(8 + rc.tree(&mut self.lm[1][ps], 3, false)? as usize)
        } else {
            Ok(16 + rc.tree(&mut self.hi, 8, false)? as usize)
        }
    }
}

#[derive(Default)]
struct LzmaDict {
    buf: Vec<u8>,
    cap: usize,
    pos: usize,
    full: bool,
    total: usize,
}

impl LzmaDict {
    fn reset(&mut self, cap: usize) {
        self.buf.clear();
        (self.cap, self.pos, self.full, self.total) = (cap, 0, false, 0);
    }

    #[inline(always)]
    fn get(&self, dist: u32) -> Result<u8, IoError> {
        let (d, avail) = (dist as usize, if self.full { self.cap } else { self.pos });
        ok_io(d < avail)?;
        Ok(self.buf[if self.pos > d {
            self.pos - 1 - d
        } else {
            self.cap - 1 - d + self.pos
        }])
    }

    #[inline(always)]
    fn push(&mut self, b: u8, out: &mut Vec<u8>) -> Result<(), IoError> {
        if self.pos == self.buf.len() {
            reserve_io(&mut self.buf, 1)?;
            self.buf.push(b);
        } else {
            self.buf[self.pos] = b;
        }
        self.pos += 1;
        if self.pos == self.cap {
            (self.pos, self.full) = (0, true);
        }
        self.total = self.total.wrapping_add(1);
        out.push(b);
        Ok(())
    }

    fn copy(&mut self, dist: u32, len: usize, out: &mut Vec<u8>) -> Result<(), IoError> {
        ok_io((dist as usize) < if self.full { self.cap } else { self.pos })?;
        if !self.full {
            let grow = len.min(self.cap.saturating_sub(self.buf.len()));
            reserve_io(&mut self.buf, grow)?;
        }
        for _ in 0..len {
            let b = self.get(dist)?;
            self.push(b, out)?;
        }
        Ok(())
    }
}

struct LzmaState {
    props: [u32; 3], // [lc, lp, pb]
    state: usize,
    reps: [u32; 4],
    is_match: [u16; 192],
    is_rep: [[u16; 12]; 4],
    is_rep0_long: [u16; 192],
    pos_slot: [[u16; 64]; 4],
    pos_special: [u16; 115],
    pos_align: [u16; 16],
    lens: [LenDec; 2],
    lit: Vec<u16>,
}

impl Default for LzmaState {
    fn default() -> Self {
        Self {
            props: [0; 3],
            state: 0,
            reps: [0; 4],
            is_match: [PROB_INIT; 192],
            is_rep: [[PROB_INIT; 12]; 4],
            is_rep0_long: [PROB_INIT; 192],
            pos_slot: [[PROB_INIT; 64]; 4],
            pos_special: [PROB_INIT; 115],
            pos_align: [PROB_INIT; 16],
            lens: [LenDec::new(), LenDec::new()],
            lit: Vec::new(),
        }
    }
}

#[inline]
fn decode_lzma_props(prop: u8) -> Result<[u32; 3], IoError> {
    let (lc, rem) = (u32::from(prop % 9), prop / 9);
    let (lp, pb) = (u32::from(rem % 5), u32::from(rem / 5));
    ok_io(prop < 225 && lc + lp <= 4)?;
    Ok([lc, lp, pb])
}

impl LzmaState {
    fn set_props(&mut self, prop: u8) -> Result<(), IoError> {
        let props @ [lc, lp, _] = decode_lzma_props(prop)?;
        self.props = props;
        let n = 0x300usize << (lc + lp);
        self.lit.clear();
        reserve_io(&mut self.lit, n)?;
        self.lit.resize(n, PROB_INIT);
        Ok(())
    }

    fn reset_probs(&mut self) {
        let (props, mut lit) = (self.props, core::mem::take(&mut self.lit));
        lit.fill(PROB_INIT);
        *self = Self {
            props,
            lit,
            ..Self::default()
        };
    }

    fn decode_chunk(
        &mut self,
        comp: &[u8],
        uncomp: usize,
        dict: &mut LzmaDict,
        out: &mut Vec<u8>,
    ) -> Result<(), IoError> {
        let mut rc = RangeDec::new(comp)?;
        reserve_io(out, uncomp)?;
        let [lc, lp, pb] = self.props;
        let (pos_mask, lp_mask, mut rem) = ((1usize << pb) - 1, (1usize << lp) - 1, uncomp);
        while rem > 0 {
            let (ps, sp) = (
                dict.total & pos_mask,
                (self.state << 4) + (dict.total & pos_mask),
            );
            if rc.bit(&mut self.is_match[sp])? == 0 {
                let li = ((dict.total & lp_mask) << lc)
                    + (usize::from(dict.get(0).unwrap_or(0)) >> (8 - lc));
                let probs = &mut self.lit[li * 0x300..(li + 1) * 0x300];
                let (mut sym, mut same) = (1usize, self.state >= 7);
                let mut mb = if same {
                    u32::from(dict.get(self.reps[0])?)
                } else {
                    0
                };
                while sym < 0x100 {
                    let b = if same {
                        let mbit = ((mb >> 7) & 1) as usize;
                        mb <<= 1;
                        let b = rc.bit(&mut probs[((1 + mbit) << 8) + sym])? as usize;
                        same = b == mbit;
                        b
                    } else {
                        rc.bit(&mut probs[sym])? as usize
                    };
                    sym = (sym << 1) | b;
                }
                dict.push((sym - 0x100) as u8, out)?;
                self.state = [0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 4, 5][self.state];
                rem -= 1;
                continue;
            }
            let len = if rc.bit(&mut self.is_rep[0][self.state])? == 0 {
                let len = 2 + self.lens[0].decode(&mut rc, ps)?;
                let slot = rc.tree(&mut self.pos_slot[(len - 2).min(3)], 6, false)?;
                let dist = if slot < 4 {
                    slot
                } else {
                    let (direct, base) = ((slot >> 1) - 1, (2 | (slot & 1)) << ((slot >> 1) - 1));
                    if slot < 14 {
                        base + rc.tree(
                            &mut self.pos_special[(base - slot) as usize..],
                            direct,
                            true,
                        )?
                    } else {
                        base + (rc.direct(direct - 4)? << 4)
                            + rc.tree(&mut self.pos_align, 4, true)?
                    }
                };
                ok_io(dist != u32::MAX)?;
                self.reps = [dist, self.reps[0], self.reps[1], self.reps[2]];
                self.state = if self.state < 7 { 7 } else { 10 };
                len
            } else if rc.bit(&mut self.is_rep[1][self.state])? == 0 {
                if rc.bit(&mut self.is_rep0_long[sp])? == 0 {
                    self.state = if self.state < 7 { 9 } else { 11 };
                    1
                } else {
                    self.state = if self.state < 7 { 8 } else { 11 };
                    2 + self.lens[1].decode(&mut rc, ps)?
                }
            } else {
                let idx = if rc.bit(&mut self.is_rep[2][self.state])? == 0 {
                    1
                } else {
                    2 + usize::from(rc.bit(&mut self.is_rep[3][self.state])? != 0)
                };
                let d = self.reps[idx];
                self.reps.copy_within(0..idx, 1);
                self.reps[0] = d;
                self.state = if self.state < 7 { 8 } else { 11 };
                2 + self.lens[1].decode(&mut rc, ps)?
            };
            ok_io(len <= rem)?;
            dict.copy(self.reps[0], len, out)?;
            rem -= len;
        }
        ok_io(rc.code == 0 && rc.pos == rc.src.len())
    }
}

struct ActiveBlock {
    header_size: u64,
    exp_comp: Option<u64>,
    exp_uncomp: Option<u64>,
    comp_read: u64,
    uncomp_written: u64,
    dict_size: usize,
    need: u8,
    hasher: CheckHasher,
}

#[derive(Default)]
struct XzState {
    sflags: u8, // bit0: in_stream, bit1: saw_stream, bit2: eof
    hdr_flags: [u8; 2],
    records: Vec<(u64, u64)>,
    block: Option<ActiveBlock>,
    dict: LzmaDict,
    lzma: LzmaState,
    comp_buf: Vec<u8>,
    out_buf: Vec<u8>,
    out_pos: usize,
    total_out: u64,
    max_out: Option<u64>,
    max_dict: usize,
    max_blocks: usize,
    err: Option<IoError>,
}

/// Streaming pure-Rust XZ / LZMA2 (`.xz`) reader implementing [`ByteRead`] (`no_std + alloc`,
/// `#![forbid(unsafe_code)]`).
pub struct XzReader<R> {
    reader: R,
    in_buf: [u8; 4096],
    in_pos: usize,
    in_len: usize,
    st: XzState,
}

impl<R> fmt::Debug for XzReader<R> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("XzReader")
            .field("total_out", &self.st.total_out)
            .field("eof", &((self.st.sflags & 4) != 0))
            .finish()
    }
}

impl<R: ByteRead> XzReader<R> {
    /// Wraps `reader` in a streaming [`XzReader`] with [`DEFAULT_XZ_MAX_DICT_BYTES`] (`64 MiB`).
    #[must_use]
    pub fn new(reader: R) -> Self {
        Self {
            reader,
            in_buf: [0u8; 4096],
            in_pos: 0,
            in_len: 0,
            st: XzState {
                max_dict: DEFAULT_XZ_MAX_DICT_BYTES,
                max_blocks: DEFAULT_XZ_MAX_BLOCKS,
                ..XzState::default()
            },
        }
    }

    /// Enforces a hard upper bound on total decompressed bytes yielded across the stream.
    #[inline]
    #[must_use]
    pub const fn with_max_output_bytes(mut self, max_bytes: u64) -> Self {
        self.st.max_out = Some(max_bytes);
        self
    }

    /// Caps the maximum LZMA2 dictionary size accepted in XZ Block Headers.
    #[inline]
    #[must_use]
    pub const fn with_max_dict_bytes(mut self, max_dict: usize) -> Self {
        self.st.max_dict = max_dict;
        self
    }

    /// Caps the maximum number of XZ blocks allowed per stream.
    #[inline]
    #[must_use]
    pub const fn with_max_blocks(mut self, max_blocks: usize) -> Self {
        self.st.max_blocks = max_blocks;
        self
    }

    /// Consumes this reader and returns the underlying byte stream.
    #[inline]
    #[must_use]
    pub fn into_inner(self) -> R {
        self.reader
    }

    fn fill_in_buf(&mut self) -> Result<usize, IoError> {
        if self.in_pos >= self.in_len {
            self.in_pos = 0;
            self.in_len = self.reader.read(&mut self.in_buf)?;
        }
        Ok(self.in_len - self.in_pos)
    }

    fn read_exact_buf(&mut self, mut dst: &mut [u8]) -> Result<(), IoError> {
        while !dst.is_empty() {
            let avail = self.in_len - self.in_pos;
            if avail > 0 {
                let n = avail.min(dst.len());
                dst[..n].copy_from_slice(&self.in_buf[self.in_pos..self.in_pos + n]);
                self.in_pos += n;
                dst = &mut dst[n..];
                continue;
            }
            if dst.len() >= self.in_buf.len() {
                return read_exact_from(&mut self.reader, dst);
            }
            if self.fill_in_buf()? == 0 {
                return Err(IoError::UnexpectedEof);
            }
        }
        Ok(())
    }

    fn read_u8(&mut self) -> Result<u8, IoError> {
        if self.in_pos < self.in_len {
            let b = self.in_buf[self.in_pos];
            self.in_pos += 1;
            return Ok(b);
        }
        if self.fill_in_buf()? == 0 {
            return Err(IoError::UnexpectedEof);
        }
        let b = self.in_buf[self.in_pos];
        self.in_pos += 1;
        Ok(b)
    }

    fn read_u16_be(&mut self) -> Result<u16, IoError> {
        let mut b = [0u8; 2];
        self.read_exact_buf(&mut b)?;
        Ok(u16::from_be_bytes(b))
    }

    fn read_comp_buf(&mut self, len: usize) -> Result<(), IoError> {
        self.st.comp_buf.clear();
        reserve_io(&mut self.st.comp_buf, len)?;
        self.st.comp_buf.resize(len, 0);
        let mut buf = core::mem::take(&mut self.st.comp_buf);
        let res = self.read_exact_buf(&mut buf);
        self.st.comp_buf = buf;
        res
    }

    fn check_budget(&self, add: u64) -> Result<u64, IoError> {
        let next = self
            .st
            .total_out
            .checked_add(add)
            .ok_or(IoError::OutOfMemory)?;
        if self.st.max_out.is_some_and(|m| next > m) {
            return Err(IoError::OutOfMemory);
        }
        Ok(next)
    }

    fn read_vli_crc(&mut self, crc: &mut Crc32) -> Result<(u64, usize), IoError> {
        let (mut val, mut n) = (0u64, 0usize);
        for shift in (0..63).step_by(7) {
            let b = self.read_u8()?;
            crc.update(&[b]);
            (n, val) = (n + 1, val | (u64::from(b & 0x7F) << shift));
            if (b & 0x80) == 0 {
                return Ok((val, n));
            }
        }
        Err(IoError::Corrupt)
    }

    fn start_stream(&mut self) -> Result<bool, IoError> {
        let mut pad = 0u8;
        let saw_stream = (self.st.sflags & 2) != 0;
        let first = loop {
            if self.fill_in_buf()? == 0 {
                self.st.sflags |= 4;
                return (saw_stream && pad == 0)
                    .then_some(false)
                    .ok_or(IoError::Corrupt);
            }
            if saw_stream {
                let slice = &self.in_buf[self.in_pos..self.in_len];
                if let Some(rel) = slice.iter().position(|&b| b != 0) {
                    pad = (pad.wrapping_add((rel & 3) as u8)) & 3;
                    let b = slice[rel];
                    self.in_pos += rel + 1;
                    break b;
                }
                pad = (pad.wrapping_add((slice.len() & 3) as u8)) & 3;
                self.in_pos = self.in_len;
            } else {
                let b = self.in_buf[self.in_pos];
                self.in_pos += 1;
                break b;
            }
        };
        let mut hdr = [first, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        self.read_exact_buf(&mut hdr[1..])?;
        ok_io(
            pad == 0
                && hdr[..6] == XZ_MAGIC
                && hdr[6] == 0
                && (hdr[7] & 0xF0) == 0
                && le32(&hdr[8..12]) == crc32_ieee(&hdr[6..8]),
        )?;
        let _ = CheckHasher::from_id(hdr[7] & 0x0F)?;
        self.st.records.clear();
        (self.st.hdr_flags, self.st.sflags) = ([hdr[6], hdr[7]], self.st.sflags | 3);
        Ok(true)
    }

    fn start_block_or_finish(&mut self) -> Result<(), IoError> {
        let ind = self.read_u8()?;
        if ind == 0 {
            return self.finish_stream();
        }
        if self.st.records.len() >= self.st.max_blocks {
            return Err(IoError::OutOfMemory);
        }
        let hsz = (usize::from(ind) + 1) * 4;
        let mut hdr_buf = [0u8; 1024];
        let hdr = &mut hdr_buf[..hsz];
        hdr[0] = ind;
        self.read_exact_buf(&mut hdr[1..])?;
        ok_io(le32(&hdr[hsz - 4..]) == crc32_ieee(&hdr[..hsz - 4]))?;
        let (body, mut pos) = (&hdr[1..hsz - 4], 1usize);
        let flags = body[0];
        ok_io((flags & 0x3C) == 0)?;
        let exp_comp = ((flags & 0x40) != 0)
            .then(|| parse_vli(body, &mut pos))
            .transpose()?;
        ok_io(exp_comp.is_none_or(|c| c >= 1))?;
        let exp_uncomp = ((flags & 0x80) != 0)
            .then(|| parse_vli(body, &mut pos))
            .transpose()?;
        if (flags & 0x03) != 0 {
            return Err(IoError::Unsupported);
        }
        let (fid, plen) = (parse_vli(body, &mut pos)?, parse_vli(body, &mut pos)?);
        if fid != 0x21 {
            return Err(IoError::Unsupported);
        }
        let &dp = body.get(pos).ok_or(IoError::Corrupt)?;
        ok_io(plen == 1 && dp <= 40 && body[pos + 1..].iter().all(|&b| b == 0))?;
        ok_io(exp_uncomp.is_none_or(|u| u == 0 || exp_comp.is_none_or(|c| c >= 5)))?;
        let dict_u64 = if dp == 40 {
            u64::from(u32::MAX)
        } else {
            u64::from(2 | (dp & 1)) << (u32::from(dp >> 1) + 11)
        };
        if dict_u64 > self.st.max_dict as u64 {
            return Err(IoError::OutOfMemory);
        }
        if let Some(u) = exp_uncomp {
            let _ = self.check_budget(u)?;
        }
        self.st.block = Some(ActiveBlock {
            header_size: hsz as u64,
            exp_comp,
            exp_uncomp,
            comp_read: 0,
            uncomp_written: 0,
            dict_size: dict_u64 as usize,
            need: 7,
            hasher: CheckHasher::from_id(self.st.hdr_flags[1] & 0x0F)?,
        });
        Ok(())
    }

    fn finish_stream(&mut self) -> Result<(), IoError> {
        self.st.sflags &= !1;
        let (mut crc, mut len) = (Crc32::new(), 1usize);
        crc.update(&[0u8]);
        let (n_rec, nb) = self.read_vli_crc(&mut crc)?;
        len += nb;
        ok_io(n_rec == self.st.records.len() as u64)?;
        for i in 0..self.st.records.len() {
            let ((up, b1), (uc, b2)) = (self.read_vli_crc(&mut crc)?, self.read_vli_crc(&mut crc)?);
            len += b1 + b2;
            ok_io((up, uc) == self.st.records[i])?;
        }
        let (pad_len, mut pad) = ((4 - (len % 4)) % 4, [0u8; 3]);
        self.read_exact_buf(&mut pad[..pad_len])?;
        crc.update(&pad[..pad_len]);
        let (mut idx_crc, mut ftr) = ([0u8; 4], [0u8; 12]);
        self.read_exact_buf(&mut idx_crc)?;
        self.read_exact_buf(&mut ftr)?;
        let bsz = (u64::from(le32(&ftr[4..8])) + 1) * 4;
        ok_io(
            pad[..pad_len].iter().all(|&b| b == 0)
                && le32(&idx_crc) == crc.finalize()
                && le32(&ftr[0..4]) == crc32_ieee(&ftr[4..10])
                && bsz == (len + pad_len + 4) as u64
                && ftr[8..10] == self.st.hdr_flags
                && &ftr[10..12] == b"YZ",
        )
    }

    fn check_block_chunk_limits(&self, comp_add: u64, ulen: u64) -> Result<(u64, u64), IoError> {
        let blk = self.st.block.as_ref().ok_or(IoError::Corrupt)?;
        let new_comp = blk
            .comp_read
            .checked_add(comp_add)
            .ok_or(IoError::Corrupt)?;
        let new_uncomp = blk
            .uncomp_written
            .checked_add(ulen)
            .ok_or(IoError::Corrupt)?;
        ok_io(
            blk.exp_comp.is_none_or(|c| new_comp < c)
                && blk.exp_uncomp.is_none_or(|u| new_uncomp <= u),
        )?;
        Ok((new_comp, new_uncomp))
    }

    fn decode_chunk(&mut self) -> Result<(), IoError> {
        let ctrl = self.read_u8()?;
        if ctrl == 0 {
            let mut blk = self.st.block.take().ok_or(IoError::Corrupt)?;
            blk.comp_read = blk.comp_read.checked_add(1).ok_or(IoError::Corrupt)?;
            let (pad_len, mut pad) = (((4 - (blk.comp_read % 4)) % 4) as usize, [0u8; 3]);
            self.read_exact_buf(&mut pad[..pad_len])?;
            let (csz, mut chk) = (CheckHasher::size(self.st.hdr_flags[1] & 0x0F), [0u8; 32]);
            self.read_exact_buf(&mut chk[..csz])?;
            ok_io(
                blk.exp_comp.is_none_or(|c| c == blk.comp_read)
                    && blk.exp_uncomp.is_none_or(|u| u == blk.uncomp_written)
                    && pad[..pad_len].iter().all(|&b| b == 0)
                    && blk.hasher.verify(&chk[..csz]),
            )?;
            let up = blk
                .comp_read
                .checked_add(csz as u64)
                .and_then(|v| blk.header_size.checked_add(v))
                .ok_or(IoError::Corrupt)?;
            reserve_io(&mut self.st.records, 1)?;
            self.st.records.push((up, blk.uncomp_written));
            return Ok(());
        }

        self.st.out_buf.clear();
        self.st.out_pos = 0;
        let (new_comp, new_uncomp, next) = if ctrl == 1 || ctrl == 2 {
            let ulen = usize::from(self.read_u16_be()?) + 1;
            let (new_comp, new_uncomp) =
                self.check_block_chunk_limits(3 + ulen as u64, ulen as u64)?;
            if ctrl == 2 {
                ok_io((self.st.block.as_ref().ok_or(IoError::Corrupt)?.need & 1) == 0)?;
            }
            let next = self.check_budget(ulen as u64)?;
            self.read_comp_buf(ulen)?;
            let blk = self.st.block.as_mut().ok_or(IoError::Corrupt)?;
            if ctrl == 1 {
                self.st.dict.reset(blk.dict_size);
                blk.need = (blk.need & !1) | 2;
            }
            reserve_io(&mut self.st.out_buf, ulen)?;
            for &b in &self.st.comp_buf {
                self.st.dict.push(b, &mut self.st.out_buf)?;
            }
            (new_comp, new_uncomp, next)
        } else {
            ok_io(ctrl >= 0x80)?;
            let mode = (ctrl >> 5) & 3;
            let ulen = (usize::from(ctrl & 0x1F) << 16) + usize::from(self.read_u16_be()?) + 1;
            let clen = usize::from(self.read_u16_be()?) + 1;
            let prop = (mode >= 2).then(|| self.read_u8()).transpose()?;
            let comp_add = 5 + u64::from(mode >= 2) + clen as u64;
            let (new_comp, new_uncomp) = self.check_block_chunk_limits(comp_add, ulen as u64)?;
            let need = self.st.block.as_ref().ok_or(IoError::Corrupt)?.need;
            ok_io(
                clen >= 5
                    && (mode == 3 || (need & 1) == 0)
                    && (mode >= 2 || (need & 4) == 0)
                    && (mode >= 1 || (need & 2) == 0)
                    && prop.is_none_or(|p| decode_lzma_props(p).is_ok()),
            )?;
            let next = self.check_budget(ulen as u64)?;
            self.read_comp_buf(clen)?;
            let blk = self.st.block.as_mut().ok_or(IoError::Corrupt)?;
            if mode == 3 {
                self.st.dict.reset(blk.dict_size);
                blk.need &= !1;
            }
            if let Some(p) = prop {
                self.st.lzma.set_props(p)?;
                blk.need &= !4;
            }
            if mode >= 1 {
                self.st.lzma.reset_probs();
                blk.need &= !2;
            }
            self.st.lzma.decode_chunk(
                &self.st.comp_buf,
                ulen,
                &mut self.st.dict,
                &mut self.st.out_buf,
            )?;
            (new_comp, new_uncomp, next)
        };
        let blk = self.st.block.as_mut().ok_or(IoError::Corrupt)?;
        (blk.comp_read, blk.uncomp_written, self.st.total_out) = (new_comp, new_uncomp, next);
        blk.hasher.update(&self.st.out_buf);
        Ok(())
    }
}

fn parse_vli(buf: &[u8], pos: &mut usize) -> Result<u64, IoError> {
    let mut val = 0u64;
    for shift in (0..63).step_by(7) {
        let &b = buf.get(*pos).ok_or(IoError::Corrupt)?;
        *pos += 1;
        val |= u64::from(b & 0x7F) << shift;
        if (b & 0x80) == 0 {
            return Ok(val);
        }
    }
    Err(IoError::Corrupt)
}

impl<R: ByteRead> XzReader<R> {
    fn read_inner(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        loop {
            if self.st.out_pos < self.st.out_buf.len() {
                let n = buf.len().min(self.st.out_buf.len() - self.st.out_pos);
                buf[..n].copy_from_slice(&self.st.out_buf[self.st.out_pos..self.st.out_pos + n]);
                self.st.out_pos += n;
                return Ok(n);
            }
            if (self.st.sflags & 4) != 0 {
                return Ok(0);
            }
            if self.st.block.is_some() {
                self.decode_chunk()?;
            } else if (self.st.sflags & 1) != 0 {
                self.start_block_or_finish()?;
            } else if !self.start_stream()? {
                return Ok(0);
            }
        }
    }
}

impl<R: ByteRead> ByteRead for XzReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        if let Some(e) = self.st.err {
            return Err(e);
        }
        if buf.is_empty() {
            return Ok(0);
        }
        match self.read_inner(buf) {
            Ok(n) => Ok(n),
            Err(e) => {
                self.st.err = Some(e);
                self.st.out_buf.clear();
                self.st.out_pos = 0;
                self.st.block = None;
                Err(e)
            }
        }
    }
}

/// Decompresses a complete XZ (`.xz`) stream (including concatenated streams) into `out`,
/// enforcing `max_bytes` and [`DEFAULT_XZ_MAX_DICT_BYTES`] (`64 MiB`).
pub fn decompress_xz(src: &[u8], out: &mut Vec<u8>, max_bytes: usize) -> Result<(), CompressError> {
    decompress_xz_with_limits(src, out, max_bytes, DEFAULT_XZ_MAX_DICT_BYTES)
}

/// Decompresses a complete XZ (`.xz`) stream into `out` with explicit `max_bytes` and
/// `max_dict` limits.
pub fn decompress_xz_with_limits(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
    max_dict: usize,
) -> Result<(), CompressError> {
    drain_reader_to_vec(
        XzReader::new(src)
            .with_max_output_bytes(max_bytes as u64)
            .with_max_dict_bytes(max_dict),
        out,
        "invalid XZ stream",
        "unsupported XZ filter chain or check type",
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const XZ_EMPTY_CRC64: &[u8] = &[
        253, 55, 122, 88, 90, 0, 0, 4, 230, 214, 180, 70, 0, 0, 0, 0, 28, 223, 68, 33, 31, 182,
        243, 125, 1, 0, 0, 0, 0, 4, 89, 90,
    ];
    const XZ_HELLO_CRC64: &[u8] = &[
        253, 55, 122, 88, 90, 0, 0, 4, 230, 214, 180, 70, 4, 192, 21, 17, 33, 1, 22, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 178, 24, 220, 95, 1, 0, 16, 104, 101, 108, 108, 111, 44, 32, 120, 122, 32, 119,
        111, 114, 108, 100, 33, 10, 0, 0, 0, 0, 131, 147, 95, 90, 157, 165, 172, 246, 0, 1, 49, 17,
        107, 146, 107, 140, 31, 182, 243, 125, 1, 0, 0, 0, 0, 4, 89, 90,
    ];
    const XZ_HELLO_CRC32: &[u8] = &[
        253, 55, 122, 88, 90, 0, 0, 1, 105, 34, 222, 54, 4, 192, 17, 13, 33, 1, 22, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 136, 136, 205, 104, 1, 0, 12, 104, 101, 108, 108, 111, 44, 32, 99, 114, 99, 51,
        50, 33, 0, 0, 0, 0, 8, 61, 11, 59, 0, 1, 41, 13, 125, 86, 113, 26, 144, 66, 153, 13, 1, 0,
        0, 0, 0, 1, 89, 90,
    ];
    const XZ_HELLO_SHA256: &[u8] = &[
        253, 55, 122, 88, 90, 0, 0, 10, 225, 251, 12, 161, 4, 192, 18, 14, 33, 1, 22, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 157, 193, 102, 169, 1, 0, 13, 104, 101, 108, 108, 111, 44, 32, 115, 104, 97,
        50, 53, 54, 33, 0, 0, 0, 58, 83, 96, 229, 136, 130, 223, 65, 138, 198, 140, 185, 181, 49,
        190, 77, 53, 179, 180, 129, 204, 22, 67, 118, 217, 195, 170, 249, 12, 157, 88, 73, 0, 1,
        70, 14, 175, 112, 29, 97, 24, 155, 75, 154, 1, 0, 0, 0, 0, 10, 89, 90,
    ];
    const XZ_HELLO_NONE: &[u8] = &[
        253, 55, 122, 88, 90, 0, 0, 0, 255, 18, 217, 65, 4, 192, 16, 12, 33, 1, 22, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 123, 176, 84, 40, 1, 0, 11, 104, 101, 108, 108, 111, 44, 32, 110, 111, 110,
        101, 33, 0, 0, 1, 36, 12, 166, 24, 216, 216, 6, 114, 158, 122, 1, 0, 0, 0, 0, 0, 89, 90,
    ];
    const XZ_REPEAT: &[u8] = &[
        253, 55, 122, 88, 90, 0, 0, 4, 230, 214, 180, 70, 3, 192, 41, 172, 10, 33, 1, 12, 0, 0, 0,
        0, 73, 113, 156, 234, 224, 5, 43, 0, 33, 93, 0, 48, 152, 136, 152, 62, 203, 224, 80, 175,
        111, 101, 181, 163, 155, 156, 145, 243, 238, 67, 80, 40, 118, 161, 202, 77, 168, 28, 176,
        207, 163, 96, 0, 0, 0, 0, 0, 0, 202, 42, 198, 133, 18, 1, 102, 91, 0, 1, 65, 172, 10, 0, 0,
        0, 231, 159, 59, 221, 177, 196, 103, 251, 2, 0, 0, 0, 0, 4, 89, 90,
    ];

    #[test]
    fn xz_crc64_standard_vector() {
        let mut h = CheckHasher::from_id(0x04).unwrap();
        h.update(b"123456789");
        assert!(h.verify(&0x995D_C9BB_DF19_39FAu64.to_le_bytes()));
    }

    #[test]
    fn xz_embedded_vectors_all_checks_and_concatenation() {
        let mut out = Vec::new();
        decompress_xz(XZ_EMPTY_CRC64, &mut out, 1024).unwrap();
        assert!(out.is_empty());

        decompress_xz(XZ_HELLO_CRC64, &mut out, 1024).unwrap();
        assert_eq!(out, b"hello, xz world!\n");

        decompress_xz(XZ_HELLO_CRC32, &mut out, 1024).unwrap();
        assert_eq!(out, b"hello, crc32!");

        decompress_xz(XZ_HELLO_SHA256, &mut out, 1024).unwrap();
        assert_eq!(out, b"hello, sha256!");

        decompress_xz(XZ_HELLO_NONE, &mut out, 1024).unwrap();
        assert_eq!(out, b"hello, none!");

        decompress_xz(XZ_REPEAT, &mut out, 4096).unwrap();
        let mut exp_rep = Vec::new();
        for _ in 0..64 {
            exp_rep.extend_from_slice(b"abcdef0123456789");
        }
        exp_rep.resize(exp_rep.len() + 300, b'Z');
        assert_eq!(out, exp_rep);

        let mut multi = Vec::new();
        multi.extend_from_slice(XZ_HELLO_CRC64);
        multi.extend_from_slice(&[0u8; 4]);
        multi.extend_from_slice(XZ_EMPTY_CRC64);
        multi.extend_from_slice(XZ_HELLO_SHA256);
        multi.extend_from_slice(&[0u8; 8]);
        decompress_xz(&multi, &mut out, 4096).unwrap();
        assert_eq!(out, b"hello, xz world!\nhello, sha256!");

        let mut r = XzReader::new(multi.as_slice());
        let (mut streamed, mut tmp) = (Vec::new(), [0u8; 5]);
        loop {
            let n = r.read(&mut tmp).unwrap();
            if n == 0 {
                break;
            }
            streamed.extend_from_slice(&tmp[..n]);
        }
        assert_eq!(streamed, b"hello, xz world!\nhello, sha256!");
    }

    #[test]
    fn xz_errors_corrupt_check_truncated_and_limits() {
        let mut out = Vec::new();
        assert!(matches!(
            decompress_xz(b"", &mut out, 1024),
            Err(CompressError::Corrupt(_))
        ));
        for cut in 0..XZ_REPEAT.len() {
            assert!(
                decompress_xz(&XZ_REPEAT[..cut], &mut out, 4096).is_err(),
                "cut={cut}"
            );
        }
        let mut bad_crc64 = XZ_HELLO_CRC64.to_vec();
        bad_crc64[56] ^= 0x01;
        assert!(matches!(
            decompress_xz(&bad_crc64, &mut out, 1024),
            Err(CompressError::Corrupt(_))
        ));
        let mut bad_sha = XZ_HELLO_SHA256.to_vec();
        bad_sha[60] ^= 0x80;
        assert!(matches!(
            decompress_xz(&bad_sha, &mut out, 1024),
            Err(CompressError::Corrupt(_))
        ));
        let mut bad_pad = XZ_EMPTY_CRC64.to_vec();
        bad_pad.extend_from_slice(&[0u8; 2]);
        assert!(matches!(
            decompress_xz(&bad_pad, &mut out, 1024),
            Err(CompressError::Corrupt(_))
        ));
        assert_eq!(
            decompress_xz(XZ_REPEAT, &mut out, 100),
            Err(CompressError::OutOfMemory)
        );
        assert_eq!(
            decompress_xz_with_limits(XZ_HELLO_CRC64, &mut out, 1024, 64 * 1024),
            Err(CompressError::OutOfMemory)
        );
    }

    #[test]
    fn xz_max_blocks_cap_and_sticky_fault_state() {
        let mut s = Vec::new();
        // Stream header: check=None (0x00)
        s.extend_from_slice(&XZ_MAGIC);
        s.extend_from_slice(&[0x00, 0x00]);
        s.extend_from_slice(&crc32_ieee(&[0x00, 0x00]).to_le_bytes());
        // 5 minimal empty blocks (ind=2 => hdr=12 bytes, payload=[0x00, 0x00, 0x00, 0x00], check=0 bytes)
        for _ in 0..5 {
            let mut bh = [0x02, 0x00, 0x21, 0x01, 0x00, 0x00, 0x00, 0x00, 0, 0, 0, 0];
            let crc = crc32_ieee(&bh[..8]).to_le_bytes();
            bh[8..12].copy_from_slice(&crc);
            s.extend_from_slice(&bh);
            s.extend_from_slice(&[0x00, 0x00, 0x00, 0x00]);
        }
        // Reject block N + 1 before parsing its header, allocating a dict, or yielding bytes.
        let mut r = XzReader::new(s.as_slice()).with_max_blocks(3);
        let mut buf = [0u8; 64];
        assert_eq!(r.read(&mut buf), Err(IoError::OutOfMemory));
        assert_eq!(r.read(&mut buf), Err(IoError::OutOfMemory));
        assert_eq!(r.read(&mut []), Err(IoError::OutOfMemory));

        // with_max_blocks(0) rejects even the first block before reading its header/dict/output,
        // while a complete 0-block stream (ind == 0 immediately) succeeds.
        let mut r0 = XzReader::new(XZ_HELLO_CRC64).with_max_blocks(0);
        assert_eq!(r0.read(&mut buf), Err(IoError::OutOfMemory));
        assert_eq!(r0.read(&mut buf), Err(IoError::OutOfMemory));
        assert_eq!(r0.read(&mut []), Err(IoError::OutOfMemory));
        let mut r0_empty = XzReader::new(XZ_EMPTY_CRC64).with_max_blocks(0);
        assert_eq!(r0_empty.read(&mut buf), Ok(0));

        // Complete 2-block stream with Index + Stream Footer:
        // with_max_blocks(1) yields block 1 and rejects block 2 before yielding its bytes;
        // with_max_blocks(2) succeeds through Index/Footer when ind == 0 arrives at records.len() == 2.
        let mut two = Vec::new();
        two.extend_from_slice(&XZ_MAGIC);
        two.extend_from_slice(&[0x00, 0x00]);
        two.extend_from_slice(&crc32_ieee(&[0x00, 0x00]).to_le_bytes());
        for payload in [b"blk1", b"blk2"] {
            let mut bh = [0x02, 0x00, 0x21, 0x01, 0x00, 0x00, 0x00, 0x00, 0, 0, 0, 0];
            let crc = crc32_ieee(&bh[..8]).to_le_bytes();
            bh[8..12].copy_from_slice(&crc);
            two.extend_from_slice(&bh);
            // Uncompressed LZMA2 chunk with dict reset (ctrl=0x01), len-1=3, payload, end (0x00); comp_read=8 (aligned).
            two.extend_from_slice(&[0x01, 0x00, 0x03]);
            two.extend_from_slice(payload);
            two.push(0x00);
        }
        // Index: ind=0x00, 2 records of (unpadded=12+8=20, uncomp=4), 2-byte zero pad, CRC32 (12 bytes total).
        let idx_body = [0x00u8, 0x02, 20, 4, 20, 4, 0x00, 0x00];
        two.extend_from_slice(&idx_body);
        two.extend_from_slice(&crc32_ieee(&idx_body).to_le_bytes());
        // Stream Footer: CRC32, backward_size = (12 / 4) - 1 = 2, flags = [0, 0], magic = "YZ".
        let ftr_body = [2u8, 0, 0, 0, 0x00, 0x00];
        two.extend_from_slice(&crc32_ieee(&ftr_body).to_le_bytes());
        two.extend_from_slice(&ftr_body);
        two.extend_from_slice(b"YZ");

        let mut r1 = XzReader::new(two.as_slice()).with_max_blocks(1);
        assert_eq!(r1.read(&mut buf), Ok(4));
        assert_eq!(&buf[..4], b"blk1");
        assert_eq!(r1.read(&mut buf), Err(IoError::OutOfMemory));
        assert_eq!(r1.read(&mut buf), Err(IoError::OutOfMemory));
        assert_eq!(r1.read(&mut []), Err(IoError::OutOfMemory));

        let mut r2_exact = XzReader::new(two.as_slice()).with_max_blocks(2);
        let mut all_two = Vec::new();
        loop {
            let n = r2_exact.read(&mut buf).unwrap();
            if n == 0 {
                break;
            }
            all_two.extend_from_slice(&buf[..n]);
        }
        assert_eq!(all_two, b"blk1blk2");

        // Sticky fault after corrupt CRC-64
        let mut bad_crc64 = XZ_HELLO_CRC64.to_vec();
        bad_crc64[56] ^= 0x01;
        let mut r2 = XzReader::new(bad_crc64.as_slice());
        assert_eq!(r2.read(&mut buf), Ok(17));
        assert_eq!(r2.read(&mut buf), Err(IoError::Corrupt));
        assert_eq!(r2.read(&mut buf), Err(IoError::Corrupt));
        assert_eq!(r2.read(&mut []), Err(IoError::Corrupt));
    }

    #[test]
    fn xz_block_header_validity_checked_before_uncomp_budget() {
        let make_block_hdr_stream = |flags: u8, sizes: &[u8], filter: &[u8]| -> Vec<u8> {
            let mut s = Vec::new();
            s.extend_from_slice(&XZ_MAGIC);
            s.extend_from_slice(&[0x00, 0x00]); // Check = None
            s.extend_from_slice(&crc32_ieee(&[0x00, 0x00]).to_le_bytes());
            let mut body = alloc::vec![flags];
            body.extend_from_slice(sizes);
            body.extend_from_slice(filter);
            while (body.len() + 5) % 4 != 0 {
                body.push(0x00);
            }
            let ind = ((body.len() + 5) / 4 - 1) as u8;
            let mut bh = alloc::vec![ind];
            bh.extend_from_slice(&body);
            bh.extend_from_slice(&crc32_ieee(&bh).to_le_bytes());
            s.extend_from_slice(&bh);
            s
        };

        let mut buf = [0u8; 64];
        // VLI encoding of 1000 = 0x3E8 -> [0xE8, 0x07] (> max_output_bytes = 500).
        // 1. exp_comp = 0 with exp_uncomp = 1000 returns Corrupt (not OutOfMemory).
        let zero_comp = make_block_hdr_stream(0xC0, &[0x00, 0xE8, 0x07], &[0x21, 0x01, 0x00]);
        let mut r = XzReader::new(zero_comp.as_slice()).with_max_output_bytes(500);
        assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));
        assert_eq!(r.read(&mut []), Err(IoError::Corrupt));

        // 1b. exp_comp = 0 with unsupported filter ID 0x04 returns Corrupt (not Unsupported).
        let zero_comp_unsup = make_block_hdr_stream(0xC0, &[0x00, 0xE8, 0x07], &[0x04, 0x00]);
        let mut r = XzReader::new(zero_comp_unsup.as_slice()).with_max_output_bytes(500);
        assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));
        assert_eq!(r.read(&mut []), Err(IoError::Corrupt));

        // 2. Invalid dict property dp = 41 with exp_uncomp = 1000 returns Corrupt (not OutOfMemory).
        let bad_dp = make_block_hdr_stream(0x80, &[0xE8, 0x07], &[0x21, 0x01, 41]);
        let mut r = XzReader::new(bad_dp.as_slice()).with_max_output_bytes(500);
        assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));
        assert_eq!(r.read(&mut []), Err(IoError::Corrupt));

        // 3. Unsupported filter ID 0x04 with exp_uncomp = 1000 returns Unsupported (not OutOfMemory).
        let unsup_fid = make_block_hdr_stream(0x80, &[0xE8, 0x07], &[0x04, 0x00]);
        let mut r = XzReader::new(unsup_fid.as_slice()).with_max_output_bytes(500);
        assert_eq!(r.read(&mut buf), Err(IoError::Unsupported));
        assert_eq!(r.read(&mut []), Err(IoError::Unsupported));

        // 4. Valid block header with exp_uncomp = 1000 > max_output_bytes = 500 returns OutOfMemory.
        let valid_over = make_block_hdr_stream(0x80, &[0xE8, 0x07], &[0x21, 0x01, 0x00]);
        let mut r = XzReader::new(valid_over.as_slice()).with_max_output_bytes(500);
        assert_eq!(r.read(&mut buf), Err(IoError::OutOfMemory));
        assert_eq!(r.read(&mut []), Err(IoError::OutOfMemory));

        // 5. Non-empty LZMA2 block with exp_comp < 5 (1 or 4) and exp_uncomp = 1000 returns
        //    Corrupt (not OutOfMemory), while exp_comp = 5 reaches budget check (OutOfMemory).
        for small_comp in [1u8, 4u8] {
            let imposs_comp =
                make_block_hdr_stream(0xC0, &[small_comp, 0xE8, 0x07], &[0x21, 0x01, 0x00]);
            let mut r = XzReader::new(imposs_comp.as_slice()).with_max_output_bytes(500);
            assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));
            assert_eq!(r.read(&mut []), Err(IoError::Corrupt));
        }
        let min_valid_comp = make_block_hdr_stream(0xC0, &[5, 0xE8, 0x07], &[0x21, 0x01, 0x00]);
        let mut r = XzReader::new(min_valid_comp.as_slice()).with_max_output_bytes(500);
        assert_eq!(r.read(&mut buf), Err(IoError::OutOfMemory));
        assert_eq!(r.read(&mut []), Err(IoError::OutOfMemory));

        // 6. Empty LZMA2 block with exp_comp = 1, exp_uncomp = 0 (just the 0x00 end-of-payload
        //    marker) is still accepted as valid empty output.
        let mut empty_blk = make_block_hdr_stream(0xC0, &[0x01, 0x00], &[0x21, 0x01, 0x00]);
        let hdr_len = empty_blk.len() - 12;
        empty_blk.extend_from_slice(&[0x00, 0x00, 0x00, 0x00]); // 0x00 marker + 3B block padding
        // Index: indicator=0, n_records=1, unpadded_size=(hdr_len + 1), uncomp_size=0, 0B pad, CRC32.
        let unpadded = (hdr_len + 1) as u8;
        let idx_body = [0x00, 0x01, unpadded, 0x00];
        empty_blk.extend_from_slice(&idx_body);
        empty_blk.extend_from_slice(&crc32_ieee(&idx_body).to_le_bytes());
        // Stream footer: CRC32(bsize=1 [8B index], flags=[0,0]) + bsize + flags + "YZ".
        let ftr_body = [0x01, 0x00, 0x00, 0x00, 0x00, 0x00];
        empty_blk.extend_from_slice(&crc32_ieee(&ftr_body).to_le_bytes());
        empty_blk.extend_from_slice(&ftr_body);
        empty_blk.extend_from_slice(b"YZ");
        let mut r = XzReader::new(empty_blk.as_slice()).with_max_output_bytes(500);
        assert_eq!(r.read(&mut buf), Ok(0));
    }

    #[test]
    fn xz_check_block_chunk_limits_rejects_before_end_marker() {
        let make_stream = |flags: u8, sizes: &[u8], chunk: &[u8]| -> Vec<u8> {
            let mut s = Vec::new();
            s.extend_from_slice(&XZ_MAGIC);
            s.extend_from_slice(&[0x00, 0x00]);
            s.extend_from_slice(&crc32_ieee(&[0x00, 0x00]).to_le_bytes());
            let mut body = alloc::vec![flags];
            body.extend_from_slice(sizes);
            body.extend_from_slice(&[0x21, 0x01, 0x00]); // LZMA2, 1-byte prop, 4 KiB dict
            while (body.len() + 5) % 4 != 0 {
                body.push(0x00);
            }
            let ind = ((body.len() + 5) / 4 - 1) as u8;
            let mut bh = alloc::vec![ind];
            bh.extend_from_slice(&body);
            let crc = crc32_ieee(&bh).to_le_bytes();
            bh.extend_from_slice(&crc);
            s.extend_from_slice(&bh);
            s.extend_from_slice(chunk); // intentionally omits 0x00 end-of-payload marker
            s
        };

        let mut buf = [0u8; 64];
        let cases: &[(u8, &[u8], &[u8])] = &[
            // Uncompressed chunk: comp_add = 3 + 4 = 7, ulen = 4; exp_comp = 6 or 7 (must leave 1B for 0x00 end marker).
            (0x40, &[6], &[0x01, 0x00, 0x03]),
            (0x40, &[7], &[0x01, 0x00, 0x03]),
            // Uncompressed chunk: comp_add = 7, ulen = 4; exp_uncomp = 3.
            (0x80, &[3], &[0x01, 0x00, 0x03]),
            // LZMA2 range-coded chunk (mode=3, props=0x5D): comp_add = 5 + 1 + 5 = 11, ulen = 4; exp_comp = 10 or 11.
            (0x40, &[10], &[0xE0, 0x00, 0x03, 0x00, 0x04, 0x5D]),
            (0x40, &[11], &[0xE0, 0x00, 0x03, 0x00, 0x04, 0x5D]),
            // LZMA2 range-coded chunk: comp_add = 11, ulen = 4; exp_uncomp = 3.
            (0x80, &[3], &[0xE0, 0x00, 0x03, 0x00, 0x04, 0x5D]),
        ];
        for &(flags, sizes, chunk) in cases {
            let stream = make_stream(flags, sizes, chunk);
            let mut r = XzReader::new(stream.as_slice());
            assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));
            assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));
        }
    }

    #[test]
    fn xz_chunk_header_validated_before_budget_and_read() {
        let make_stream = |chunks: &[u8]| -> Vec<u8> {
            let mut s = Vec::new();
            s.extend_from_slice(&XZ_MAGIC);
            s.extend_from_slice(&[0x00, 0x00]); // Check = None
            s.extend_from_slice(&crc32_ieee(&[0x00, 0x00]).to_le_bytes());
            let mut bh = [0x02, 0x00, 0x21, 0x01, 0x00, 0x00, 0x00, 0x00, 0, 0, 0, 0];
            let crc = crc32_ieee(&bh[..8]).to_le_bytes();
            bh[8..12].copy_from_slice(&crc);
            s.extend_from_slice(&bh);
            s.extend_from_slice(chunks);
            s
        };

        let mut buf = [0u8; 64];
        // All corrupt chunk headers declare ulen = 100 (> max_output_bytes = 10) and must
        // return Corrupt before check_budget or read_comp_buf (never OutOfMemory).
        let corrupt_cases: &[(&str, &[u8])] = &[
            // 1. Uncompressed chunk without prior dictionary reset (ctrl = 2, need & 1 != 0).
            ("ctrl=2 without dict reset", &[0x02, 0x00, 99]),
            // 2. LZMA chunk with invalid property byte (prop = 0xFF >= 225, and prop = 13 => lc+lp=5 > 4).
            ("prop=0xFF", &[0xE0, 0x00, 99, 0x00, 0x04, 0xFF]),
            ("prop lc+lp>4", &[0xE0, 0x00, 99, 0x00, 0x04, 13]),
            // 3. LZMA chunks missing required resets (mode = 0/1/2 on fresh block).
            ("mode=0 missing reset", &[0x80, 0x00, 99, 0x00, 0x04]),
            ("mode=1 missing reset", &[0xA0, 0x00, 99, 0x00, 0x04]),
            (
                "mode=2 missing dict reset",
                &[0xC0, 0x00, 99, 0x00, 0x04, 0x5D],
            ),
            // 4. LZMA chunk with clen < 5 (clen = 1 and clen = 4).
            ("clen=1 < 5", &[0xE0, 0x00, 99, 0x00, 0x00, 0x5D]),
            ("clen=4 < 5", &[0xE0, 0x00, 99, 0x00, 0x03, 0x5D]),
        ];
        for &(label, chunk) in corrupt_cases {
            let stream = make_stream(chunk);
            let mut r = XzReader::new(stream.as_slice()).with_max_output_bytes(10);
            assert_eq!(r.read(&mut buf), Err(IoError::Corrupt), "{label}");
            assert_eq!(r.st.comp_buf.capacity(), 0, "{label} allocated comp_buf");
            assert_eq!(r.read(&mut []), Err(IoError::Corrupt), "{label} sticky");
        }

        // After an uncompressed dict-reset chunk (ctrl = 1, 2 bytes), mode = 0 still lacks
        // props/probs reset and must return Corrupt before check_budget(100) under max_output_bytes(10).
        let after_dict_reset =
            make_stream(&[0x01, 0x00, 0x01, b'o', b'k', 0x80, 0x00, 99, 0x00, 0x04]);
        let mut r = XzReader::new(after_dict_reset.as_slice()).with_max_output_bytes(10);
        assert_eq!(r.read(&mut buf), Ok(2));
        assert_eq!(&buf[..2], b"ok");
        assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));
        assert_eq!(r.read(&mut []), Err(IoError::Corrupt));

        // Sanity check: valid chunk headers exceeding max_output_bytes(10) still return OutOfMemory
        // before attempting to read compressed payload bytes.
        for &(label, chunk) in &[
            ("valid ctrl=1 over budget", &[0x01, 0x00, 99][..]),
            (
                "valid mode=3 over budget",
                &[0xE0, 0x00, 99, 0x00, 0x04, 0x5D][..],
            ),
        ] {
            let stream = make_stream(chunk);
            let mut r = XzReader::new(stream.as_slice()).with_max_output_bytes(10);
            assert_eq!(r.read(&mut buf), Err(IoError::OutOfMemory), "{label}");
            assert_eq!(r.st.comp_buf.capacity(), 0, "{label} allocated comp_buf");
            assert_eq!(r.read(&mut []), Err(IoError::OutOfMemory), "{label} sticky");
        }
    }

    #[test]
    fn lzma_dict_get_after_wrap_boundary_distances() {
        let mut dict = LzmaDict::default();
        let cap = 4usize;
        dict.reset(cap);
        let mut out = Vec::new();

        // Empty dictionary rejects dist == 0.
        assert_eq!(dict.get(0), Err(IoError::Corrupt));

        // Fill exactly to cap so `pos` wraps to 0 and `full` becomes true.
        for &b in b"abcd" {
            dict.push(b, &mut out).unwrap();
        }
        assert_eq!(dict.pos, 0);
        assert!(dict.full);
        assert_eq!(dict.get(0), Ok(b'd')); // pos == dist == 0
        assert_eq!(dict.get(1), Ok(b'c'));
        assert_eq!(dict.get(2), Ok(b'b'));
        assert_eq!(dict.get((cap - 1) as u32), Ok(b'a')); // pos == 0, dist == cap - 1
        assert_eq!(dict.get(cap as u32), Err(IoError::Corrupt)); // dist == cap

        // Push two more bytes past wrap: buf = [e, f, c, d], pos = 2, full = true.
        for &b in b"ef" {
            dict.push(b, &mut out).unwrap();
        }
        assert_eq!(dict.pos, 2);
        assert!(dict.full);
        assert_eq!(dict.get(0), Ok(b'f'));
        assert_eq!(dict.get(1), Ok(b'e'));
        assert_eq!(dict.get(2), Ok(b'd')); // pos == dist == 2 (wrap boundary)
        assert_eq!(dict.get((cap - 1) as u32), Ok(b'c')); // dist == cap - 1
        assert_eq!(dict.get(cap as u32), Err(IoError::Corrupt)); // dist == cap
        assert_eq!(dict.get(u32::MAX), Err(IoError::Corrupt));
    }

    #[cfg(all(feature = "std", not(target_family = "wasm"), not(miri)))]
    #[test]
    fn xz_system_xz_roundtrip_checks_levels_and_bomb_without_header_size() {
        use std::io::Write;
        use std::process::{Command, Stdio};

        let run_xz = |args: &[&str], input: &[u8]| -> Option<Vec<u8>> {
            let mut child = Command::new("xz")
                .args(args)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .ok()?;
            if let Some(mut stdin) = child.stdin.take() {
                stdin.write_all(input).unwrap();
            }
            let res = child.wait_with_output().unwrap();
            assert!(res.status.success(), "xz {args:?} failed");
            Some(res.stdout)
        };

        let mut payload = Vec::with_capacity(200 * 1024);
        for i in 0u32..5000 {
            payload.extend_from_slice(b"{\"k\":");
            payload.extend_from_slice(&i.to_le_bytes());
            payload.extend_from_slice(b",\"v\":\"stury-xz-lzma2-interop-payload\"}\n");
        }
        let mut s = 0x1234_5678_9ABC_DEF0u64;
        for _ in 0..8192 {
            s = s.wrapping_mul(6364136223846793005).wrapping_add(1);
            payload.push((s >> 33) as u8);
        }

        let cases: &[&[&str]] = &[
            &["-T1", "-0", "-c"],
            &["-T1", "-3", "-C", "crc32", "-c"],
            &["-T1", "-6", "-C", "crc64", "-c"],
            &["-T1", "-6", "-C", "sha256", "-c"],
            &["-T1", "-6", "-C", "none", "-c"],
            &["-T1", "--lzma2=dict=16KiB,lc=2,lp=2,pb=1", "-c"],
        ];
        for &args in cases {
            let Some(comp) = run_xz(args, &payload) else {
                return;
            };
            let mut decoded = Vec::new();
            decompress_xz(&comp, &mut decoded, 1 << 20).unwrap();
            assert_eq!(decoded, payload, "mismatch for xz {args:?}");
        }

        let zeros = vec![0u8; 2 * 1024 * 1024];
        if let Some(bomb) = run_xz(&["-T1", "-1", "-c"], &zeros) {
            let mut out = Vec::new();
            assert_eq!(
                decompress_xz(&bomb, &mut out, 4096),
                Err(CompressError::OutOfMemory)
            );
            assert!(out.len() <= 4096);
        }
    }

    #[test]
    fn xz_reader_buffers_small_header_and_padding_reads() {
        struct CountingSlice<'a> {
            src: &'a [u8],
            pos: usize,
            reads: usize,
        }
        impl ByteRead for CountingSlice<'_> {
            fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
                self.reads += 1;
                let avail = self.src.len() - self.pos;
                let n = avail.min(buf.len());
                buf[..n].copy_from_slice(&self.src[self.pos..self.pos + n]);
                self.pos += n;
                Ok(n)
            }
        }

        // Concatenated XZ streams separated by 8 KiB of 4-byte-aligned zero padding.
        let mut data = Vec::new();
        data.extend_from_slice(XZ_HELLO_CRC64);
        data.resize(data.len() + 8192, 0);
        data.extend_from_slice(XZ_HELLO_CRC32);
        let mut r = XzReader::new(CountingSlice {
            src: &data,
            pos: 0,
            reads: 0,
        });
        let mut out = Vec::new();
        let mut tmp = [0u8; 64];
        loop {
            let n = r.read(&mut tmp).unwrap();
            if n == 0 {
                break;
            }
            out.extend_from_slice(&tmp[..n]);
        }
        assert_eq!(out, b"hello, xz world!\nhello, crc32!");
        let reads = r.into_inner().reads;
        assert!(
            reads <= 8,
            "expected buffered reads across 8 KiB padding + headers, got {reads} reads"
        );
    }
}
