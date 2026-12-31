//! Generic little-endian binary wire cursor, varint/ZigZag/protobuf wire helpers, big-endian
//! two's-complement decimal codecs, alignment padding, zero-checks, and RocksDB-style masked
//! CRC-32C helpers (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]
#![allow(dead_code)]
#![deny(missing_docs)]

use alloc::string::String;
use alloc::vec::Vec;

/// RocksDB / LevelDB / Snappy CRC-32C masking additive constant.
pub const CRC32C_MASK_DELTA: u32 = 0xA282_EAD8;

/// Masks a raw Castagnoli CRC-32C checksum using the RocksDB framing formula.
#[inline]
#[must_use]
pub const fn mask_crc32c(crc: u32) -> u32 {
    crc.rotate_right(15).wrapping_add(CRC32C_MASK_DELTA)
}

/// Reverses [`mask_crc32c`] to recover the raw Castagnoli CRC-32C checksum.
#[inline]
#[must_use]
pub const fn unmask_crc32c(masked: u32) -> u32 {
    masked.wrapping_sub(CRC32C_MASK_DELTA).rotate_left(15)
}

/// Verifies that `crc_fn(data)` matches the RocksDB-masked CRC-32C checksum `expected`.
#[inline]
#[must_use]
pub fn verify_masked_crc(data: &[u8], expected: u32, crc_fn: impl FnOnce(&[u8]) -> u32) -> bool {
    let raw = crc_fn(data);
    raw == unmask_crc32c(expected) && mask_crc32c(raw) == expected
}

/// Rounds `len` up to the next multiple of non-zero `align`, returning `None` on overflow or `align == 0`.
#[inline]
#[must_use]
pub const fn align_up(len: usize, align: usize) -> Option<usize> {
    if align == 0 {
        return None;
    }
    let rem = len % align;
    if rem == 0 {
        Some(len)
    } else {
        len.checked_add(align - rem)
    }
}

/// Zero-pads `buf` so `buf.len()` becomes a multiple of `align`, returning `oom` on allocation failure.
#[inline]
pub fn pad_to_align<E>(buf: &mut Vec<u8>, align: usize, oom: E) -> Result<(), E> {
    let Some(target) = align_up(buf.len(), align) else {
        return Err(oom);
    };
    let pad = target - buf.len();
    if pad != 0 {
        buf.try_reserve_exact(pad).map_err(|_| oom)?;
        buf.resize(target, 0);
    }
    Ok(())
}

/// Returns `true` when every byte in `bytes` is `0x00`.
#[inline]
#[must_use]
pub fn check_all_zero(bytes: &[u8]) -> bool {
    bytes.iter().all(|&b| b == 0)
}

/// Formats 16 big-endian UUID bytes as lowercase RFC 4122 (`8-4-4-4-12`), preserving unsigned
/// 16-byte lexicographic order.
#[allow(dead_code)]
#[inline]
pub(crate) fn format_uuid_rfc4122(raw: &[u8; 16], out: &mut [u8; 36]) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut o = 0usize;
    for (i, &b) in raw.iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            out[o] = b'-';
            o += 1;
        }
        out[o] = HEX[(b >> 4) as usize];
        out[o + 1] = HEX[(b & 0xF) as usize];
        o += 2;
    }
}

/// Generic bounds-checked little-endian slice cursor mapping errors via `fn(&'static str) -> E`.
#[derive(Debug)]
pub struct LeCursor<'a, E = ()> {
    buf: &'a [u8],
    mk_err: fn(&'static str) -> E,
}

impl<E> Clone for LeCursor<'_, E> {
    #[inline(always)]
    fn clone(&self) -> Self {
        *self
    }
}

impl<E> Copy for LeCursor<'_, E> {}

impl<'a> LeCursor<'a, ()> {
    /// Creates a lightweight cursor over `buf` whose error type is `()`.
    #[inline(always)]
    #[must_use]
    pub const fn slice_only(buf: &'a [u8]) -> Self {
        Self {
            buf,
            mk_err: |_| (),
        }
    }
}

macro_rules! le_readers {
    ($($name:ident => $ty:ty : $n:expr),+ $(,)?) => {
        $(
            /// Reads a little-endian primitive integer or float from the cursor.
            #[inline(always)]
            pub fn $name(&mut self, ctx: &'static str) -> Result<$ty, E> {
                Ok(<$ty>::from_le_bytes(self.array::<$n>(ctx)?))
            }
        )+
    };
}

impl<'a, E> LeCursor<'a, E> {
    /// Creates a new [`LeCursor`] over `buf` using `mk_err` to construct bounds/format errors.
    #[inline(always)]
    #[must_use]
    pub const fn new(buf: &'a [u8], mk_err: fn(&'static str) -> E) -> Self {
        Self { buf, mk_err }
    }

    /// Constructs a cursor error for `ctx` via the configured error constructor.
    #[inline(always)]
    #[must_use]
    pub fn err(&self, ctx: &'static str) -> E {
        (self.mk_err)(ctx)
    }

    /// Returns the number of unread bytes remaining.
    #[inline(always)]
    #[must_use]
    pub const fn remaining(&self) -> usize {
        self.buf.len()
    }

    /// Returns `true` when zero bytes remain.
    #[inline(always)]
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.buf.is_empty()
    }

    /// Returns the unread tail slice without advancing.
    #[inline(always)]
    #[must_use]
    pub const fn as_slice(&self) -> &'a [u8] {
        self.buf
    }

    /// Consumes and returns the next `len` bytes.
    #[inline(always)]
    pub fn slice(&mut self, len: usize, ctx: &'static str) -> Result<&'a [u8], E> {
        let (head, tail) = self
            .buf
            .split_at_checked(len)
            .ok_or_else(|| (self.mk_err)(ctx))?;
        self.buf = tail;
        Ok(head)
    }

    /// Advances past `len` bytes without returning them.
    #[inline(always)]
    pub fn skip(&mut self, len: usize, ctx: &'static str) -> Result<(), E> {
        let _ = self.slice(len, ctx)?;
        Ok(())
    }

    /// Consumes a fixed-size `[u8; N]` array from the cursor.
    #[inline(always)]
    pub fn array<const N: usize>(&mut self, ctx: &'static str) -> Result<[u8; N], E> {
        Ok(self.slice(N, ctx)?.as_chunks::<N>().0[0])
    }

    /// Reads a single byte.
    #[inline(always)]
    pub fn u8(&mut self, ctx: &'static str) -> Result<u8, E> {
        Ok(self.array::<1>(ctx)?[0])
    }

    le_readers!(
        u16 => u16: 2,
        u32 => u32: 4,
        u64 => u64: 8,
        i8 => i8: 1,
        i16 => i16: 2,
        i32 => i32: 4,
        i64 => i64: 8,
        i128 => i128: 16,
        f64 => f64: 8,
    );

    /// Consumes `len` bytes and verifies that every byte is `0x00`.
    #[inline]
    pub fn check_zeros(&mut self, len: usize, ctx: &'static str) -> Result<(), E> {
        if check_all_zero(self.slice(len, ctx)?) {
            Ok(())
        } else {
            Err((self.mk_err)(ctx))
        }
    }

    /// Reads a `u16`-prefixed (`wide == false`) or `u32`-prefixed (`wide == true`) byte slice.
    #[inline]
    pub fn len_bytes(&mut self, wide: bool, ctx: &'static str) -> Result<&'a [u8], E> {
        let n = if wide {
            usize::try_from(self.u32(ctx)?).map_err(|_| (self.mk_err)(ctx))?
        } else {
            usize::from(self.u16(ctx)?)
        };
        self.slice(n, ctx)
    }

    /// Reads a length-prefixed UTF-8 string using fallible exact reservation.
    pub fn str_len(&mut self, wide: bool, ctx: &'static str, oom: E) -> Result<String, E> {
        let s = core::str::from_utf8(self.len_bytes(wide, ctx)?).map_err(|_| (self.mk_err)(ctx))?;
        let mut out = String::new();
        out.try_reserve_exact(s.len()).map_err(|_| oom)?;
        out.push_str(s);
        Ok(out)
    }

    /// Reads a length-prefixed byte vector using fallible exact reservation.
    pub fn vec_len(&mut self, wide: bool, ctx: &'static str, oom: E) -> Result<Vec<u8>, E> {
        let raw = self.len_bytes(wide, ctx)?;
        let mut out = Vec::new();
        out.try_reserve_exact(raw.len()).map_err(|_| oom)?;
        out.extend_from_slice(raw);
        Ok(out)
    }

    /// Reads a `u16`-length-prefixed byte vector.
    #[inline]
    pub fn vec_u16(&mut self, ctx: &'static str, oom: E) -> Result<Vec<u8>, E> {
        self.vec_len(false, ctx, oom)
    }

    /// Reads a `u32`-length-prefixed byte vector.
    #[inline]
    pub fn vec_u32(&mut self, ctx: &'static str, oom: E) -> Result<Vec<u8>, E> {
        self.vec_len(true, ctx, oom)
    }
}

/// Maximum valid Protocol Buffers field number (`2^29 - 1`).
const PB_MAX_FIELD_NUMBER: u32 = (1 << 29) - 1;

/// Reads an unsigned LEB128 varint (at most 10 bytes) from `data` starting at `*pos`.
///
/// Returns `None` on truncated input, more than 10 bytes, or overflow on the 10th byte (`> 1`).
/// On success, advances `*pos` past the decoded varint.
#[inline]
pub fn read_uleb128(data: &[u8], pos: &mut usize) -> Option<u64> {
    let mut cur = *pos;
    let mut result = 0u64;
    let mut shift = 0u32;
    for i in 0..10 {
        let &b = data.get(cur)?;
        cur += 1;
        if i == 9 && b > 1 {
            return None;
        }
        result |= u64::from(b & 0x7F) << shift;
        if (b & 0x80) == 0 {
            *pos = cur;
            return Some(result);
        }
        shift += 7;
    }
    None
}

/// Encodes `v` as an unsigned LEB128 varint and appends the bytes to `out`.
#[inline]
pub fn write_uleb128(out: &mut Vec<u8>, mut v: u64) {
    while v >= 0x80 {
        out.push((v as u8) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

/// ZigZag-encodes a signed 32-bit integer into an unsigned 32-bit integer.
#[inline]
#[must_use]
pub const fn zigzag_encode_32(v: i32) -> u32 {
    ((v << 1) ^ (v >> 31)) as u32
}

/// ZigZag-decodes an unsigned 32-bit integer back into a signed 32-bit integer.
#[inline]
#[must_use]
pub const fn zigzag_decode_32(v: u32) -> i32 {
    ((v >> 1) as i32) ^ -((v & 1) as i32)
}

/// ZigZag-encodes a signed 64-bit integer into an unsigned 64-bit integer.
#[inline]
#[must_use]
pub const fn zigzag_encode_64(v: i64) -> u64 {
    ((v << 1) ^ (v >> 63)) as u64
}

/// ZigZag-decodes an unsigned 64-bit integer back into a signed 64-bit integer.
#[inline]
#[must_use]
pub const fn zigzag_decode_64(v: u64) -> i64 {
    ((v >> 1) as i64) ^ -((v & 1) as i64)
}

/// ZigZag-encodes a signed 128-bit integer into an unsigned 128-bit integer.
#[inline]
#[must_use]
pub const fn zigzag_encode_128(v: i128) -> u128 {
    ((v << 1) ^ (v >> 127)) as u128
}

/// ZigZag-decodes an unsigned 128-bit integer back into a signed 128-bit integer.
#[inline]
#[must_use]
pub const fn zigzag_decode_128(v: u128) -> i128 {
    ((v >> 1) as i128) ^ -((v & 1) as i128)
}

/// Decodes a big-endian two's-complement decimal byte slice (`1..=16` bytes) into an `i128`
/// (Avro / Parquet `DECIMAL` representation).
///
/// Returns `None` if `bytes` is empty or longer than 16 bytes.
#[inline]
#[must_use]
pub fn decode_be_decimal_i128(bytes: &[u8]) -> Option<i128> {
    if bytes.is_empty() || bytes.len() > 16 {
        return None;
    }
    let sign_byte = if (bytes[0] & 0x80) != 0 { 0xFF } else { 0x00 };
    let mut buf = [sign_byte; 16];
    buf[16 - bytes.len()..].copy_from_slice(bytes);
    Some(i128::from_be_bytes(buf))
}

/// Encodes `value` as minimal sign-extended big-endian two's-complement bytes (at least 1 byte)
/// and appends them to `out` (Avro / Parquet `DECIMAL` representation).
#[inline]
pub fn encode_be_decimal_minimal(value: i128, out: &mut Vec<u8>) {
    let be = value.to_be_bytes();
    let mut start = 0usize;
    while start < 15 {
        let cur = be[start];
        let next = be[start + 1];
        if (cur == 0x00 && (next & 0x80) == 0) || (cur == 0xFF && (next & 0x80) != 0) {
            start += 1;
        } else {
            break;
        }
    }
    out.extend_from_slice(&be[start..]);
}

/// Minimal stateless bounds-checked cursor over a Protocol Buffers wire-format byte slice.
#[derive(Debug, Clone, Copy)]
pub struct PbWireCursor<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> PbWireCursor<'a> {
    /// Creates a new cursor starting at byte `0` of `data`.
    #[inline]
    #[must_use]
    pub const fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }

    /// Returns the current byte offset within the underlying slice.
    #[inline]
    #[must_use]
    pub const fn pos(&self) -> usize {
        self.pos
    }

    /// Returns `true` when the cursor has reached or passed the end of the slice.
    #[inline]
    #[must_use]
    pub const fn is_eof(&self) -> bool {
        self.pos >= self.data.len()
    }

    /// Reads an unsigned LEB128 varint (strictly at most 10 bytes, rejecting 64-bit overflow).
    #[inline]
    pub fn read_varint(&mut self) -> Option<u64> {
        read_uleb128(self.data, &mut self.pos)
    }

    /// Reads a protobuf field tag as `(field_number, wire_type)`.
    ///
    /// Rejects wire types above `5` and field numbers outside `1..=536_870_911`.
    #[inline]
    pub fn read_tag(&mut self) -> Option<(u32, u8)> {
        let raw = self.read_varint()?;
        let wire_type = (raw & 0x07) as u8;
        if wire_type > 5 {
            return None;
        }
        let field_num = u32::try_from(raw >> 3).ok()?;
        if field_num == 0 || field_num > PB_MAX_FIELD_NUMBER {
            return None;
        }
        Some((field_num, wire_type))
    }

    /// Reads a length-delimited byte slice (wire type `2`).
    #[inline]
    pub fn read_len_bytes(&mut self) -> Option<&'a [u8]> {
        let len = usize::try_from(self.read_varint()?).ok()?;
        let end = self.pos.checked_add(len)?;
        let slice = self.data.get(self.pos..end)?;
        self.pos = end;
        Some(slice)
    }

    /// Reads a little-endian 32-bit fixed value (wire type `5`).
    #[inline]
    pub fn read_fixed32(&mut self) -> Option<u32> {
        let end = self.pos.checked_add(4)?;
        let bytes = self.data.get(self.pos..end)?;
        self.pos = end;
        Some(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    /// Reads a little-endian 64-bit fixed value (wire type `1`).
    #[inline]
    pub fn read_fixed64(&mut self) -> Option<u64> {
        let end = self.pos.checked_add(8)?;
        let bytes = self.data.get(self.pos..end)?;
        self.pos = end;
        Some(u64::from_le_bytes([
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        ]))
    }

    /// Skips a single field payload for `wire_type` (supporting wire types `0`, `1`, `2`, `3`/`4`
    /// groups, and `5`), enforcing `max_depth` on nested groups iteratively.
    ///
    /// For wire type `3` (start group), consumes through the matching end group tag (wire type `4`
    /// with the same `field_number`). Wire type `4` at top level returns `None`.
    pub fn skip_field(&mut self, wire_type: u8, field_number: u32, max_depth: usize) -> Option<()> {
        match wire_type {
            0 => {
                let _ = self.read_varint()?;
                Some(())
            }
            1 => {
                let end = self.pos.checked_add(8)?;
                if end > self.data.len() {
                    return None;
                }
                self.pos = end;
                Some(())
            }
            2 => {
                let _ = self.read_len_bytes()?;
                Some(())
            }
            3 => {
                if max_depth == 0 {
                    return None;
                }
                let mut groups = Vec::new();
                groups.push(field_number);
                while let Some(&expected_num) = groups.last() {
                    let (fn_i, wt_i) = self.read_tag()?;
                    match wt_i {
                        0 => {
                            let _ = self.read_varint()?;
                        }
                        1 => {
                            let end = self.pos.checked_add(8)?;
                            if end > self.data.len() {
                                return None;
                            }
                            self.pos = end;
                        }
                        2 => {
                            let _ = self.read_len_bytes()?;
                        }
                        3 => {
                            if groups.len() >= max_depth {
                                return None;
                            }
                            groups.push(fn_i);
                        }
                        4 => {
                            if fn_i != expected_num {
                                return None;
                            }
                            groups.pop();
                        }
                        5 => {
                            let end = self.pos.checked_add(4)?;
                            if end > self.data.len() {
                                return None;
                            }
                            self.pos = end;
                        }
                        _ => return None,
                    }
                }
                Some(())
            }
            5 => {
                let end = self.pos.checked_add(4)?;
                if end > self.data.len() {
                    return None;
                }
                self.pos = end;
                Some(())
            }
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;

    #[test]
    fn cursor_alignment_zero_check_and_crc_mask() {
        let mut buf = vec![1, 2, 3];
        pad_to_align(&mut buf, 8, ()).unwrap();
        assert_eq!(buf.len(), 8);
        assert!(check_all_zero(&buf[3..]));
        assert_eq!(align_up(9, 8), Some(16));
        assert_eq!(align_up(8, 0), None);

        let mut data = Vec::new();
        data.extend_from_slice(&42u32.to_le_bytes());
        data.extend_from_slice(&[0u8; 2]);
        data.extend_from_slice(&2u16.to_le_bytes());
        data.extend_from_slice(b"hi");
        let mut c = LeCursor::slice_only(&data);
        assert_eq!(c.u32("u").unwrap(), 42);
        c.check_zeros(2, "z").unwrap();
        assert_eq!(c.str_len(false, "s", ()).unwrap(), "hi");
        assert!(c.is_empty());

        let m = mask_crc32c(0x1234_5678);
        assert_eq!(unmask_crc32c(m), 0x1234_5678);
        assert!(verify_masked_crc(b"x", m, |_| 0x1234_5678));
        assert!(!verify_masked_crc(b"x", m, |_| 0x1234_5679));
    }

    #[test]
    fn uleb128_roundtrip_and_overflow() {
        let cases = [
            0u64,
            1,
            127,
            128,
            16_383,
            16_384,
            u32::MAX as u64,
            u64::MAX / 2,
            u64::MAX,
        ];
        for v in cases {
            let mut buf = Vec::new();
            write_uleb128(&mut buf, v);
            assert!(buf.len() <= 10);
            let mut pos = 0;
            assert_eq!(read_uleb128(&buf, &mut pos), Some(v));
            assert_eq!(pos, buf.len());
        }
        // 10th byte > 1 overflows u64.
        let overflow = [0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02];
        let mut pos = 0;
        assert_eq!(read_uleb128(&overflow, &mut pos), None);
        assert_eq!(pos, 0);
        // 11-byte varint rejected.
        let too_long = [0x80; 11];
        assert_eq!(read_uleb128(&too_long, &mut pos), None);
        // Truncated varint rejected.
        assert_eq!(read_uleb128(&[0x80], &mut pos), None);
        assert_eq!(read_uleb128(&[], &mut pos), None);
    }

    #[test]
    fn zigzag_roundtrips_all_widths() {
        for v in [0i32, -1, 1, -2, 2, i32::MIN, i32::MAX] {
            assert_eq!(zigzag_decode_32(zigzag_encode_32(v)), v);
        }
        assert_eq!(zigzag_encode_32(-1), 1);
        assert_eq!(zigzag_encode_32(1), 2);
        for v in [0i64, -1, 1, -2, 2, i64::MIN, i64::MAX] {
            assert_eq!(zigzag_decode_64(zigzag_encode_64(v)), v);
        }
        assert_eq!(zigzag_encode_64(-1), 1);
        for v in [0i128, -1, 1, -2, 2, i128::MIN, i128::MAX] {
            assert_eq!(zigzag_decode_128(zigzag_encode_128(v)), v);
        }
        assert_eq!(zigzag_encode_128(-1), 1);
    }

    #[test]
    fn be_decimal_minimal_roundtrip_and_bounds() {
        assert_eq!(decode_be_decimal_i128(&[]), None);
        assert_eq!(decode_be_decimal_i128(&[0u8; 17]), None);
        for v in [
            0i128,
            1,
            -1,
            127,
            128,
            -128,
            -129,
            i64::MIN as i128,
            i64::MAX as i128,
            i128::MIN,
            i128::MAX,
        ] {
            let mut out = Vec::new();
            encode_be_decimal_minimal(v, &mut out);
            assert!(!out.is_empty() && out.len() <= 16);
            assert_eq!(decode_be_decimal_i128(&out), Some(v));
        }
        let mut z = Vec::new();
        encode_be_decimal_minimal(0, &mut z);
        assert_eq!(z, vec![0x00]);
        let mut neg1 = Vec::new();
        encode_be_decimal_minimal(-1, &mut neg1);
        assert_eq!(neg1, vec![0xFF]);
        let mut p128 = Vec::new();
        encode_be_decimal_minimal(128, &mut p128);
        assert_eq!(p128, vec![0x00, 0x80]);
    }

    #[test]
    fn pb_wire_cursor_reads_and_skips_fields_and_groups() {
        let mut msg = Vec::new();
        // field 1, varint 150
        write_uleb128(&mut msg, 1 << 3);
        write_uleb128(&mut msg, 150);
        // field 2, len-delimited "hi"
        write_uleb128(&mut msg, (2 << 3) | 2);
        write_uleb128(&mut msg, 2);
        msg.extend_from_slice(b"hi");
        // field 3, fixed32
        write_uleb128(&mut msg, (3 << 3) | 5);
        msg.extend_from_slice(&0xDEAD_BEEFu32.to_le_bytes());
        // field 4, fixed64
        write_uleb128(&mut msg, (4 << 3) | 1);
        msg.extend_from_slice(&0x0102_0304_0506_0708u64.to_le_bytes());
        // field 5, nested group containing field 6 varint 7 and inner group 7
        write_uleb128(&mut msg, (5 << 3) | 3);
        write_uleb128(&mut msg, 6 << 3);
        write_uleb128(&mut msg, 7);
        write_uleb128(&mut msg, (7 << 3) | 3);
        write_uleb128(&mut msg, (7 << 3) | 4);
        write_uleb128(&mut msg, (5 << 3) | 4);

        let mut c = PbWireCursor::new(&msg);
        assert_eq!(c.read_tag(), Some((1, 0)));
        assert_eq!(c.read_varint(), Some(150));
        assert_eq!(c.read_tag(), Some((2, 2)));
        assert_eq!(c.read_len_bytes(), Some(b"hi".as_slice()));
        assert_eq!(c.read_tag(), Some((3, 5)));
        assert_eq!(c.read_fixed32(), Some(0xDEAD_BEEF));
        assert_eq!(c.read_tag(), Some((4, 1)));
        assert_eq!(c.read_fixed64(), Some(0x0102_0304_0506_0708));
        assert_eq!(c.read_tag(), Some((5, 3)));
        let group_start = c.pos();
        // Depth cap 1 rejects nested group 7 inside group 5.
        assert_eq!(c.skip_field(3, 5, 1), None);
        // Depth cap 2 skips cleanly.
        let mut c2 = PbWireCursor::new(&msg[group_start..]);
        assert_eq!(c2.skip_field(3, 5, 2), Some(()));
        assert!(c2.is_eof());
        // Top-level end group rejected.
        let mut c3 = PbWireCursor::new(&[]);
        assert_eq!(c3.skip_field(4, 1, 8), None);
        // Invalid tag field number 0 rejected.
        let mut bad_tag = PbWireCursor::new(&[0x00]);
        assert_eq!(bad_tag.read_tag(), None);
        // Skip all via skip_field.
        let mut cs = PbWireCursor::new(&msg);
        while !cs.is_eof() {
            let (num, wt) = cs.read_tag().unwrap();
            cs.skip_field(wt, num, 4).unwrap();
        }
        assert_eq!(cs.pos(), msg.len());
    }
}
