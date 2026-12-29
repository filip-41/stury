//! SQLite 3 big-endian 1–9 byte Huffman varint decoder (`no_std + alloc`).

#![forbid(unsafe_code)]

use super::SqliteError;

/// Decodes one SQLite 3 big-endian varint from `buf`, returning `(value, bytes_consumed)`.
///
/// The first 8 bytes carry 7 payload bits each with MSB (`0x80`) as the continuation flag.
/// When a 9th byte is present, all 8 bits belong to the value.
#[inline(always)]
pub(crate) fn read_varint(buf: &[u8]) -> Result<(u64, usize), SqliteError> {
    let Some(&b0) = buf.first() else {
        return Err(SqliteError::Corrupt("truncated SQLite varint".into()));
    };
    if b0 < 0x80 {
        return Ok((u64::from(b0), 1));
    }
    read_varint_slow(buf, b0)
}

fn read_varint_slow(buf: &[u8], b0: u8) -> Result<(u64, usize), SqliteError> {
    let mut val = u64::from(b0 & 0x7F);
    let limit = buf.len().min(8);
    for (i, &byte) in buf[1..limit].iter().enumerate() {
        val = (val << 7) | u64::from(byte & 0x7F);
        if (byte & 0x80) == 0 {
            return Ok((val, i + 2));
        }
    }
    if buf.len() < 9 {
        return Err(SqliteError::Corrupt(
            "truncated 9-byte SQLite varint".into(),
        ));
    }
    val = (val << 8) | u64::from(buf[8]);
    Ok((val, 9))
}

/// Decodes a SQLite varint starting at `*pos` inside `buf` and advances `*pos`.
#[inline(always)]
pub(crate) fn take_varint(buf: &[u8], pos: &mut usize) -> Result<u64, SqliteError> {
    let slice = buf
        .get(*pos..)
        .ok_or_else(|| SqliteError::Corrupt("SQLite varint offset out of bounds".into()))?;
    let (v, n) = read_varint(slice)?;
    *pos = pos
        .checked_add(n)
        .ok_or_else(|| SqliteError::Corrupt("SQLite varint offset overflow".into()))?;
    Ok(v)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_1_to_9_byte_varints() {
        assert_eq!(read_varint(&[0x00]).unwrap(), (0, 1));
        assert_eq!(read_varint(&[0x7F]).unwrap(), (127, 1));
        assert_eq!(read_varint(&[0x81, 0x00]).unwrap(), (128, 2));
        assert_eq!(
            read_varint(&[0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]).unwrap(),
            (u64::MAX, 9)
        );
        assert_eq!(
            read_varint(&[0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01]).unwrap(),
            (1, 9)
        );
        assert!(read_varint(&[]).is_err());
        assert!(read_varint(&[0x81]).is_err());
        assert!(read_varint(&[0x81; 8]).is_err());
    }
}
