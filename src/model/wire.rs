//! Generic little-endian binary wire cursor, alignment padding, zero-checks, and RocksDB-style
//! masked CRC-32C helpers (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]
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
}
