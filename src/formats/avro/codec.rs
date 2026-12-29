//! Apache Avro 1.11.1 binary datum decoder/skipper and columnar Arrow `VectorBatch` builders.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::ToString;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::model::MAX_SCALAR_LEN;
use crate::model::columnar::{
    BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnVector, LogicalType,
    ScalarValue, StringView, TimeUnit, TimezoneTable, ValidityBitmap, VariantColumn, VariantRef,
    VariantSubtreeEncoder, decode_variant_framed, frame_variant_into, variant_enc,
};
use crate::model::wire::{
    decode_be_decimal_i128, encode_be_decimal_minimal, write_uleb128, zigzag_decode_32,
    zigzag_decode_64, zigzag_encode_32, zigzag_encode_64,
};

use super::container::BudgetLease;
use super::schema::{AvroLogicalType, AvroType};
use super::{AvroError, ensure};

/// Writes a zigzag-encoded 32-bit signed integer.
#[inline]
pub(crate) fn write_zigzag_i32(v: i32, out: &mut Vec<u8>) {
    write_uleb128(out, u64::from(zigzag_encode_32(v)));
}

/// Writes a zigzag-encoded 64-bit signed integer.
#[inline]
pub(crate) fn write_zigzag_i64(v: i64, out: &mut Vec<u8>) {
    write_uleb128(out, zigzag_encode_64(v));
}

/// Writes length-prefixed raw bytes (or UTF-8 string bytes).
#[inline]
pub(crate) fn write_bytes(bytes: &[u8], out: &mut Vec<u8>) {
    write_zigzag_i64(bytes.len() as i64, out);
    out.extend_from_slice(bytes);
}

/// Encodes an `i128` as minimal big-endian two's complement bytes (Avro `decimal` on `bytes`).
pub(crate) fn encode_decimal_be_minimal(val: i128, out: &mut Vec<u8>) {
    let mut v = Vec::with_capacity(16);
    encode_be_decimal_minimal(val, &mut v);
    write_bytes(&v, out);
}

/// Maximum cumulative zero-byte elements permitted across an Avro stream/file
/// (prevents OOM/CPU-spin bombs on `array<null>`, `array<empty_record>`, or zero-byte root rows).
pub(crate) const MAX_ZERO_BYTE_ELEMS: usize = 1 << 20;

/// Returns `true` iff `val` fits strictly within a signed decimal of `precision` (`1..=38`) digits.
pub(crate) fn fits_decimal_precision(val: i128, precision: u8) -> bool {
    if precision < 38 {
        let mut limit = 1i128;
        for _ in 0..precision {
            limit *= 10;
        }
        val > -limit && val < limit
    } else {
        const MAX_DEC38: i128 = 99_999_999_999_999_999_999_999_999_999_999_999_999;
        (-MAX_DEC38..=MAX_DEC38).contains(&val)
    }
}

/// Decodes a big-endian two's complement byte slice into `i128`, rejecting values exceeding 128
/// bits or the declared decimal `precision`.
pub(crate) fn decode_decimal_be(bytes: &[u8], precision: u8) -> Result<i128, AvroError> {
    if bytes.is_empty() {
        return Err(AvroError::Corrupt("empty Avro decimal byte slice"));
    }
    let neg = (bytes[0] & 0x80) != 0;
    let fill = if neg { 0xFFu8 } else { 0x00u8 };
    let mut trimmed = bytes;
    while trimmed.len() > 16 {
        if trimmed[0] != fill {
            return Err(AvroError::Corrupt("Avro decimal overflows i128"));
        }
        trimmed = &trimmed[1..];
    }
    if bytes.len() > 16 && ((trimmed[0] & 0x80) != 0) != neg {
        return Err(AvroError::Corrupt("Avro decimal sign overflow"));
    }
    let val =
        decode_be_decimal_i128(trimmed).ok_or(AvroError::Corrupt("Avro decimal overflows i128"))?;
    if !fits_decimal_precision(val, precision) {
        return Err(AvroError::Corrupt(
            "Avro decimal value exceeds declared precision",
        ));
    }
    Ok(val)
}

/// Minimum possible encoded byte size of a single datum conforming to `ty`.
///
/// Used to reject bogus inflated `object_count` headers before iterating.
pub(crate) fn min_encoded_size(ty: &AvroType, depth: usize, max_depth: usize) -> usize {
    if depth > max_depth {
        return 0;
    }
    match ty {
        AvroType::Null => 0,
        AvroType::Boolean => 1,
        AvroType::Int(_) | AvroType::Long(_) | AvroType::Enum(_) => 1,
        AvroType::Float => 4,
        AvroType::Double => 8,
        AvroType::Bytes(_) | AvroType::String(_) => 1,
        AvroType::Fixed(f) => f.size,
        AvroType::Array(_) | AvroType::Map(_) => 1, // terminating 0 byte
        AvroType::Union(bs) => {
            1 + bs
                .iter()
                .map(|b| min_encoded_size(b, depth + 1, max_depth))
                .min()
                .unwrap_or(0)
        }
        AvroType::Record(r) => r
            .fields
            .iter()
            .map(|f| min_encoded_size(&f.schema, depth + 1, max_depth))
            .fold(0usize, usize::saturating_add),
    }
}

/// Zero-copy bounds-checked cursor over a decompressed Avro OCF block.
pub(crate) struct AvroCursor<'a> {
    src: &'a [u8],
    pos: usize,
    max_depth: usize,
    zero_byte_elems: usize,
}

impl<'a> AvroCursor<'a> {
    #[inline]
    pub(crate) const fn with_zero_byte_budget(
        src: &'a [u8],
        max_depth: usize,
        zero_byte_elems: usize,
    ) -> Self {
        Self {
            src,
            pos: 0,
            max_depth,
            zero_byte_elems,
        }
    }

    #[inline]
    pub(crate) const fn zero_byte_elems(&self) -> usize {
        self.zero_byte_elems
    }

    #[inline]
    fn charge_zero_byte_elems(&mut self, count: usize) -> Result<(), AvroError> {
        self.zero_byte_elems = self
            .zero_byte_elems
            .checked_add(count)
            .filter(|&n| n <= MAX_ZERO_BYTE_ELEMS)
            .ok_or(AvroError::OutOfMemory)?;
        Ok(())
    }

    #[inline]
    pub(crate) const fn remaining(&self) -> usize {
        self.src.len().saturating_sub(self.pos)
    }

    #[inline]
    pub(crate) fn read_u8(&mut self) -> Result<u8, AvroError> {
        let &b = self
            .src
            .get(self.pos)
            .ok_or(AvroError::Corrupt("unexpected EOF in Avro block"))?;
        self.pos += 1;
        Ok(b)
    }

    #[inline]
    pub(crate) fn read_exact(&mut self, n: usize) -> Result<&'a [u8], AvroError> {
        let end = self
            .pos
            .checked_add(n)
            .filter(|&e| e <= self.src.len())
            .ok_or(AvroError::Corrupt("unexpected EOF in Avro block"))?;
        let slice = &self.src[self.pos..end];
        self.pos = end;
        Ok(slice)
    }

    /// Reads an Avro zigzag `int` (strictly at most 5 bytes, rejecting overflow).
    #[inline]
    pub(crate) fn read_i32(&mut self) -> Result<i32, AvroError> {
        let b0 = self.read_u8()?;
        if (b0 & 0x80) == 0 {
            return Ok(zigzag_decode_32(u32::from(b0)));
        }
        let mut raw = u32::from(b0 & 0x7F);
        let mut shift = 7u32;
        loop {
            let b = self.read_u8()?;
            if shift == 28 && (b & 0xF0) != 0 {
                return Err(AvroError::Corrupt("Avro int varint overflow"));
            }
            raw |= u32::from(b & 0x7F) << shift;
            if (b & 0x80) == 0 {
                return Ok(zigzag_decode_32(raw));
            }
            shift += 7;
            if shift >= 35 {
                return Err(AvroError::Corrupt("Avro int varint too long"));
            }
        }
    }

    /// Reads an Avro zigzag `long` (strictly at most 10 bytes, rejecting overflow).
    #[inline]
    pub(crate) fn read_i64(&mut self) -> Result<i64, AvroError> {
        let b0 = self.read_u8()?;
        if (b0 & 0x80) == 0 {
            return Ok(zigzag_decode_64(u64::from(b0)));
        }
        let mut raw = u64::from(b0 & 0x7F);
        let mut shift = 7u32;
        loop {
            let b = self.read_u8()?;
            if shift == 63 && (b & 0xFE) != 0 {
                return Err(AvroError::Corrupt("Avro long varint overflow"));
            }
            raw |= u64::from(b & 0x7F) << shift;
            if (b & 0x80) == 0 {
                return Ok(zigzag_decode_64(raw));
            }
            shift += 7;
            if shift >= 70 {
                return Err(AvroError::Corrupt("Avro long varint too long"));
            }
        }
    }

    #[inline]
    pub(crate) fn read_bool(&mut self) -> Result<bool, AvroError> {
        match self.read_u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(AvroError::Corrupt("invalid Avro boolean byte")),
        }
    }

    #[inline]
    pub(crate) fn read_f32(&mut self) -> Result<f64, AvroError> {
        let b = self.read_exact(4)?;
        Ok(f64::from(f32::from_le_bytes([b[0], b[1], b[2], b[3]])))
    }

    #[inline]
    pub(crate) fn read_f64(&mut self) -> Result<f64, AvroError> {
        let b = self.read_exact(8)?;
        Ok(f64::from_le_bytes([
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        ]))
    }

    #[inline]
    pub(crate) fn read_bytes(&mut self) -> Result<&'a [u8], AvroError> {
        let len = self.read_i64()?;
        ensure(len >= 0, "negative Avro bytes/string length")?;
        let n = usize::try_from(len).map_err(|_| AvroError::OutOfMemory)?;
        if n > MAX_SCALAR_LEN {
            return Err(AvroError::OutOfMemory);
        }
        self.read_exact(n)
    }

    #[inline]
    pub(crate) fn read_str(&mut self) -> Result<&'a str, AvroError> {
        let b = self.read_bytes()?;
        core::str::from_utf8(b).map_err(|_| AvroError::Corrupt("invalid UTF-8 in Avro string"))
    }

    /// Reads an array/map block count header, validating negative-count byte-size bounds.
    ///
    /// Returns `Ok(None)` on the terminating `0` count, or `Ok(Some((count, block_end)))` where
    /// `block_end` is `Some(end_pos)` if the block included a negative-count byte size.
    fn read_collection_block(&mut self) -> Result<Option<(usize, Option<usize>)>, AvroError> {
        let raw = self.read_i64()?;
        if raw == 0 {
            return Ok(None);
        }
        if raw < 0 {
            let abs = raw.checked_neg().ok_or(AvroError::Corrupt(
                "negative Avro collection count overflow",
            ))?;
            let count = usize::try_from(abs).map_err(|_| AvroError::OutOfMemory)?;
            let byte_len = self.read_i64()?;
            ensure(byte_len >= 0, "negative Avro collection block byte size")?;
            let bl = usize::try_from(byte_len).map_err(|_| AvroError::OutOfMemory)?;
            let end = self
                .pos
                .checked_add(bl)
                .filter(|&e| e <= self.src.len())
                .ok_or(AvroError::Corrupt(
                    "Avro collection block byte size exceeds block",
                ))?;
            Ok(Some((count, Some(end))))
        } else {
            let count = usize::try_from(raw).map_err(|_| AvroError::OutOfMemory)?;
            Ok(Some((count, None)))
        }
    }

    /// Validates and skips a datum without allocating (used for projected-out columns).
    pub(crate) fn skip_value(&mut self, ty: &AvroType, depth: usize) -> Result<(), AvroError> {
        ensure(
            depth <= self.max_depth,
            "Avro datum nesting exceeds max_depth",
        )?;
        match ty {
            AvroType::Null => Ok(()),
            AvroType::Boolean => {
                let _ = self.read_bool()?;
                Ok(())
            }
            AvroType::Int(_) => {
                let _ = self.read_i32()?;
                Ok(())
            }
            AvroType::Long(_) => {
                let _ = self.read_i64()?;
                Ok(())
            }
            AvroType::Float => {
                let _ = self.read_exact(4)?;
                Ok(())
            }
            AvroType::Double => {
                let _ = self.read_exact(8)?;
                Ok(())
            }
            AvroType::Bytes(_) => {
                let _ = self.read_bytes()?;
                Ok(())
            }
            AvroType::String(_) => {
                let _ = self.read_str()?;
                Ok(())
            }
            AvroType::Fixed(f) => {
                let _ = self.read_exact(f.size)?;
                Ok(())
            }
            AvroType::Enum(e) => {
                let idx = self.read_i32()?;
                ensure(
                    idx >= 0 && (idx as usize) < e.symbols.len(),
                    "Avro enum index out of bounds",
                )?;
                Ok(())
            }
            AvroType::Union(bs) => {
                let idx = self.read_i32()?;
                ensure(
                    idx >= 0 && (idx as usize) < bs.len(),
                    "Avro union branch index out of bounds",
                )?;
                self.skip_value(&bs[idx as usize], depth + 1)
            }
            AvroType::Record(r) => {
                for f in &r.fields {
                    self.skip_value(&f.schema, depth + 1)?;
                }
                Ok(())
            }
            AvroType::Array(elem) => {
                while let Some((count, block_end)) = self.read_collection_block()? {
                    let min_el = min_encoded_size(elem, depth + 1, self.max_depth);
                    if let Some(end) = block_end {
                        if let Some(max_c) = (end - self.pos).checked_div(min_el) {
                            ensure(
                                count <= max_c,
                                "Avro array block count exceeds block byte size",
                            )?;
                        } else {
                            self.charge_zero_byte_elems(count)?;
                        }
                        self.pos = end;
                    } else {
                        if let Some(max_c) = self.remaining().checked_div(min_el) {
                            ensure(
                                count <= max_c,
                                "Avro array block count exceeds remaining bytes",
                            )?;
                        } else {
                            self.charge_zero_byte_elems(count)?;
                        }
                        for _ in 0..count {
                            self.skip_value(elem, depth + 1)?;
                        }
                    }
                }
                Ok(())
            }
            AvroType::Map(val) => {
                while let Some((count, block_end)) = self.read_collection_block()? {
                    let min_entry =
                        1usize.saturating_add(min_encoded_size(val, depth + 1, self.max_depth));
                    if let Some(end) = block_end {
                        ensure(
                            count <= (end - self.pos) / min_entry,
                            "Avro map block count exceeds block byte size",
                        )?;
                        self.pos = end;
                    } else {
                        ensure(
                            count <= self.remaining() / min_entry,
                            "Avro map block count exceeds remaining bytes",
                        )?;
                        for _ in 0..count {
                            let _ = self.read_str()?;
                            self.skip_value(val, depth + 1)?;
                        }
                    }
                }
                Ok(())
            }
        }
    }

    /// Reads a datum into a [`ScalarValue`] (used for nested `Struct`/`List`/`Map` and general
    /// `Union` branches).
    pub(crate) fn read_scalar(
        &mut self,
        ty: &AvroType,
        depth: usize,
    ) -> Result<ScalarValue, AvroError> {
        ensure(
            depth <= self.max_depth,
            "Avro datum nesting exceeds max_depth",
        )?;
        match ty {
            AvroType::Null => Ok(ScalarValue::Null),
            AvroType::Boolean => Ok(ScalarValue::Bool(self.read_bool()?)),
            AvroType::Int(Some(AvroLogicalType::Date)) => Ok(ScalarValue::Date32(self.read_i32()?)),
            AvroType::Int(_) => Ok(ScalarValue::Int32(self.read_i32()?)),
            AvroType::Long(Some(AvroLogicalType::TimestampMillis)) => {
                Ok(ScalarValue::Timestamp64 {
                    ticks: self.read_i64()?,
                    unit: TimeUnit::Millisecond,
                    tz_id: TimezoneTable::UTC,
                })
            }
            AvroType::Long(Some(AvroLogicalType::TimestampMicros)) => {
                Ok(ScalarValue::Timestamp64 {
                    ticks: self.read_i64()?,
                    unit: TimeUnit::Microsecond,
                    tz_id: TimezoneTable::UTC,
                })
            }
            AvroType::Long(Some(AvroLogicalType::LocalTimestampMillis)) => {
                Ok(ScalarValue::Timestamp64 {
                    ticks: self.read_i64()?,
                    unit: TimeUnit::Millisecond,
                    tz_id: TimezoneTable::NAIVE,
                })
            }
            AvroType::Long(Some(AvroLogicalType::LocalTimestampMicros)) => {
                Ok(ScalarValue::Timestamp64 {
                    ticks: self.read_i64()?,
                    unit: TimeUnit::Microsecond,
                    tz_id: TimezoneTable::NAIVE,
                })
            }
            AvroType::Long(_) => Ok(ScalarValue::Int64(self.read_i64()?)),
            AvroType::Float => Ok(ScalarValue::Float64(self.read_f32()?)),
            AvroType::Double => Ok(ScalarValue::Float64(self.read_f64()?)),
            AvroType::Bytes(Some(AvroLogicalType::Decimal { precision, scale })) => {
                let raw = self.read_bytes()?;
                let value = decode_decimal_be(raw, *precision)?;
                Ok(ScalarValue::Decimal128 {
                    value,
                    precision: *precision,
                    scale: *scale as i8,
                })
            }
            AvroType::Bytes(_) => Ok(ScalarValue::Binary(self.read_bytes()?.to_vec())),
            AvroType::String(_) => Ok(ScalarValue::Utf8(self.read_str()?.to_string())),
            AvroType::Fixed(f) => {
                let raw = self.read_exact(f.size)?;
                if let Some(AvroLogicalType::Decimal { precision, scale }) = f.logical {
                    let value = decode_decimal_be(raw, precision)?;
                    Ok(ScalarValue::Decimal128 {
                        value,
                        precision,
                        scale: scale as i8,
                    })
                } else {
                    Ok(ScalarValue::Binary(raw.to_vec()))
                }
            }
            AvroType::Enum(e) => {
                let idx = self.read_i32()?;
                ensure(
                    idx >= 0 && (idx as usize) < e.symbols.len(),
                    "Avro enum index out of bounds",
                )?;
                Ok(ScalarValue::Utf8(e.symbols[idx as usize].clone()))
            }
            AvroType::Array(elem) => {
                let mut items = Vec::new();
                while let Some((count, block_end)) = self.read_collection_block()? {
                    let avail = block_end.map_or(self.remaining(), |end| end - self.pos);
                    let min_el = min_encoded_size(elem, depth + 1, self.max_depth);
                    if let Some(max_c) = avail.checked_div(min_el) {
                        ensure(
                            count <= max_c,
                            "Avro array block count exceeds remaining bytes",
                        )?;
                    } else {
                        self.charge_zero_byte_elems(count)?;
                    }
                    items
                        .try_reserve(count)
                        .map_err(|_| AvroError::OutOfMemory)?;
                    if let Some(end) = block_end {
                        let mut sub = AvroCursor::with_zero_byte_budget(
                            &self.src[self.pos..end],
                            self.max_depth,
                            self.zero_byte_elems,
                        );
                        for _ in 0..count {
                            items.push(sub.read_scalar(elem, depth + 1)?);
                        }
                        self.zero_byte_elems = sub.zero_byte_elems;
                        ensure(
                            sub.pos == sub.src.len(),
                            "Avro array negative-count block byte size mismatch",
                        )?;
                        self.pos = end;
                    } else {
                        for _ in 0..count {
                            items.push(self.read_scalar(elem, depth + 1)?);
                        }
                    }
                }
                Ok(ScalarValue::List(items))
            }
            AvroType::Map(val) => {
                let mut entries = Vec::new();
                while let Some((count, block_end)) = self.read_collection_block()? {
                    let avail = block_end.map_or(self.remaining(), |end| end - self.pos);
                    let min_entry =
                        1usize.saturating_add(min_encoded_size(val, depth + 1, self.max_depth));
                    ensure(
                        count <= avail / min_entry,
                        "Avro map block count exceeds remaining bytes",
                    )?;
                    entries
                        .try_reserve(count)
                        .map_err(|_| AvroError::OutOfMemory)?;
                    if let Some(end) = block_end {
                        let mut sub = AvroCursor::with_zero_byte_budget(
                            &self.src[self.pos..end],
                            self.max_depth,
                            self.zero_byte_elems,
                        );
                        for _ in 0..count {
                            let k = sub.read_str()?.to_string();
                            let v = sub.read_scalar(val, depth + 1)?;
                            entries.push(ScalarValue::Struct(vec![
                                (Box::from("key"), ScalarValue::Utf8(k)),
                                (Box::from("value"), v),
                            ]));
                        }
                        self.zero_byte_elems = sub.zero_byte_elems;
                        ensure(
                            sub.pos == sub.src.len(),
                            "Avro map negative-count block byte size mismatch",
                        )?;
                        self.pos = end;
                    } else {
                        for _ in 0..count {
                            let k = self.read_str()?.to_string();
                            let v = self.read_scalar(val, depth + 1)?;
                            entries.push(ScalarValue::Struct(vec![
                                (Box::from("key"), ScalarValue::Utf8(k)),
                                (Box::from("value"), v),
                            ]));
                        }
                    }
                }
                Ok(ScalarValue::List(entries))
            }
            AvroType::Record(r) => {
                let mut fields = Vec::with_capacity(r.fields.len());
                for f in &r.fields {
                    let v = self.read_scalar(&f.schema, depth + 1)?;
                    fields.push((Box::from(f.name.as_str()), v));
                }
                Ok(ScalarValue::Struct(fields))
            }
            AvroType::Union(bs) => {
                let idx = self.read_i32()?;
                ensure(
                    idx >= 0 && (idx as usize) < bs.len(),
                    "Avro union branch index out of bounds",
                )?;
                let branch = &bs[idx as usize];
                if matches!(branch, AvroType::Null) {
                    return Ok(ScalarValue::Null);
                }
                let inner = self.read_scalar(branch, depth + 1)?;
                if ty.as_nullable_union().is_some() || bs.len() == 1 {
                    Ok(inner)
                } else {
                    let mut enc = VariantSubtreeEncoder::new();
                    encode_scalar_into_variant(&mut enc, &inner, 0);
                    let mut meta = Vec::new();
                    let mut val = Vec::new();
                    if !enc.finish_into(&mut meta, &mut val) {
                        return Err(AvroError::Corrupt(
                            "failed to encode Avro union branch into variant",
                        ));
                    }
                    let mut framed = Vec::new();
                    frame_variant_into(&meta, &val, &mut framed);
                    Ok(ScalarValue::Variant(framed))
                }
            }
        }
    }
}

fn encode_variant_raw_into(enc: &mut VariantSubtreeEncoder, meta: &[u8], raw: &[u8], depth: usize) {
    if depth >= 64 {
        enc.mark_failed();
        return;
    }
    match VariantRef::decode(meta, raw) {
        Some(VariantRef::Array(arr)) => {
            if enc.open_container(false) {
                for i in 0..arr.len() {
                    match arr.get_raw(i) {
                        Some(elem) => encode_variant_raw_into(enc, meta, elem, depth + 1),
                        None => {
                            enc.mark_failed();
                            break;
                        }
                    }
                }
                enc.close_container();
            }
        }
        Some(VariantRef::Object(obj)) => {
            if enc.open_container(true) {
                for i in 0..obj.len() {
                    if let (Some(key), Some((_, vraw))) = (obj.get_key_at(i), obj.get_raw_at(i)) {
                        enc.push_key(key);
                        encode_variant_raw_into(enc, meta, vraw, depth + 1);
                    } else {
                        enc.mark_failed();
                        break;
                    }
                }
                enc.close_container();
            }
        }
        Some(_) => enc.push_scalar_with(|out| out.extend_from_slice(raw)),
        None => enc.mark_failed(),
    }
}

fn encode_scalar_into_variant(enc: &mut VariantSubtreeEncoder, val: &ScalarValue, depth: usize) {
    if depth >= 64 {
        enc.mark_failed();
        return;
    }
    match val {
        ScalarValue::Variant(b) => match decode_variant_framed(b) {
            Some((meta, raw)) => encode_variant_raw_into(enc, meta, raw, depth),
            None => enc.mark_failed(),
        },
        ScalarValue::List(items) => {
            if enc.open_container(false) {
                for it in items {
                    encode_scalar_into_variant(enc, it, depth + 1);
                }
                enc.close_container();
            }
        }
        ScalarValue::Struct(fields) => {
            if enc.open_container(true) {
                for (k, v) in fields {
                    enc.push_key(k.as_bytes());
                    encode_scalar_into_variant(enc, v, depth + 1);
                }
                enc.close_container();
            }
        }
        other => {
            let mut ok = true;
            enc.push_scalar_with(|out| {
                ok = variant_enc::encode_value_view(out, other.as_view());
            });
            if !ok {
                enc.mark_failed();
            }
        }
    }
}

/// Byte builder for [`ColumnData::StringView`] backing buffers.
pub(crate) struct BytesColBuilder {
    views: Vec<StringView>,
    buffers: BufferBackingList<'static>,
    pack: Vec<u8>,
    budget: Option<Arc<dyn BudgetAccount>>,
}

impl BytesColBuilder {
    fn new(cap: usize, budget: Option<Arc<dyn BudgetAccount>>) -> Self {
        Self {
            views: Vec::with_capacity(cap),
            buffers: BufferBackingList::Empty,
            pack: Vec::new(),
            budget,
        }
    }

    fn push(&mut self, bytes: &[u8]) -> Result<(), AvroError> {
        if let Some(sv) = StringView::try_new_inline(bytes) {
            self.views.push(sv);
            return Ok(());
        }
        const PACK_LIMIT: usize = 1 << 20;
        if bytes.len() > PACK_LIMIT {
            let next_idx =
                u32::try_from(self.buffers.as_slice().len() + usize::from(!self.pack.is_empty()))
                    .map_err(|_| AvroError::OutOfMemory)?;
            let sv =
                StringView::try_new_outline(bytes, next_idx, 0).ok_or(AvroError::OutOfMemory)?;
            self.flush_pack()?;
            let mut owned = Vec::new();
            owned
                .try_reserve_exact(bytes.len())
                .map_err(|_| AvroError::OutOfMemory)?;
            owned.extend_from_slice(bytes);
            let backing = BufferBacking::from_vec_with_budget(owned, self.budget.as_ref())
                .ok_or(AvroError::OutOfMemory)?;
            let idx = self.buffers.push(backing);
            debug_assert_eq!(idx, next_idx);
            self.views.push(sv);
            return Ok(());
        }
        if !self.pack.is_empty() && self.pack.len().saturating_add(bytes.len()) > PACK_LIMIT {
            self.flush_pack()?;
        }
        let off = u32::try_from(self.pack.len()).map_err(|_| AvroError::OutOfMemory)?;
        self.pack
            .try_reserve(bytes.len())
            .map_err(|_| AvroError::OutOfMemory)?;
        self.pack.extend_from_slice(bytes);
        let buf_idx = self.buffers.as_slice().len() as u32;
        self.views
            .push(StringView::try_new_outline(bytes, buf_idx, off).ok_or(AvroError::OutOfMemory)?);
        Ok(())
    }

    fn push_empty(&mut self) {
        self.views.push(StringView::new_inline(&[]));
    }

    fn flush_pack(&mut self) -> Result<(), AvroError> {
        if !self.pack.is_empty() {
            let data = core::mem::take(&mut self.pack);
            let backing = BufferBacking::from_vec_with_budget(data, self.budget.as_ref())
                .ok_or(AvroError::OutOfMemory)?;
            self.buffers.push(backing);
        }
        Ok(())
    }

    fn finish(
        mut self,
        lt: LogicalType,
        validity: Option<ValidityBitmap>,
    ) -> Result<ColumnVector<'static>, AvroError> {
        self.flush_pack()?;
        Ok(ColumnVector::with_validity(
            lt,
            ColumnData::StringView {
                views: self.views,
                buffers: self.buffers,
            },
            validity,
        ))
    }
}

/// Typed per-column accumulator guaranteeing every emitted `VectorBatch` strictly matches the
/// declared [`LogicalType`].
pub(crate) enum ColBuilder {
    Null {
        len: usize,
    },
    Bool {
        vals: Vec<u8>,
        val: ValidityBitmap,
        has_null: bool,
        lease: BudgetLease,
    },
    I32 {
        lt: LogicalType,
        vals: Vec<i32>,
        val: ValidityBitmap,
        has_null: bool,
        lease: BudgetLease,
    },
    I64 {
        lt: LogicalType,
        vals: Vec<i64>,
        val: ValidityBitmap,
        has_null: bool,
        lease: BudgetLease,
    },
    F64 {
        vals: Vec<f64>,
        val: ValidityBitmap,
        has_null: bool,
        lease: BudgetLease,
    },
    DecI32 {
        lt: LogicalType,
        prec: u8,
        vals: Vec<i32>,
        val: ValidityBitmap,
        has_null: bool,
        lease: BudgetLease,
    },
    DecI64 {
        lt: LogicalType,
        prec: u8,
        vals: Vec<i64>,
        val: ValidityBitmap,
        has_null: bool,
        lease: BudgetLease,
    },
    DecI128 {
        lt: LogicalType,
        prec: u8,
        vals: Vec<i128>,
        val: ValidityBitmap,
        has_null: bool,
        lease: BudgetLease,
    },
    Str {
        lt: LogicalType,
        buf: BytesColBuilder,
        val: ValidityBitmap,
        has_null: bool,
    },
    Variant {
        col: VariantColumn<'static>,
        val: ValidityBitmap,
        has_null: bool,
        pack: Vec<u8>,
        budget: Option<Arc<dyn BudgetAccount>>,
    },
    Generic {
        lt: LogicalType,
        scalars: Vec<ScalarValue>,
        lease: BudgetLease,
    },
}

impl ColBuilder {
    pub(crate) fn new(
        ty: &AvroType,
        cap: usize,
        budget: Option<Arc<dyn BudgetAccount>>,
    ) -> Result<Self, AvroError> {
        let lt = ty.logical_type();
        let inner = ty.as_nullable_union().map_or(ty, |(_, t)| t);
        let bm_bytes = cap.div_ceil(64).saturating_mul(8);
        let make_lease = |elem_sz: usize, extra: usize| -> Result<BudgetLease, AvroError> {
            let need = cap
                .checked_mul(elem_sz)
                .and_then(|n| n.checked_add(extra))
                .ok_or(AvroError::OutOfMemory)?;
            let mut lease = BudgetLease::new(budget.as_ref());
            lease.grow(need)?;
            Ok(lease)
        };
        Ok(match (&lt, inner) {
            (LogicalType::Null, AvroType::Null) => Self::Null { len: 0 },
            (LogicalType::Bool, AvroType::Boolean) => {
                let lease = make_lease(1, bm_bytes)?;
                let mut vals = Vec::new();
                vals.try_reserve_exact(cap)
                    .map_err(|_| AvroError::OutOfMemory)?;
                Self::Bool {
                    vals,
                    val: ValidityBitmap::with_capacity(cap),
                    has_null: false,
                    lease,
                }
            }
            (LogicalType::Int32 | LogicalType::Date32, AvroType::Int(_)) => {
                let lease = make_lease(4, bm_bytes)?;
                let mut vals = Vec::new();
                vals.try_reserve_exact(cap)
                    .map_err(|_| AvroError::OutOfMemory)?;
                Self::I32 {
                    lt,
                    vals,
                    val: ValidityBitmap::with_capacity(cap),
                    has_null: false,
                    lease,
                }
            }
            (LogicalType::Int64 | LogicalType::Timestamp64 { .. }, AvroType::Long(_)) => {
                let lease = make_lease(8, bm_bytes)?;
                let mut vals = Vec::new();
                vals.try_reserve_exact(cap)
                    .map_err(|_| AvroError::OutOfMemory)?;
                Self::I64 {
                    lt,
                    vals,
                    val: ValidityBitmap::with_capacity(cap),
                    has_null: false,
                    lease,
                }
            }
            (LogicalType::Float64, AvroType::Float | AvroType::Double) => {
                let lease = make_lease(8, bm_bytes)?;
                let mut vals = Vec::new();
                vals.try_reserve_exact(cap)
                    .map_err(|_| AvroError::OutOfMemory)?;
                Self::F64 {
                    vals,
                    val: ValidityBitmap::with_capacity(cap),
                    has_null: false,
                    lease,
                }
            }
            (LogicalType::Decimal { precision, .. }, AvroType::Bytes(_) | AvroType::Fixed(_)) => {
                let prec = *precision;
                if prec <= 9 {
                    let lease = make_lease(4, bm_bytes)?;
                    let mut vals = Vec::new();
                    vals.try_reserve_exact(cap)
                        .map_err(|_| AvroError::OutOfMemory)?;
                    Self::DecI32 {
                        lt,
                        prec,
                        vals,
                        val: ValidityBitmap::with_capacity(cap),
                        has_null: false,
                        lease,
                    }
                } else if prec <= 18 {
                    let lease = make_lease(8, bm_bytes)?;
                    let mut vals = Vec::new();
                    vals.try_reserve_exact(cap)
                        .map_err(|_| AvroError::OutOfMemory)?;
                    Self::DecI64 {
                        lt,
                        prec,
                        vals,
                        val: ValidityBitmap::with_capacity(cap),
                        has_null: false,
                        lease,
                    }
                } else {
                    let lease = make_lease(16, bm_bytes)?;
                    let mut vals = Vec::new();
                    vals.try_reserve_exact(cap)
                        .map_err(|_| AvroError::OutOfMemory)?;
                    Self::DecI128 {
                        lt,
                        prec,
                        vals,
                        val: ValidityBitmap::with_capacity(cap),
                        has_null: false,
                        lease,
                    }
                }
            }
            (
                LogicalType::Utf8 | LogicalType::Binary,
                AvroType::String(_) | AvroType::Bytes(_) | AvroType::Enum(_) | AvroType::Fixed(_),
            ) => Self::Str {
                lt,
                buf: BytesColBuilder::new(cap, budget),
                val: ValidityBitmap::with_capacity(cap),
                has_null: false,
            },
            (LogicalType::Variant, _) => Self::Variant {
                col: VariantColumn::new(),
                val: ValidityBitmap::with_capacity(cap),
                has_null: false,
                pack: Vec::new(),
                budget,
            },
            _ => {
                let lease = make_lease(core::mem::size_of::<ScalarValue>(), 0)?;
                let mut scalars = Vec::new();
                scalars
                    .try_reserve_exact(cap)
                    .map_err(|_| AvroError::OutOfMemory)?;
                Self::Generic { lt, scalars, lease }
            }
        })
    }

    pub(crate) fn push_datum_with_scratch(
        &mut self,
        cur: &mut AvroCursor<'_>,
        ty: &AvroType,
        null_idx: Option<u8>,
        enc: &mut VariantSubtreeEncoder,
        meta_scratch: &mut Vec<u8>,
        payload_scratch: &mut Vec<u8>,
    ) -> Result<(), AvroError> {
        let (is_null, eff_ty) = if let Some(nidx) = null_idx {
            let AvroType::Union(bs) = ty else {
                return Err(AvroError::Corrupt("expected nullable union"));
            };
            let idx = cur.read_i32()?;
            ensure(
                idx == 0 || idx == 1,
                "Avro nullable union index out of range",
            )?;
            let inner = &bs[(1 - nidx) as usize];
            (idx == i32::from(nidx), inner)
        } else {
            (false, ty)
        };

        if is_null {
            match self {
                Self::Null { len } => *len += 1,
                Self::Bool {
                    vals,
                    val,
                    has_null,
                    ..
                } => {
                    vals.push(0);
                    val.push(false);
                    *has_null = true;
                }
                Self::I32 {
                    vals,
                    val,
                    has_null,
                    ..
                }
                | Self::DecI32 {
                    vals,
                    val,
                    has_null,
                    ..
                } => {
                    vals.push(0);
                    val.push(false);
                    *has_null = true;
                }
                Self::I64 {
                    vals,
                    val,
                    has_null,
                    ..
                }
                | Self::DecI64 {
                    vals,
                    val,
                    has_null,
                    ..
                } => {
                    vals.push(0);
                    val.push(false);
                    *has_null = true;
                }
                Self::DecI128 {
                    vals,
                    val,
                    has_null,
                    ..
                } => {
                    vals.push(0);
                    val.push(false);
                    *has_null = true;
                }
                Self::F64 {
                    vals,
                    val,
                    has_null,
                    ..
                } => {
                    vals.push(0.0);
                    val.push(false);
                    *has_null = true;
                }
                Self::Str {
                    buf, val, has_null, ..
                } => {
                    buf.push_empty();
                    val.push(false);
                    *has_null = true;
                }
                Self::Variant {
                    col, val, has_null, ..
                } => {
                    col.metadata.push_row_meta(
                        col.values.len(),
                        &crate::model::columnar::VARIANT_EMPTY_METADATA,
                    );
                    col.values.push(VariantColumn::null_view());
                    val.push(false);
                    *has_null = true;
                }
                Self::Generic { scalars, .. } => scalars.push(ScalarValue::Null),
            }
            return Ok(());
        }

        match self {
            Self::Null { len } => *len += 1,
            Self::Bool { vals, val, .. } => {
                vals.push(u8::from(cur.read_bool()?));
                val.push(true);
            }
            Self::I32 { vals, val, .. } => {
                vals.push(cur.read_i32()?);
                val.push(true);
            }
            Self::I64 { vals, val, .. } => {
                vals.push(cur.read_i64()?);
                val.push(true);
            }
            Self::F64 { vals, val, .. } => {
                let v = match eff_ty {
                    AvroType::Float => cur.read_f32()?,
                    _ => cur.read_f64()?,
                };
                vals.push(v);
                val.push(true);
            }
            Self::DecI32 {
                prec, vals, val, ..
            } => {
                let raw = match eff_ty {
                    AvroType::Fixed(f) => cur.read_exact(f.size)?,
                    _ => cur.read_bytes()?,
                };
                vals.push(decode_decimal_be(raw, *prec)? as i32);
                val.push(true);
            }
            Self::DecI64 {
                prec, vals, val, ..
            } => {
                let raw = match eff_ty {
                    AvroType::Fixed(f) => cur.read_exact(f.size)?,
                    _ => cur.read_bytes()?,
                };
                vals.push(decode_decimal_be(raw, *prec)? as i64);
                val.push(true);
            }
            Self::DecI128 {
                prec, vals, val, ..
            } => {
                let raw = match eff_ty {
                    AvroType::Fixed(f) => cur.read_exact(f.size)?,
                    _ => cur.read_bytes()?,
                };
                vals.push(decode_decimal_be(raw, *prec)?);
                val.push(true);
            }
            Self::Str { buf, val, .. } => {
                match eff_ty {
                    AvroType::String(_) => {
                        let s = cur.read_str()?;
                        buf.push(s.as_bytes())?;
                    }
                    AvroType::Bytes(_) => {
                        let b = cur.read_bytes()?;
                        buf.push(b)?;
                    }
                    AvroType::Fixed(f) => {
                        let b = cur.read_exact(f.size)?;
                        buf.push(b)?;
                    }
                    AvroType::Enum(e) => {
                        let idx = cur.read_i32()?;
                        ensure(
                            idx >= 0 && (idx as usize) < e.symbols.len(),
                            "Avro enum index out of bounds",
                        )?;
                        buf.push(e.symbols[idx as usize].as_bytes())?;
                    }
                    _ => {
                        return Err(AvroError::Corrupt(
                            "unexpected Avro type for string builder",
                        ));
                    }
                }
                val.push(true);
            }
            Self::Variant {
                col,
                val,
                has_null,
                pack,
                budget,
            } => {
                let AvroType::Union(bs) = eff_ty else {
                    return Err(AvroError::Corrupt("expected union for variant builder"));
                };
                let idx = cur.read_i32()?;
                ensure(
                    idx >= 0 && (idx as usize) < bs.len(),
                    "Avro union branch index out of bounds",
                )?;
                let branch = &bs[idx as usize];
                if matches!(branch, AvroType::Null) {
                    col.metadata.push_row_meta(
                        col.values.len(),
                        &crate::model::columnar::VARIANT_EMPTY_METADATA,
                    );
                    col.values.push(VariantColumn::null_view());
                    val.push(false);
                    *has_null = true;
                } else {
                    let s = cur.read_scalar(branch, 1)?;
                    enc.reset(false);
                    encode_scalar_into_variant(enc, &s, 0);
                    meta_scratch.clear();
                    payload_scratch.clear();
                    if !enc.finish_into(meta_scratch, payload_scratch) {
                        return Err(AvroError::Corrupt(
                            "failed to encode Avro union branch into variant",
                        ));
                    }
                    col.metadata
                        .push_row_meta(col.values.len(), meta_scratch.as_slice());
                    let sv = if let Some(inline) = StringView::try_new_inline(payload_scratch) {
                        inline
                    } else {
                        const PACK_LIMIT: usize = 1 << 20;
                        if payload_scratch.len() > PACK_LIMIT {
                            let next_idx = u32::try_from(
                                col.buffers.as_slice().len() + usize::from(!pack.is_empty()),
                            )
                            .map_err(|_| AvroError::OutOfMemory)?;
                            let sv = StringView::try_new_outline(payload_scratch, next_idx, 0)
                                .ok_or(AvroError::OutOfMemory)?;
                            if !pack.is_empty() {
                                let flushed = core::mem::take(pack);
                                let backing =
                                    BufferBacking::from_vec_with_budget(flushed, budget.as_ref())
                                        .ok_or(AvroError::OutOfMemory)?;
                                col.buffers.push(backing);
                            }
                            let mut owned = Vec::new();
                            owned
                                .try_reserve_exact(payload_scratch.len())
                                .map_err(|_| AvroError::OutOfMemory)?;
                            owned.extend_from_slice(payload_scratch);
                            let backing =
                                BufferBacking::from_vec_with_budget(owned, budget.as_ref())
                                    .ok_or(AvroError::OutOfMemory)?;
                            let idx = col.buffers.push(backing);
                            debug_assert_eq!(idx, next_idx);
                            sv
                        } else {
                            if !pack.is_empty()
                                && pack.len().saturating_add(payload_scratch.len()) > PACK_LIMIT
                            {
                                let flushed = core::mem::take(pack);
                                let backing =
                                    BufferBacking::from_vec_with_budget(flushed, budget.as_ref())
                                        .ok_or(AvroError::OutOfMemory)?;
                                col.buffers.push(backing);
                            }
                            let off =
                                u32::try_from(pack.len()).map_err(|_| AvroError::OutOfMemory)?;
                            pack.try_reserve(payload_scratch.len())
                                .map_err(|_| AvroError::OutOfMemory)?;
                            pack.extend_from_slice(payload_scratch);
                            let bidx = col.buffers.as_slice().len() as u32;
                            StringView::try_new_outline(payload_scratch, bidx, off)
                                .ok_or(AvroError::OutOfMemory)?
                        }
                    };
                    col.values.push(sv);
                    val.push(true);
                }
            }
            Self::Generic { scalars, .. } => {
                scalars.push(cur.read_scalar(eff_ty, 0)?);
            }
        }
        Ok(())
    }

    pub(crate) fn finish(self) -> Result<ColumnVector<'static>, AvroError> {
        match self {
            Self::Null { len } => Ok(ColumnVector::with_validity(
                LogicalType::Null,
                ColumnData::Constant {
                    value: ScalarValue::Null,
                    len,
                },
                (len > 0).then(|| ValidityBitmap::all_null(len)),
            )),
            Self::Bool {
                vals,
                val,
                has_null,
                lease,
            } => {
                drop(lease);
                Ok(ColumnVector::with_validity(
                    LogicalType::Bool,
                    ColumnData::FlatBool(vals),
                    has_null.then_some(val),
                ))
            }
            Self::I32 {
                lt,
                vals,
                val,
                has_null,
                lease,
            } => {
                drop(lease);
                Ok(ColumnVector::with_validity(
                    lt,
                    ColumnData::FlatI32(vals),
                    has_null.then_some(val),
                ))
            }
            Self::I64 {
                lt,
                vals,
                val,
                has_null,
                lease,
            } => {
                drop(lease);
                Ok(ColumnVector::with_validity(
                    lt,
                    ColumnData::FlatI64(vals),
                    has_null.then_some(val),
                ))
            }
            Self::F64 {
                vals,
                val,
                has_null,
                lease,
            } => {
                drop(lease);
                Ok(ColumnVector::with_validity(
                    LogicalType::Float64,
                    ColumnData::FlatF64(vals),
                    has_null.then_some(val),
                ))
            }
            Self::DecI32 {
                lt,
                vals,
                val,
                has_null,
                lease,
                ..
            } => {
                drop(lease);
                Ok(ColumnVector::with_validity(
                    lt,
                    ColumnData::FlatI32(vals),
                    has_null.then_some(val),
                ))
            }
            Self::DecI64 {
                lt,
                vals,
                val,
                has_null,
                lease,
                ..
            } => {
                drop(lease);
                Ok(ColumnVector::with_validity(
                    lt,
                    ColumnData::FlatI64(vals),
                    has_null.then_some(val),
                ))
            }
            Self::DecI128 {
                lt,
                vals,
                val,
                has_null,
                lease,
                ..
            } => {
                drop(lease);
                Ok(ColumnVector::with_validity(
                    lt,
                    ColumnData::FlatI128(vals),
                    has_null.then_some(val),
                ))
            }
            Self::Str {
                lt,
                buf,
                val,
                has_null,
            } => buf.finish(lt, has_null.then_some(val)),
            Self::Variant {
                mut col,
                val,
                has_null,
                pack,
                budget,
            } => {
                if !pack.is_empty() {
                    let backing = BufferBacking::from_vec_with_budget(pack, budget.as_ref())
                        .ok_or(AvroError::OutOfMemory)?;
                    col.buffers.push(backing);
                }
                Ok(ColumnVector::with_validity(
                    LogicalType::Variant,
                    ColumnData::Variant(Box::new(col)),
                    has_null.then_some(val),
                ))
            }
            Self::Generic {
                lt, scalars, lease, ..
            } => {
                drop(lease);
                ColumnVector::try_from_scalars(lt, &scalars).ok_or(AvroError::OutOfMemory)
            }
        }
    }
}
