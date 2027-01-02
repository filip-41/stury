//! SQLite 3 record format decoder and strict UTF-8 / UTF-16 transcoder (`no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::model::MAX_SCALAR_LEN;

use super::header::SqliteEncoding;
use super::varint::take_varint;
use super::{SqliteError, SqliteValue};

/// Maximum number of columns permitted in a single decoded SQLite record.
pub(crate) const MAX_RECORD_COLUMNS: usize = 32_768;

/// Returns the body byte length for a SQLite record serial type code.
#[inline]
pub(crate) fn serial_type_size(st: u64) -> Result<usize, SqliteError> {
    let bytes: u64 = match st {
        0 | 8 | 9 => 0,
        1 => 1,
        2 => 2,
        3 => 3,
        4 => 4,
        5 => 6,
        6 | 7 => 8,
        10 | 11 => {
            return Err(SqliteError::Corrupt(format!(
                "reserved SQLite serial type {st}"
            )));
        }
        n if (n & 1) == 0 => (n - 12) / 2,
        n => (n - 13) / 2,
    };
    let len = usize::try_from(bytes)
        .map_err(|_| SqliteError::Corrupt("SQLite scalar length overflows usize".into()))?;
    if len > MAX_SCALAR_LEN {
        return Err(SqliteError::Corrupt(format!(
            "SQLite scalar length {len} exceeds MAX_SCALAR_LEN ({MAX_SCALAR_LEN})"
        )));
    }
    Ok(len)
}

#[inline]
fn next_utf16_unit(bytes: &[u8], pos: usize, little_endian: bool) -> u16 {
    if little_endian {
        u16::from_le_bytes([bytes[pos], bytes[pos + 1]])
    } else {
        u16::from_be_bytes([bytes[pos], bytes[pos + 1]])
    }
}

/// Decodes and strictly validates one Unicode scalar value from UTF-16LE/BE `bytes` at `*pos`.
#[inline]
fn next_utf16_char(
    bytes: &[u8],
    pos: &mut usize,
    little_endian: bool,
) -> Result<char, SqliteError> {
    let u = next_utf16_unit(bytes, *pos, little_endian);
    *pos += 2;
    let cp = if (0xD800..=0xDBFF).contains(&u) {
        if *pos + 2 > bytes.len() {
            return Err(SqliteError::Corrupt(
                "unpaired high surrogate at end of SQLite UTF-16 text".into(),
            ));
        }
        let lo = next_utf16_unit(bytes, *pos, little_endian);
        *pos += 2;
        if !(0xDC00..=0xDFFF).contains(&lo) {
            return Err(SqliteError::Corrupt(
                "unpaired high surrogate in SQLite UTF-16 text".into(),
            ));
        }
        0x10_000 + ((u32::from(u) - 0xD800) << 10) + (u32::from(lo) - 0xDC00)
    } else if (0xDC00..=0xDFFF).contains(&u) {
        return Err(SqliteError::Corrupt(
            "unpaired low surrogate in SQLite UTF-16 text".into(),
        ));
    } else {
        u32::from(u)
    };
    char::from_u32(cp)
        .ok_or_else(|| SqliteError::Corrupt("invalid Unicode scalar in UTF-16 text".into()))
}

/// Decodes UTF-16LE/BE `bytes` into caller-provided `out` (cleared first), strictly rejecting odd
/// byte lengths, unpaired surrogates, and outputs exceeding `MAX_SCALAR_LEN`.
pub(crate) fn decode_utf16_into(
    bytes: &[u8],
    little_endian: bool,
    out: &mut String,
) -> Result<(), SqliteError> {
    if (bytes.len() & 1) != 0 {
        return Err(SqliteError::Corrupt(
            "SQLite UTF-16 text has odd byte length".into(),
        ));
    }
    out.clear();
    out.reserve(bytes.len() / 2);
    let mut pos = 0usize;
    while pos < bytes.len() {
        let ch = next_utf16_char(bytes, &mut pos, little_endian)?;
        if out.len().saturating_add(ch.len_utf8()) > MAX_SCALAR_LEN {
            return Err(SqliteError::Corrupt(
                "decoded SQLite UTF-16 text exceeds MAX_SCALAR_LEN".into(),
            ));
        }
        out.push(ch);
    }
    Ok(())
}

/// Decodes a UTF-16LE or UTF-16BE byte slice into a UTF-8 [`String`], strictly rejecting odd
/// byte lengths and unpaired surrogates.
#[cfg(test)]
fn decode_utf16_strict(bytes: &[u8], little_endian: bool) -> Result<String, SqliteError> {
    let mut out = String::new();
    decode_utf16_into(bytes, little_endian, &mut out)?;
    Ok(out)
}

/// Validates a UTF-16LE or UTF-16BE byte slice strictly without allocating a `String`.
pub(crate) fn validate_utf16_strict(bytes: &[u8], little_endian: bool) -> Result<(), SqliteError> {
    if (bytes.len() & 1) != 0 {
        return Err(SqliteError::Corrupt(
            "SQLite UTF-16 text has odd byte length".into(),
        ));
    }
    let mut pos = 0usize;
    while pos < bytes.len() {
        let _ = next_utf16_char(bytes, &mut pos, little_endian)?;
    }
    Ok(())
}

/// Decodes a SQLite `TEXT` payload as a borrowed `&str`: directly for UTF-8, or into `scratch`
/// for UTF-16LE / UTF-16BE.
#[inline]
pub(crate) fn decode_text_into<'a>(
    data: &'a [u8],
    encoding: SqliteEncoding,
    scratch: &'a mut String,
) -> Result<&'a str, SqliteError> {
    match encoding {
        SqliteEncoding::Utf8 => {
            if data.len() > MAX_SCALAR_LEN {
                return Err(SqliteError::Corrupt(
                    "SQLite UTF-8 text exceeds MAX_SCALAR_LEN".into(),
                ));
            }
            core::str::from_utf8(data)
                .map_err(|_| SqliteError::Corrupt("invalid UTF-8 in SQLite TEXT value".into()))
        }
        SqliteEncoding::Utf16Le => {
            decode_utf16_into(data, true, scratch)?;
            Ok(scratch.as_str())
        }
        SqliteEncoding::Utf16Be => {
            decode_utf16_into(data, false, scratch)?;
            Ok(scratch.as_str())
        }
    }
}

/// Decodes a signed big-endian SQLite integer serial type (`1..=6 | 8 | 9`).
#[inline]
pub(crate) fn decode_signed_be(st: u64, data: &[u8]) -> i64 {
    match st {
        1 => i64::from(data[0] as i8),
        2 => i64::from(i16::from_be_bytes([data[0], data[1]])),
        3 => {
            let v = (u32::from(data[0]) << 16) | (u32::from(data[1]) << 8) | u32::from(data[2]);
            let sign_ext = if (v & 0x0080_0000) != 0 {
                v | 0xFF00_0000
            } else {
                v
            };
            i64::from(sign_ext as i32)
        }
        4 => i64::from(i32::from_be_bytes([data[0], data[1], data[2], data[3]])),
        5 => {
            let v = (u64::from(data[0]) << 40)
                | (u64::from(data[1]) << 32)
                | (u64::from(data[2]) << 24)
                | (u64::from(data[3]) << 16)
                | (u64::from(data[4]) << 8)
                | u64::from(data[5]);
            let sign_ext = if (v & 0x0000_8000_0000_0000) != 0 {
                v | 0xFFFF_0000_0000_0000
            } else {
                v
            };
            sign_ext as i64
        }
        6 => i64::from_be_bytes([
            data[0], data[1], data[2], data[3], data[4], data[5], data[6], data[7],
        ]),
        8 => 0,
        9 => 1,
        _ => unreachable!(),
    }
}

/// Decodes an IEEE-754 big-endian `f64` from serial type `7`.
#[inline]
pub(crate) fn decode_f64_be(data: &[u8]) -> f64 {
    let bits = u64::from_be_bytes([
        data[0], data[1], data[2], data[3], data[4], data[5], data[6], data[7],
    ]);
    f64::from_bits(bits)
}

fn decode_value(
    st: u64,
    data: &[u8],
    encoding: SqliteEncoding,
) -> Result<SqliteValue, SqliteError> {
    match st {
        0 => Ok(SqliteValue::Null),
        1..=6 | 8 | 9 => Ok(SqliteValue::Integer(decode_signed_be(st, data))),
        7 => Ok(SqliteValue::Float(decode_f64_be(data))),
        n if (n & 1) == 0 => Ok(SqliteValue::Blob(data.to_vec())),
        _ => {
            let mut scratch = String::new();
            let s = decode_text_into(data, encoding, &mut scratch)?;
            Ok(SqliteValue::Text(
                if matches!(encoding, SqliteEncoding::Utf8) {
                    String::from(s)
                } else {
                    scratch
                },
            ))
        }
    }
}

/// Streams through a SQLite record's `(col_idx, serial_type, body_start, body_end)` entries
/// strictly validating header bounds, serial types, column limits, and body bounds up to
/// `max_slot` (inclusive). When `max_slot` is `None`, every column in the record is validated.
/// When `max_slot` is `Some(ms)`, the header loop exits immediately once `col_idx > ms`
/// (matching SQLite `OP_Column` projected column reads).
#[inline]
pub(crate) fn walk_record_fields_until(
    payload: &[u8],
    max_slot: Option<usize>,
    mut f: impl FnMut(usize, u64, usize, usize) -> Result<(), SqliteError>,
) -> Result<usize, SqliteError> {
    if payload.is_empty() {
        return Err(SqliteError::Corrupt("empty SQLite record payload".into()));
    }
    let mut hpos = 0usize;
    let raw_hdr_size = take_varint(payload, &mut hpos)?;
    let hdr_size = usize::try_from(raw_hdr_size)
        .map_err(|_| SqliteError::Corrupt("SQLite record header size overflows usize".into()))?;
    if hdr_size < hpos || hdr_size > payload.len() {
        return Err(SqliteError::Corrupt(format!(
            "invalid SQLite record header size {hdr_size} (payload len {})",
            payload.len()
        )));
    }
    let mut bpos = hdr_size;
    let mut col_idx = 0usize;
    let stop_at = max_slot.unwrap_or(usize::MAX);
    while hpos < hdr_size {
        if col_idx > stop_at {
            return Ok(col_idx);
        }
        if col_idx >= MAX_RECORD_COLUMNS {
            return Err(SqliteError::Corrupt(
                "SQLite record exceeds maximum column count".into(),
            ));
        }
        let st = take_varint(payload, &mut hpos)?;
        if hpos > hdr_size {
            return Err(SqliteError::Corrupt(
                "SQLite record serial type varint crosses header boundary".into(),
            ));
        }
        let len = serial_type_size(st)?;
        let end = bpos
            .checked_add(len)
            .ok_or_else(|| SqliteError::Corrupt("SQLite record body offset overflow".into()))?;
        if end > payload.len() {
            return Err(SqliteError::Corrupt(format!(
                "SQLite record body truncated: need byte {end}, have {}",
                payload.len()
            )));
        }
        f(col_idx, st, bpos, end)?;
        bpos = end;
        col_idx += 1;
    }
    Ok(col_idx)
}

/// Streams through all of a SQLite record's `(col_idx, serial_type, body_start, body_end)` entries
/// strictly validating header bounds, serial types, column limits, and body bounds.
#[inline]
pub(crate) fn walk_record_fields(
    payload: &[u8],
    f: impl FnMut(usize, u64, usize, usize) -> Result<(), SqliteError>,
) -> Result<usize, SqliteError> {
    walk_record_fields_until(payload, None, f)
}

/// Counts the number of columns stored in a validated SQLite record payload.
#[allow(dead_code)]
pub(crate) fn record_column_count(payload: &[u8]) -> Result<usize, SqliteError> {
    walk_record_fields(payload, |_, _, _, _| Ok(()))
}

/// Validates and decodes the record header `(serial_type, body_offset, body_len)` entries.
pub(crate) fn parse_record_header(
    payload: &[u8],
    want_col: Option<&dyn Fn(usize) -> bool>,
    out_values: &mut Vec<(usize, u64, usize, usize)>,
) -> Result<(), SqliteError> {
    out_values.clear();
    let _ = walk_record_fields(payload, |col_idx, st, bpos, end| {
        if want_col.is_none_or(|pred| pred(col_idx)) {
            out_values.push((col_idx, st, bpos, end));
        }
        Ok(())
    })?;
    Ok(())
}

/// Decodes all columns of a SQLite record payload into `SqliteValue`s.
pub(crate) fn decode_record(
    payload: &[u8],
    encoding: SqliteEncoding,
) -> Result<Vec<SqliteValue>, SqliteError> {
    let mut vals = Vec::new();
    let _ = walk_record_fields(payload, |_, st, s, e| {
        vals.push(decode_value(st, &payload[s..e], encoding)?);
        Ok(())
    })?;
    Ok(vals)
}

/// Decodes only columns where `want_col(storage_idx)` is `true` and returns `(storage_idx, value)`
/// pairs while still strictly validating every serial type and body bound in the record.
pub(crate) fn decode_record_filtered(
    payload: &[u8],
    encoding: SqliteEncoding,
    want_col: &dyn Fn(usize) -> bool,
    entries_scratch: &mut Vec<(usize, u64, usize, usize)>,
) -> Result<Vec<(usize, SqliteValue)>, SqliteError> {
    parse_record_header(payload, Some(want_col), entries_scratch)?;
    let mut vals = Vec::with_capacity(entries_scratch.len());
    for &(idx, st, s, e) in entries_scratch.iter() {
        vals.push((idx, decode_value(st, &payload[s..e], encoding)?));
    }
    Ok(vals)
}

/// Validates a SQLite record payload (every serial type, body bound, and text encoding) in a
/// single streaming pass with zero heap allocations.
pub(crate) fn validate_record(payload: &[u8], encoding: SqliteEncoding) -> Result<(), SqliteError> {
    let _ = walk_record_fields(payload, |_, st, s, e| {
        if st >= 13 && (st & 1) == 1 {
            let data = &payload[s..e];
            match encoding {
                SqliteEncoding::Utf8 => {
                    core::str::from_utf8(data).map_err(|_| {
                        SqliteError::Corrupt("invalid UTF-8 in SQLite TEXT value".into())
                    })?;
                }
                SqliteEncoding::Utf16Le => validate_utf16_strict(data, true)?,
                SqliteEncoding::Utf16Be => validate_utf16_strict(data, false)?,
            }
        }
        Ok(())
    })?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_all_scalar_serial_types_and_rejects_reserved() {
        // Header len = 11: st = 0, 1, 2, 3, 4, 5, 6, 7, 8, 9
        let mut p = alloc::vec![11, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9];
        p.push(0xFE); // -2 (i8)
        p.extend_from_slice(&(-1000i16).to_be_bytes());
        p.extend_from_slice(&[0xFF, 0xFF, 0xFE]); // -2 (i24)
        p.extend_from_slice(&(-100_000i32).to_be_bytes());
        p.extend_from_slice(&[0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE]); // -2 (i48)
        p.extend_from_slice(&(-9_000_000_000_000i64).to_be_bytes());
        p.extend_from_slice(&3.25f64.to_be_bytes());
        let vals = decode_record(&p, SqliteEncoding::Utf8).unwrap();
        assert_eq!(
            vals,
            alloc::vec![
                SqliteValue::Null,
                SqliteValue::Integer(-2),
                SqliteValue::Integer(-1000),
                SqliteValue::Integer(-2),
                SqliteValue::Integer(-100_000),
                SqliteValue::Integer(-2),
                SqliteValue::Integer(-9_000_000_000_000),
                SqliteValue::Float(3.25),
                SqliteValue::Integer(0),
                SqliteValue::Integer(1),
            ]
        );
        validate_record(&p, SqliteEncoding::Utf8).unwrap();
        assert!(serial_type_size(10).is_err());
        assert!(serial_type_size(11).is_err());
    }

    #[test]
    fn rejects_malformed_utf16_surrogates() {
        assert!(decode_utf16_strict(&[0x00, 0xD8], true).is_err());
        assert!(decode_utf16_strict(&[0xD8, 0x00], false).is_err());
        assert!(decode_utf16_strict(&[0x00, 0xDC], true).is_err());
        assert!(validate_utf16_strict(&[0x00, 0xD8], true).is_err());
        assert_eq!(
            decode_utf16_strict(&[0x3D, 0xD8, 0x00, 0xDE], true).unwrap(),
            "\u{1F600}"
        );
        assert_eq!(
            decode_utf16_strict(&[0xD8, 0x3D, 0xDE, 0x00], false).unwrap(),
            "\u{1F600}"
        );
        assert!(decode_utf16_strict(&[0x41], true).is_err());
    }
}
