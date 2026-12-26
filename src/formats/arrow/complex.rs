//! Complex Arrow IPC type codecs (`Decimal256`, `Union`, `RunEndEncoded`) with strict anti-DoS
//! bounds (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec::Vec;

use crate::model::columnar::{
    BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnVector, DictKeys,
    LogicalType, MAX_BUFFER_CHUNK_BYTES, ScalarValue, StringView, TimeUnit, TimezoneTable,
    VARIANT_EMPTY_METADATA, ValidityBitmap, VariantColumn, VariantMeta, VariantRef,
    VariantSubtreeEncoder, pack_variant_view, variant_enc,
};

use super::{ArrowError, ArrowField, ArrowType, ArrowUnionMode, MAX_NESTING_DEPTH, ensure};

#[inline]
fn bad(m: &'static str) -> ArrowError {
    ArrowError::Corrupt(m)
}

#[inline]
fn reserve_exact<T>(v: &mut Vec<T>, n: usize) -> Result<(), ArrowError> {
    v.try_reserve_exact(n).map_err(|_| ArrowError::OutOfMemory)
}

// ---------------------------------------------------------------------------
// Decimal256 (32-byte little-endian signed two's complement)
// ---------------------------------------------------------------------------

/// Converts a 32-byte little-endian two's complement signed 256-bit integer to `i128` iff it fits
/// losslessly in signed 128-bit range.
#[inline]
pub(crate) fn i256_to_i128(le: &[u8; 32]) -> Option<i128> {
    let neg = (le[31] & 0x80) != 0;
    let fill = if neg { 0xFFu8 } else { 0x00u8 };
    if le[16..32].iter().all(|&b| b == fill) && ((le[15] & 0x80) != 0) == neg {
        Some(i128::from_le_bytes(le[0..16].try_into().unwrap()))
    } else {
        None
    }
}

#[inline]
fn i256_to_sign_mag(le: &[u8; 32]) -> (bool, [u32; 8]) {
    let neg = (le[31] & 0x80) != 0;
    let mut limbs = [0u32; 8];
    for (i, ch) in le.as_chunks::<4>().0.iter().enumerate() {
        limbs[i] = u32::from_le_bytes(*ch);
    }
    if neg {
        let mut carry = 1u64;
        for limb in &mut limbs {
            let sum = u64::from(!*limb) + carry;
            *limb = sum as u32;
            carry = sum >> 32;
        }
    }
    (neg, limbs)
}

#[inline]
fn sign_mag_to_i256(neg: bool, mut limbs: [u32; 8]) -> Result<[u8; 32], ArrowError> {
    let is_zero = limbs == [0u32; 8];
    if !is_zero {
        if neg {
            let max_neg_ok =
                limbs[7] < 0x8000_0000 || (limbs[7] == 0x8000_0000 && limbs[..7] == [0u32; 7]);
            if !max_neg_ok {
                return Err(ArrowError::InvalidArgument("Decimal256 overflow"));
            }
            let mut carry = 1u64;
            for limb in &mut limbs {
                let sum = u64::from(!*limb) + carry;
                *limb = sum as u32;
                carry = sum >> 32;
            }
        } else if limbs[7] >= 0x8000_0000 {
            return Err(ArrowError::InvalidArgument("Decimal256 overflow"));
        }
    }
    let mut out = [0u8; 32];
    for (i, &limb) in limbs.iter().enumerate() {
        out[i * 4..i * 4 + 4].copy_from_slice(&limb.to_le_bytes());
    }
    Ok(out)
}

#[inline]
fn div_rem_u256_u32(limbs: &mut [u32; 8], d: u32) -> u32 {
    let d64 = u64::from(d);
    let mut rem = 0u64;
    for limb in limbs.iter_mut().rev() {
        let cur = (rem << 32) | u64::from(*limb);
        *limb = (cur / d64) as u32;
        rem = cur % d64;
    }
    rem as u32
}

#[inline]
fn mul_add_u256(limbs: &mut [u32; 8], mul: u32, add: u32) -> bool {
    let mut carry = u64::from(add);
    for limb in limbs.iter_mut() {
        let prod = u64::from(*limb) * u64::from(mul) + carry;
        *limb = prod as u32;
        carry = prod >> 32;
    }
    carry == 0
}

/// Formats a 32-byte little-endian signed two's complement integer with `scale` into an exact
/// base-10 decimal ASCII string.
pub(crate) fn i256_format_decimal(le: &[u8; 32], scale: i8) -> String {
    let (neg, mut mag) = i256_to_sign_mag(le);
    if mag == [0u32; 8] {
        if scale > 0 {
            let mut s = String::with_capacity(2 + scale as usize);
            s.push_str("0.");
            for _ in 0..scale as usize {
                s.push('0');
            }
            return s;
        }
        return String::from("0");
    }
    let mut chunks = [0u32; 10];
    let mut n_chunks = 0usize;
    while mag != [0u32; 8] {
        chunks[n_chunks] = div_rem_u256_u32(&mut mag, 1_000_000_000);
        n_chunks += 1;
    }
    let mut digits = String::with_capacity(n_chunks * 9);
    for i in (0..n_chunks).rev() {
        let c = chunks[i];
        if i + 1 == n_chunks {
            push_u32_unpadded(&mut digits, c);
        } else {
            push_u32_padded9(&mut digits, c);
        }
    }
    let mut out = String::with_capacity(digits.len() + 4 + scale.unsigned_abs() as usize);
    if neg {
        out.push('-');
    }
    if scale == 0 {
        out.push_str(&digits);
    } else if scale < 0 {
        out.push_str(&digits);
        for _ in 0..(-i32::from(scale)) as usize {
            out.push('0');
        }
    } else {
        let sc = scale as usize;
        if digits.len() <= sc {
            out.push_str("0.");
            for _ in 0..(sc - digits.len()) {
                out.push('0');
            }
            out.push_str(&digits);
        } else {
            let split = digits.len() - sc;
            out.push_str(&digits[..split]);
            out.push('.');
            out.push_str(&digits[split..]);
        }
    }
    out
}

#[inline]
fn push_u32_unpadded(out: &mut String, mut v: u32) {
    let mut buf = [0u8; 10];
    let mut i = 10usize;
    loop {
        i -= 1;
        buf[i] = b'0' + (v % 10) as u8;
        v /= 10;
        if v == 0 {
            break;
        }
    }
    out.push_str(core::str::from_utf8(&buf[i..]).unwrap());
}

#[inline]
fn push_u32_padded9(out: &mut String, mut v: u32) {
    let mut buf = [b'0'; 9];
    for i in (0..9).rev() {
        buf[i] = b'0' + (v % 10) as u8;
        v /= 10;
    }
    out.push_str(core::str::from_utf8(&buf).unwrap());
}

/// Encodes a 256-bit decimal losslessly into Parquet VARIANT v1 bytes:
/// uses `Decimal16` when the unscaled value fits in `i128` and `0 <= scale <= 38`,
/// otherwise encodes the exact lossless base-10 decimal string.
pub(crate) fn encode_decimal256_variant(le: &[u8; 32], scale: i8, out: &mut Vec<u8>) {
    if let Some(v) = i256_to_i128(le)
        && (0..=38).contains(&scale)
    {
        variant_enc::encode_decimal16(out, v, scale);
    } else {
        let s = i256_format_decimal(le, scale);
        variant_enc::encode_str(out, s.as_bytes());
    }
}

/// Parses an exact base-10 decimal ASCII string into a 32-byte LE two's complement integer scaled
/// to `target_scale`.
pub(crate) fn parse_decimal_to_i256(s: &str, target_scale: i8) -> Result<[u8; 32], ArrowError> {
    let bytes = s.as_bytes();
    if bytes.is_empty() {
        return Err(ArrowError::InvalidArgument("empty Decimal256 string"));
    }
    let (neg, rest) = match bytes[0] {
        b'-' => (true, &bytes[1..]),
        b'+' => (false, &bytes[1..]),
        _ => (false, bytes),
    };
    let (int_part, frac_part) = match rest.iter().position(|&b| b == b'.') {
        Some(dot) => (&rest[..dot], &rest[dot + 1..]),
        None => (rest, &[][..]),
    };
    if (int_part.is_empty() && frac_part.is_empty())
        || !int_part.iter().all(u8::is_ascii_digit)
        || !frac_part.iter().all(u8::is_ascii_digit)
    {
        return Err(ArrowError::InvalidArgument("invalid Decimal256 string"));
    }
    let src_scale =
        i32::try_from(frac_part.len()).map_err(|_| ArrowError::InvalidArgument("Decimal256"))?;
    let diff = i32::from(target_scale) - src_scale;
    let mut digits = Vec::with_capacity(int_part.len() + frac_part.len());
    digits.extend_from_slice(int_part);
    digits.extend_from_slice(frac_part);
    if diff < 0 {
        let drop = (-diff) as usize;
        if drop >= digits.len() {
            if digits.iter().any(|&d| d != b'0') {
                return Err(ArrowError::InvalidArgument("Decimal256 scale truncation"));
            }
            digits.clear();
        } else {
            let cut = digits.len() - drop;
            if digits[cut..].iter().any(|&d| d != b'0') {
                return Err(ArrowError::InvalidArgument("Decimal256 scale truncation"));
            }
            digits.truncate(cut);
        }
    }
    let mut limbs = [0u32; 8];
    for &d in &digits {
        if !mul_add_u256(&mut limbs, 10, u32::from(d - b'0')) {
            return Err(ArrowError::InvalidArgument("Decimal256 overflow"));
        }
    }
    if diff > 0 && limbs != [0u32; 8] {
        for _ in 0..diff as usize {
            if !mul_add_u256(&mut limbs, 10, 0) {
                return Err(ArrowError::InvalidArgument("Decimal256 overflow"));
            }
        }
    }
    sign_mag_to_i256(neg, limbs)
}

/// Rescales an `i128` decimal value from `src_scale` to `dst_scale` into a 32-byte LE signed
/// 256-bit integer.
pub(crate) fn rescale_i128_to_i256(
    val: i128,
    src_scale: i8,
    dst_scale: i8,
) -> Result<[u8; 32], ArrowError> {
    let neg = val < 0;
    let mag128 = val.unsigned_abs();
    let mut limbs = [
        mag128 as u32,
        (mag128 >> 32) as u32,
        (mag128 >> 64) as u32,
        (mag128 >> 96) as u32,
        0,
        0,
        0,
        0,
    ];
    let diff = i32::from(dst_scale) - i32::from(src_scale);
    if diff > 0 && limbs != [0u32; 8] {
        for _ in 0..diff as usize {
            if !mul_add_u256(&mut limbs, 10, 0) {
                return Err(ArrowError::InvalidArgument("Decimal256 overflow"));
            }
        }
    } else if diff < 0 && limbs != [0u32; 8] {
        for _ in 0..(-diff) as usize {
            if div_rem_u256_u32(&mut limbs, 10) != 0 {
                return Err(ArrowError::InvalidArgument("Decimal256 scale truncation"));
            }
        }
    }
    sign_mag_to_i256(neg, limbs)
}

/// Converts row `row` of `col` into a 32-byte LE two's complement `Decimal256` payload at `scale`.
pub(crate) fn scalar_to_decimal256(
    col: &ColumnVector<'_>,
    row: usize,
    scale: i8,
) -> Result<[u8; 32], ArrowError> {
    if !col.is_valid(row) {
        return Ok([0u8; 32]);
    }
    if let ColumnData::Variant(vc) = &col.data {
        let Some(vr) = vc.value_ref(row) else {
            return Ok([0u8; 32]);
        };
        return match vr {
            VariantRef::Null => Ok([0u8; 32]),
            VariantRef::Str(b) => {
                let s = core::str::from_utf8(b)
                    .map_err(|_| ArrowError::InvalidArgument("Decimal256 non-UTF8 string"))?;
                parse_decimal_to_i256(s, scale)
            }
            other => match other.as_decimal() {
                Some((v, ss)) => rescale_i128_to_i256(v, ss, scale),
                None => Err(ArrowError::InvalidArgument(
                    "Decimal256 incompatible variant",
                )),
            },
        };
    }
    match col.slice_row_typed_scalar(row) {
        ScalarValue::Null | ScalarValue::Absent => Ok([0u8; 32]),
        ScalarValue::Decimal128 {
            value,
            scale: src_scale,
            ..
        } => rescale_i128_to_i256(value, src_scale, scale),
        ScalarValue::Int128(v) => rescale_i128_to_i256(v, 0, scale),
        ScalarValue::Int64(v) => rescale_i128_to_i256(i128::from(v), 0, scale),
        ScalarValue::Int32(v) => rescale_i128_to_i256(i128::from(v), 0, scale),
        ScalarValue::UInt64(v) => rescale_i128_to_i256(i128::from(v), 0, scale),
        ScalarValue::Utf8(s) => parse_decimal_to_i256(&s, scale),
        _ => Err(ArrowError::InvalidArgument(
            "Decimal256 incompatible scalar",
        )),
    }
}

// ---------------------------------------------------------------------------
// Union (Sparse and Dense)
// ---------------------------------------------------------------------------

/// Validates that `type_ids` has `n_children` unique entries in `0..=127`.
pub(crate) fn validate_union_type_ids(ids: &[i32], n_children: usize) -> Result<(), ArrowError> {
    ensure(
        ids.len() == n_children && n_children <= 128,
        "Union typeIds",
    )?;
    let mut seen = [false; 128];
    for &id in ids {
        ensure((0..=127).contains(&id), "Union typeId out of range")?;
        let slot = id as usize;
        ensure(!seen[slot], "duplicate Union typeId")?;
        seen[slot] = true;
    }
    Ok(())
}

/// Resolves optional `type_ids` (defaulting to `0..n_children` when empty) and validates bounds.
pub(crate) fn resolve_union_type_ids(
    ids: &[i32],
    n_children: usize,
) -> Result<Vec<i32>, ArrowError> {
    if ids.is_empty() && n_children > 0 {
        ensure(n_children <= 128, "Union child count")?;
        Ok((0..n_children as i32).collect())
    } else {
        validate_union_type_ids(ids, n_children)?;
        Ok(ids.to_vec())
    }
}

fn encode_variant_raw_into(
    enc: &mut VariantSubtreeEncoder,
    meta: &[u8],
    raw: &[u8],
    depth: u8,
) -> Result<(), ArrowError> {
    ensure(depth <= MAX_NESTING_DEPTH, "Variant depth exceeded")?;
    match VariantRef::decode(meta, raw) {
        Some(VariantRef::Array(arr)) => {
            if !enc.open_container(false) {
                return Err(bad("Variant container depth"));
            }
            for i in 0..arr.len() {
                match arr.get_raw(i) {
                    Some(e) => encode_variant_raw_into(enc, meta, e, depth + 1)?,
                    None => {
                        enc.push_scalar_with(variant_enc::encode_null);
                    }
                }
            }
            enc.close_container();
        }
        Some(VariantRef::Object(obj)) => {
            if !enc.open_container(true) {
                return Err(bad("Variant container depth"));
            }
            for i in 0..obj.len() {
                if let (Some(k), Some((_, vr))) = (obj.get_key_at(i), obj.get_raw_at(i)) {
                    enc.push_key(k);
                    encode_variant_raw_into(enc, meta, vr, depth + 1)?;
                }
            }
            enc.close_container();
        }
        Some(_) => {
            enc.push_scalar_with(|o| o.extend_from_slice(raw));
        }
        None => {
            enc.push_scalar_with(variant_enc::encode_null);
        }
    }
    Ok(())
}

fn encode_scalar_into_subtree(
    enc: &mut VariantSubtreeEncoder,
    sv: &ScalarValue,
    depth: u8,
) -> Result<(), ArrowError> {
    ensure(depth <= MAX_NESTING_DEPTH, "Union nesting depth exceeded")?;
    match sv {
        ScalarValue::Null | ScalarValue::Absent => {
            enc.push_scalar_with(variant_enc::encode_null);
        }
        ScalarValue::Bool(b) => {
            enc.push_scalar_with(|o| variant_enc::encode_bool(o, *b));
        }
        ScalarValue::Int32(v) => {
            enc.push_scalar_with(|o| variant_enc::encode_i32(o, *v));
        }
        ScalarValue::Int64(v) => {
            enc.push_scalar_with(|o| variant_enc::encode_i64(o, *v));
        }
        ScalarValue::UInt64(v) => {
            enc.push_scalar_with(|o| match i64::try_from(*v) {
                Ok(n) => variant_enc::encode_i64(o, n),
                Err(_) => variant_enc::encode_decimal16(o, i128::from(*v), 0),
            });
        }
        ScalarValue::Int128(v) => {
            enc.push_scalar_with(|o| variant_enc::encode_decimal16(o, *v, 0));
        }
        ScalarValue::Decimal128 {
            value,
            precision,
            scale,
        } => {
            enc.push_scalar_with(|o| variant_enc::encode_decimal(o, *value, *precision, *scale));
        }
        ScalarValue::Date32(d) => {
            enc.push_scalar_with(|o| variant_enc::encode_date32(o, *d));
        }
        ScalarValue::Timestamp64 { ticks, tz_id, unit } => {
            enc.push_scalar_with(|o| {
                if !variant_enc::encode_timestamp64(o, *ticks, *tz_id, *unit) {
                    variant_enc::encode_i64(o, *ticks);
                }
            });
        }
        ScalarValue::Float64(f) => {
            enc.push_scalar_with(|o| variant_enc::encode_f64(o, *f));
        }
        ScalarValue::Utf8(s) => {
            enc.push_scalar_with(|o| variant_enc::encode_str(o, s.as_bytes()));
        }
        ScalarValue::Binary(b) => {
            enc.push_scalar_with(|o| variant_enc::encode_binary(o, b));
        }
        ScalarValue::Variant(framed) => match sv.variant_parts() {
            Some((meta, raw)) => encode_variant_raw_into(enc, meta, raw, depth)?,
            None => {
                let _ = framed;
                enc.push_scalar_with(variant_enc::encode_null);
            }
        },
        ScalarValue::List(items) => {
            if !enc.open_container(false) {
                return Err(bad("Union list depth"));
            }
            for item in items {
                encode_scalar_into_subtree(enc, item, depth + 1)?;
            }
            enc.close_container();
        }
        ScalarValue::Struct(fields) => {
            if !enc.open_container(true) {
                return Err(bad("Union struct depth"));
            }
            for (name, val) in fields {
                enc.push_key(name.as_bytes());
                encode_scalar_into_subtree(enc, val, depth + 1)?;
            }
            enc.close_container();
        }
    }
    Ok(())
}

fn encode_col_row_into_subtree(
    enc: &mut VariantSubtreeEncoder,
    col: &ColumnVector<'_>,
    row: usize,
    depth: u8,
) -> Result<(), ArrowError> {
    ensure(depth <= MAX_NESTING_DEPTH, "Union nesting depth exceeded")?;
    if !col.is_valid(row) {
        enc.push_scalar_with(variant_enc::encode_null);
        return Ok(());
    }
    match &col.data {
        ColumnData::Struct { fields, .. } => {
            if !enc.open_container(true) {
                return Err(bad("Union struct depth"));
            }
            for (name, fc) in fields {
                enc.push_key(name.as_bytes());
                encode_col_row_into_subtree(enc, fc, row, depth + 1)?;
            }
            enc.close_container();
            Ok(())
        }
        ColumnData::List { offsets, values } => {
            if !enc.open_container(false) {
                return Err(bad("Union list depth"));
            }
            for idx in offsets[row] as usize..offsets[row + 1] as usize {
                encode_col_row_into_subtree(enc, values, idx, depth + 1)?;
            }
            enc.close_container();
            Ok(())
        }
        ColumnData::Variant(vc) => {
            encode_variant_raw_into(enc, vc.meta_for_row(row), vc.raw_value(row), depth)
        }
        ColumnData::Dictionary { keys, values } => {
            encode_col_row_into_subtree(enc, values, keys.get(row), depth)
        }
        ColumnData::Constant { value, .. } => encode_scalar_into_subtree(enc, value, depth),
        _ => encode_scalar_into_subtree(enc, &col.slice_row_typed_scalar(row), depth),
    }
}

/// Decodes an Arrow `Sparse` or `Dense` `Union` into a `LogicalType::Variant` [`ColumnVector`],
/// validating all `type_ids`, `offsets`, child lengths, and charging materialized output bytes to
/// defeat dense-union aliasing bombs.
#[allow(clippy::too_many_arguments)]
pub(crate) fn decode_union_to_variant(
    mode: ArrowUnionMode,
    type_ids: &[i32],
    rows: usize,
    type_buf: &[u8],
    off_buf: Option<&[u8]>,
    be: bool,
    child_cols: &[ColumnVector<'static>],
    budget: Option<&Arc<dyn BudgetAccount>>,
    charge: &mut impl FnMut(usize) -> Result<(), ArrowError>,
) -> Result<ColumnVector<'static>, ArrowError> {
    let resolved = resolve_union_type_ids(type_ids, child_cols.len())?;
    let mut tid_to_child = [u8::MAX; 128];
    for (ci, &tid) in resolved.iter().enumerate() {
        tid_to_child[tid as usize] = ci as u8;
    }
    if mode == ArrowUnionMode::Sparse {
        for c in child_cols {
            ensure(c.len() == rows, "Sparse union child length mismatch")?;
        }
    }
    charge(
        rows.checked_mul(core::mem::size_of::<StringView>())
            .ok_or(ArrowError::OutOfMemory)?,
    )?;
    let mut vc = VariantColumn::with_capacity(0);
    reserve_exact(&mut vc.values, rows)?;
    let (mut pack_buf, mut val_scratch, mut meta_scratch) = (Vec::new(), Vec::new(), Vec::new());
    let mut enc = VariantSubtreeEncoder::new();
    let off_chunks = off_buf.map(|b| b[..rows * 4].as_chunks::<4>().0);
    for (r, &raw_byte) in type_buf.iter().enumerate().take(rows) {
        let raw_tid = raw_byte as i8;
        ensure(raw_tid >= 0, "negative Union typeId")?;
        let ci = tid_to_child[raw_tid as usize];
        ensure(ci != u8::MAX, "unmapped Union typeId")?;
        let child = &child_cols[ci as usize];
        let crow = match mode {
            ArrowUnionMode::Sparse => r,
            ArrowUnionMode::Dense => {
                let c = off_chunks.unwrap()[r];
                let off = if be {
                    i32::from_be_bytes(c)
                } else {
                    i32::from_le_bytes(c)
                };
                ensure(
                    off >= 0 && (off as usize) < child.len(),
                    "Dense union offset OOB",
                )?;
                off as usize
            }
        };
        if !child.is_valid(crow) {
            vc.metadata.push_row_meta(r, &VARIANT_EMPTY_METADATA);
            vc.values.push(VariantColumn::null_view());
            continue;
        }
        val_scratch.clear();
        let meta_slice: &[u8] = match &child.data {
            ColumnData::Variant(cvc) => {
                val_scratch.extend_from_slice(cvc.raw_value(crow));
                cvc.meta_for_row(crow)
            }
            ColumnData::Struct { .. }
            | ColumnData::List { .. }
            | ColumnData::Dictionary { .. }
            | ColumnData::Constant { .. } => {
                enc.reset(false);
                encode_col_row_into_subtree(&mut enc, child, crow, 0)?;
                ensure(
                    enc.finish_into(&mut meta_scratch, &mut val_scratch),
                    "Union Variant encoding failed",
                )?;
                meta_scratch.as_slice()
            }
            _ => {
                let sv = child.slice_row_typed_scalar(crow);
                encode_scalar_flat(&sv, &mut val_scratch);
                &VARIANT_EMPTY_METADATA
            }
        };
        if val_scratch.len() > 12 {
            charge(val_scratch.len())?;
        }
        if meta_slice != VARIANT_EMPTY_METADATA {
            charge(meta_slice.len().min(64))?;
        }
        vc.metadata.push_row_meta(r, meta_slice);
        let sv = pack_variant_view(&val_scratch, &mut pack_buf, &mut vc.buffers, budget)
            .ok_or(ArrowError::OutOfMemory)?;
        vc.values.push(sv);
    }
    if !pack_buf.is_empty() {
        let bk =
            BufferBacking::from_vec_with_budget(pack_buf, budget).ok_or(ArrowError::OutOfMemory)?;
        let _ = vc.buffers.push(bk);
    }
    Ok(ColumnVector::new(
        LogicalType::Variant,
        ColumnData::Variant(Box::new(vc)),
    ))
}

fn encode_scalar_flat(sv: &ScalarValue, out: &mut Vec<u8>) {
    match sv {
        ScalarValue::Null | ScalarValue::Absent => variant_enc::encode_null(out),
        ScalarValue::Bool(b) => variant_enc::encode_bool(out, *b),
        ScalarValue::Int32(v) => variant_enc::encode_i32(out, *v),
        ScalarValue::Int64(v) => variant_enc::encode_i64(out, *v),
        ScalarValue::UInt64(v) => match i64::try_from(*v) {
            Ok(n) => variant_enc::encode_i64(out, n),
            Err(_) => variant_enc::encode_decimal16(out, i128::from(*v), 0),
        },
        ScalarValue::Int128(v) => variant_enc::encode_decimal16(out, *v, 0),
        ScalarValue::Decimal128 {
            value,
            precision,
            scale,
        } => variant_enc::encode_decimal(out, *value, *precision, *scale),
        ScalarValue::Date32(d) => variant_enc::encode_date32(out, *d),
        ScalarValue::Timestamp64 { ticks, tz_id, unit } => {
            if !variant_enc::encode_timestamp64(out, *ticks, *tz_id, *unit) {
                variant_enc::encode_i64(out, *ticks);
            }
        }
        ScalarValue::Float64(f) => variant_enc::encode_f64(out, *f),
        ScalarValue::Utf8(s) => variant_enc::encode_str(out, s.as_bytes()),
        ScalarValue::Binary(b) => variant_enc::encode_binary(out, b),
        _ => variant_enc::encode_scalar(out, sv),
    }
}

fn match_union_child(fields: &[ArrowField], sv: &ScalarValue) -> Result<usize, ArrowError> {
    if fields.is_empty() {
        return Err(ArrowError::InvalidArgument("Union has no child fields"));
    }
    let find = |pred: &dyn Fn(&ArrowType) -> bool| fields.iter().position(|f| pred(&f.data_type));
    let idx = match sv {
        ScalarValue::Null | ScalarValue::Absent => find(&|t| matches!(t, ArrowType::Null))
            .or_else(|| fields.iter().position(|f| f.nullable))
            .or(Some(0)),
        ScalarValue::Bool(_) => find(&|t| matches!(t, ArrowType::Bool)),
        ScalarValue::Int32(_) => find(&|t| {
            matches!(
                t,
                ArrowType::Int32 | ArrowType::Int16 | ArrowType::Int8 | ArrowType::Time32(_)
            )
        })
        .or_else(|| {
            find(&|t| {
                matches!(
                    t,
                    ArrowType::Int64 | ArrowType::Time64(_) | ArrowType::Duration(_)
                )
            })
        }),
        ScalarValue::Int64(_) => find(&|t| {
            matches!(
                t,
                ArrowType::Int64 | ArrowType::Time64(_) | ArrowType::Duration(_)
            )
        })
        .or_else(|| find(&|t| matches!(t, ArrowType::Int32 | ArrowType::Int16 | ArrowType::Int8)))
        .or_else(|| {
            find(&|t| {
                matches!(
                    t,
                    ArrowType::UInt64 | ArrowType::UInt32 | ArrowType::UInt16 | ArrowType::UInt8
                )
            })
        }),
        ScalarValue::UInt64(_) => find(&|t| {
            matches!(
                t,
                ArrowType::UInt64 | ArrowType::UInt32 | ArrowType::UInt16 | ArrowType::UInt8
            )
        })
        .or_else(|| find(&|t| matches!(t, ArrowType::Int64))),
        ScalarValue::Float64(_) => find(&|t| matches!(t, ArrowType::Float64 | ArrowType::Float32)),
        ScalarValue::Date32(_) => find(&|t| matches!(t, ArrowType::Date32)),
        ScalarValue::Timestamp64 { unit, .. } => {
            find(&|t| matches!(t, ArrowType::Timestamp { unit: u, .. } if u == unit))
                .or_else(|| {
                    (*unit == TimeUnit::Millisecond)
                        .then(|| find(&|t| matches!(t, ArrowType::Date64)))
                        .flatten()
                })
                .or_else(|| find(&|t| matches!(t, ArrowType::Timestamp { .. } | ArrowType::Date64)))
        }
        ScalarValue::Decimal128 { .. } | ScalarValue::Int128(_) => {
            find(&|t| matches!(t, ArrowType::Decimal128 { .. }))
                .or_else(|| find(&|t| matches!(t, ArrowType::Decimal256 { .. })))
        }
        ScalarValue::Utf8(_) => find(&|t| {
            matches!(
                t,
                ArrowType::Utf8 | ArrowType::LargeUtf8 | ArrowType::Utf8View
            )
        })
        .or_else(|| find(&|t| matches!(t, ArrowType::Decimal256 { .. }))),
        ScalarValue::Binary(_) => find(&|t| {
            matches!(
                t,
                ArrowType::Binary
                    | ArrowType::LargeBinary
                    | ArrowType::BinaryView
                    | ArrowType::FixedSizeBinary(_)
            )
        }),
        ScalarValue::List(_) => find(&|t| {
            matches!(
                t,
                ArrowType::List(_) | ArrowType::FixedSizeList(_, _) | ArrowType::Map { .. }
            )
        }),
        ScalarValue::Struct(_) => find(&|t| matches!(t, ArrowType::Struct(_))),
        ScalarValue::Variant(_) => find(&|t| matches!(t, ArrowType::Variant(_))),
    };
    idx.or_else(|| find(&|t| matches!(t, ArrowType::Variant(_) | ArrowType::Union { .. })))
        .ok_or(ArrowError::InvalidArgument(
            "Union value does not match any child field type",
        ))
}

fn build_child_column_from_scalars(
    field: &ArrowField,
    scalars: &[ScalarValue],
    tzs: &TimezoneTable,
) -> Result<ColumnVector<'static>, ArrowError> {
    match &field.data_type {
        ArrowType::Struct(cfs) => {
            let len = scalars.len();
            let mut val_bm: Option<ValidityBitmap> = None;
            let mut child_vecs: Vec<Vec<ScalarValue>> =
                (0..cfs.len()).map(|_| Vec::with_capacity(len)).collect();
            for (r, s) in scalars.iter().enumerate() {
                match s {
                    ScalarValue::Struct(sf) => {
                        for (fi, cf) in cfs.iter().enumerate() {
                            let val = sf
                                .iter()
                                .find(|(n, _)| n.as_ref() == cf.name.as_str())
                                .or_else(|| sf.get(fi))
                                .map_or(ScalarValue::Null, |(_, v)| v.clone());
                            child_vecs[fi].push(val);
                        }
                    }
                    _ => {
                        val_bm
                            .get_or_insert_with(|| ValidityBitmap::all_valid(len))
                            .set_null(r);
                        for v in &mut child_vecs {
                            v.push(ScalarValue::Null);
                        }
                    }
                }
            }
            let mut built_fields = Vec::with_capacity(cfs.len());
            let mut lt_fields = Vec::with_capacity(cfs.len());
            for (cf, svs) in cfs.iter().zip(child_vecs) {
                let col = build_child_column_from_scalars(cf, &svs, tzs)?;
                let nm = cf.name.clone().into_boxed_str();
                lt_fields.push((nm.clone(), col.logical_type.clone()));
                built_fields.push((nm, col));
            }
            Ok(ColumnVector::with_validity(
                LogicalType::Struct(Arc::from(lt_fields)),
                ColumnData::Struct {
                    fields: built_fields,
                    len,
                },
                val_bm,
            ))
        }
        ArrowType::FixedSizeList(cf, list_size) => {
            let sz = usize::try_from(*list_size)
                .map_err(|_| ArrowError::InvalidArgument("FixedSizeList negative size"))?;
            let len = scalars.len();
            let mut val_bm: Option<ValidityBitmap> = None;
            let mut offsets = Vec::with_capacity(len + 1);
            offsets.push(0u32);
            let mut flat = Vec::with_capacity(len.saturating_mul(sz));
            for (r, s) in scalars.iter().enumerate() {
                match s {
                    ScalarValue::List(items) if items.len() == sz => {
                        flat.extend(items.iter().cloned());
                    }
                    ScalarValue::Null | ScalarValue::Absent => {
                        val_bm
                            .get_or_insert_with(|| ValidityBitmap::all_valid(len))
                            .set_null(r);
                        flat.extend(core::iter::repeat_n(ScalarValue::Null, sz));
                    }
                    _ => {
                        return Err(ArrowError::InvalidArgument(
                            "FixedSizeList element count mismatch",
                        ));
                    }
                }
                offsets.push(u32::try_from(flat.len()).map_err(|_| ArrowError::OutOfMemory)?);
            }
            let inner = build_child_column_from_scalars(cf, &flat, tzs)?;
            let lt = LogicalType::List(Box::new(inner.logical_type.clone()));
            Ok(ColumnVector::with_validity(
                lt,
                ColumnData::List {
                    offsets,
                    values: Box::new(inner),
                },
                val_bm,
            ))
        }
        ArrowType::List(cf) | ArrowType::Map { entries: cf, .. } => {
            let len = scalars.len();
            let mut val_bm: Option<ValidityBitmap> = None;
            let mut offsets = Vec::with_capacity(len + 1);
            offsets.push(0u32);
            let mut flat = Vec::new();
            for (r, s) in scalars.iter().enumerate() {
                match s {
                    ScalarValue::List(items) => flat.extend(items.iter().cloned()),
                    _ => {
                        val_bm
                            .get_or_insert_with(|| ValidityBitmap::all_valid(len))
                            .set_null(r);
                    }
                }
                offsets.push(u32::try_from(flat.len()).map_err(|_| ArrowError::OutOfMemory)?);
            }
            let inner = build_child_column_from_scalars(cf, &flat, tzs)?;
            let lt = LogicalType::List(Box::new(inner.logical_type.clone()));
            Ok(ColumnVector::with_validity(
                lt,
                ColumnData::List {
                    offsets,
                    values: Box::new(inner),
                },
                val_bm,
            ))
        }
        _ => {
            let lt = field.data_type.logical_type_with_tz_lookup(tzs);
            ColumnVector::try_from_scalars(lt, scalars).ok_or(ArrowError::OutOfMemory)
        }
    }
}

fn variant_ref_to_deep_scalar(
    vr: VariantRef<'_>,
    raw: &[u8],
    depth: u8,
) -> Result<ScalarValue, ArrowError> {
    ensure(depth <= MAX_NESTING_DEPTH, "Union Variant depth exceeded")?;
    match vr {
        VariantRef::Array(arr) => {
            let mut items = Vec::with_capacity(arr.len());
            for i in 0..arr.len() {
                match (arr.get(i), arr.get_raw(i)) {
                    (Some(ev), Some(er)) => {
                        items.push(variant_ref_to_deep_scalar(ev, er, depth + 1)?)
                    }
                    _ => items.push(ScalarValue::Null),
                }
            }
            Ok(ScalarValue::List(items))
        }
        VariantRef::Object(obj) => {
            let mut fields = Vec::with_capacity(obj.len());
            for i in 0..obj.len() {
                if let (Some((k, v)), Some((_, vr_raw))) = (obj.get_at(i), obj.get_raw_at(i)) {
                    let ks = String::from_utf8_lossy(k).into_owned().into_boxed_str();
                    fields.push((ks, variant_ref_to_deep_scalar(v, vr_raw, depth + 1)?));
                }
            }
            Ok(ScalarValue::Struct(fields))
        }
        other => Ok(other.to_scalar(raw, true)),
    }
}

fn unpack_union_scalar(col: &ColumnVector<'_>, row: usize) -> Result<ScalarValue, ArrowError> {
    if !col.is_valid(row) {
        return Ok(ScalarValue::Null);
    }
    if let ColumnData::Variant(vc) = &col.data {
        let raw = vc.raw_value(row);
        return match vc.value_ref(row) {
            Some(vr) => variant_ref_to_deep_scalar(vr, raw, 0),
            None => Ok(ScalarValue::Null),
        };
    }
    let sv = col.slice_row_typed_scalar(row);
    if let Some((meta, raw)) = sv.variant_parts()
        && let Some(vr) = VariantRef::decode(meta, raw)
    {
        return variant_ref_to_deep_scalar(vr, raw, 0);
    }
    Ok(sv)
}

/// Encoded Arrow `Union` wire buffers and child columns: `(type_ids, optional_offsets, children)`.
pub(crate) type UnionSplit = (Vec<u8>, Option<Vec<u8>>, Vec<ColumnVector<'static>>);

/// Splits a heterogeneous `ColumnVector` (typically `LogicalType::Variant`) into Arrow `Union`
/// buffers `(type_ids, optional_offsets, child_columns)` for IPC serialization.
pub(crate) fn split_union_column(
    mode: ArrowUnionMode,
    type_ids: &[i32],
    fields: &[ArrowField],
    col: &ColumnVector<'_>,
    tzs: &TimezoneTable,
) -> Result<UnionSplit, ArrowError> {
    let resolved = resolve_union_type_ids(type_ids, fields.len())?;
    let rows = col.len();
    let mut type_buf = Vec::with_capacity(rows);
    let mut off_buf = (mode == ArrowUnionMode::Dense).then(|| Vec::with_capacity(rows * 4));
    let mut child_scalars: Vec<Vec<ScalarValue>> = (0..fields.len()).map(|_| Vec::new()).collect();
    for r in 0..rows {
        let sv = unpack_union_scalar(col, r)?;
        let ci = match_union_child(fields, &sv)?;
        type_buf.push(resolved[ci] as u8);
        match mode {
            ArrowUnionMode::Dense => {
                let off =
                    i32::try_from(child_scalars[ci].len()).map_err(|_| ArrowError::OutOfMemory)?;
                off_buf
                    .as_mut()
                    .unwrap()
                    .extend_from_slice(&off.to_le_bytes());
                child_scalars[ci].push(sv);
            }
            ArrowUnionMode::Sparse => {
                for (j, bucket) in child_scalars.iter_mut().enumerate() {
                    if j == ci {
                        bucket.push(sv.clone());
                    } else {
                        bucket.push(ScalarValue::Null);
                    }
                }
            }
        }
    }
    let mut child_cols = Vec::with_capacity(fields.len());
    for (cf, svs) in fields.iter().zip(&child_scalars) {
        child_cols.push(build_child_column_from_scalars(cf, svs, tzs)?);
    }
    Ok((type_buf, off_buf, child_cols))
}

// ---------------------------------------------------------------------------
// RunEndEncoded (expansion with anti-bomb accounting + RLE encoder)
// ---------------------------------------------------------------------------

fn expand_validity(
    bm: Option<&ValidityBitmap>,
    run_lens: &[usize],
    rows: usize,
    charge: &mut impl FnMut(usize) -> Result<(), ArrowError>,
) -> Result<Option<ValidityBitmap>, ArrowError> {
    let Some(bm) = bm else {
        return Ok(None);
    };
    if bm.all_are_valid() || rows == 0 {
        return Ok(None);
    }
    let n_words = rows.div_ceil(64);
    charge(n_words.checked_mul(8).ok_or(ArrowError::OutOfMemory)?)?;
    let mut out = ValidityBitmap::all_null(rows);
    let mut pos = 0usize;
    for (run_idx, &rlen) in run_lens.iter().enumerate() {
        if bm.is_valid(run_idx) {
            for k in 0..rlen {
                out.set_valid(pos + k);
            }
        }
        pos += rlen;
    }
    Ok((!out.all_are_valid()).then_some(out))
}

fn expand_list_child_by_indices(
    col: &ColumnVector<'static>,
    indices: &[u32],
    charge: &mut impl FnMut(usize) -> Result<(), ArrowError>,
    depth: u8,
) -> Result<ColumnVector<'static>, ArrowError> {
    ensure(depth <= MAX_NESTING_DEPTH, "REE depth exceeded")?;
    let rows = indices.len();
    let val = if let Some(bm) = col.validity()
        && !bm.all_are_valid()
        && rows > 0
    {
        let n_words = rows.div_ceil(64);
        charge(n_words.checked_mul(8).ok_or(ArrowError::OutOfMemory)?)?;
        let mut out = ValidityBitmap::all_null(rows);
        for (dst, &src) in indices.iter().enumerate() {
            if bm.is_valid(src as usize) {
                out.set_valid(dst);
            }
        }
        (!out.all_are_valid()).then_some(out)
    } else {
        None
    };
    macro_rules! gather_flat {
        ($v:expr, $var:ident, $ty:ty) => {{
            charge(
                rows.checked_mul(core::mem::size_of::<$ty>())
                    .ok_or(ArrowError::OutOfMemory)?,
            )?;
            let mut out = Vec::new();
            reserve_exact(&mut out, rows)?;
            out.extend(indices.iter().map(|&i| $v[i as usize]));
            ColumnData::$var(out)
        }};
    }
    let data = match &col.data {
        ColumnData::FlatBool(v) => gather_flat!(v, FlatBool, u8),
        ColumnData::FlatI32(v) => gather_flat!(v, FlatI32, i32),
        ColumnData::FlatI64(v) => gather_flat!(v, FlatI64, i64),
        ColumnData::FlatU64(v) => gather_flat!(v, FlatU64, u64),
        ColumnData::FlatF64(v) => gather_flat!(v, FlatF64, f64),
        ColumnData::FlatI128(v) => gather_flat!(v, FlatI128, i128),
        ColumnData::StringView { views, buffers } => {
            charge(
                rows.checked_mul(core::mem::size_of::<StringView>())
                    .ok_or(ArrowError::OutOfMemory)?,
            )?;
            let mut out = Vec::new();
            reserve_exact(&mut out, rows)?;
            out.extend(indices.iter().map(|&i| views[i as usize]));
            ColumnData::StringView {
                views: out,
                buffers: buffers.clone(),
            }
        }
        ColumnData::Constant { value, .. } => {
            charge(rows.div_ceil(8))?;
            ColumnData::Constant {
                value: value.clone(),
                len: rows,
            }
        }
        ColumnData::Dictionary { keys, values } => {
            charge(
                rows.checked_mul(usize::from(keys.key_bits() / 8))
                    .ok_or(ArrowError::OutOfMemory)?,
            )?;
            let mut out = Vec::new();
            reserve_exact(&mut out, rows)?;
            out.extend(indices.iter().map(|&i| keys.get(i as usize) as u32));
            ColumnData::Dictionary {
                keys: DictKeys::from_u32_vec(out, values.len()),
                values: Arc::clone(values),
            }
        }
        ColumnData::Variant(vc) => {
            charge(
                rows.checked_mul(core::mem::size_of::<StringView>())
                    .ok_or(ArrowError::OutOfMemory)?,
            )?;
            let mut out_views = Vec::new();
            reserve_exact(&mut out_views, rows)?;
            out_views.extend(indices.iter().map(|&i| vc.values[i as usize]));
            let meta = match &vc.metadata {
                VariantMeta::Shared(a) => VariantMeta::Shared(Arc::clone(a)),
                VariantMeta::PerRow { views, buffers } => {
                    charge(
                        rows.checked_mul(core::mem::size_of::<StringView>())
                            .ok_or(ArrowError::OutOfMemory)?,
                    )?;
                    let mut mv = Vec::new();
                    reserve_exact(&mut mv, rows)?;
                    mv.extend(indices.iter().map(|&i| views[i as usize]));
                    VariantMeta::PerRow {
                        views: mv,
                        buffers: buffers.clone(),
                    }
                }
            };
            ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                meta,
                out_views,
                vc.buffers.clone(),
            )))
        }
        ColumnData::Struct { fields, .. } => {
            let mut out_fields = Vec::with_capacity(fields.len());
            for (nm, fc) in fields {
                out_fields.push((
                    nm.clone(),
                    expand_list_child_by_indices(fc, indices, charge, depth + 1)?,
                ));
            }
            ColumnData::Struct {
                fields: out_fields,
                len: rows,
            }
        }
        ColumnData::List { offsets, values } => {
            let rp1 = rows.checked_add(1).ok_or(ArrowError::OutOfMemory)?;
            charge(rp1.checked_mul(4).ok_or(ArrowError::OutOfMemory)?)?;
            let mut total_elems = 0usize;
            for &i in indices {
                let idx = i as usize;
                let elen = (offsets[idx + 1] - offsets[idx]) as usize;
                total_elems = total_elems
                    .checked_add(elen)
                    .ok_or(ArrowError::OutOfMemory)?;
            }
            ensure(
                u32::try_from(total_elems).is_ok(),
                "REE expanded list offsets overflow",
            )?;
            charge(total_elems.checked_mul(4).ok_or(ArrowError::OutOfMemory)?)?;
            let mut new_offs = Vec::new();
            reserve_exact(&mut new_offs, rp1)?;
            new_offs.push(0u32);
            let mut elem_idx = Vec::new();
            reserve_exact(&mut elem_idx, total_elems)?;
            for &i in indices {
                let idx = i as usize;
                elem_idx.extend(offsets[idx]..offsets[idx + 1]);
                new_offs.push(elem_idx.len() as u32);
            }
            let inner = expand_list_child_by_indices(values, &elem_idx, charge, depth + 1)?;
            ColumnData::List {
                offsets: new_offs,
                values: Box::new(inner),
            }
        }
    };
    Ok(ColumnVector::with_validity(
        col.logical_type.clone(),
        data,
        val,
    ))
}

/// Expands a `RunEndEncoded` `values` column using validated `run_lens` summing to `rows`,
/// charging every allocation to `charge` BEFORE allocating to defeat run-end explosion bombs.
pub(crate) fn expand_ree_column(
    values: &ColumnVector<'static>,
    run_lens: &[usize],
    rows: usize,
    charge: &mut impl FnMut(usize) -> Result<(), ArrowError>,
    depth: u8,
) -> Result<ColumnVector<'static>, ArrowError> {
    ensure(depth <= MAX_NESTING_DEPTH, "REE depth exceeded")?;
    let val = expand_validity(values.validity(), run_lens, rows, charge)?;
    macro_rules! expand_flat {
        ($v:expr, $var:ident, $ty:ty) => {{
            charge(
                rows.checked_mul(core::mem::size_of::<$ty>())
                    .ok_or(ArrowError::OutOfMemory)?,
            )?;
            let mut out = Vec::new();
            reserve_exact(&mut out, rows)?;
            for (&item, &rlen) in $v.iter().zip(run_lens) {
                out.extend(core::iter::repeat_n(item, rlen));
            }
            ColumnData::$var(out)
        }};
    }
    let data = match &values.data {
        ColumnData::FlatBool(v) => expand_flat!(v, FlatBool, u8),
        ColumnData::FlatI32(v) => expand_flat!(v, FlatI32, i32),
        ColumnData::FlatI64(v) => expand_flat!(v, FlatI64, i64),
        ColumnData::FlatU64(v) => expand_flat!(v, FlatU64, u64),
        ColumnData::FlatF64(v) => expand_flat!(v, FlatF64, f64),
        ColumnData::FlatI128(v) => expand_flat!(v, FlatI128, i128),
        ColumnData::StringView { views, buffers } => {
            charge(
                rows.checked_mul(core::mem::size_of::<StringView>())
                    .ok_or(ArrowError::OutOfMemory)?,
            )?;
            let mut out = Vec::new();
            reserve_exact(&mut out, rows)?;
            for (&sv, &rlen) in views.iter().zip(run_lens) {
                out.extend(core::iter::repeat_n(sv, rlen));
            }
            ColumnData::StringView {
                views: out,
                buffers: buffers.clone(),
            }
        }
        ColumnData::Constant { value, .. } => {
            charge(rows.div_ceil(8))?;
            ColumnData::Constant {
                value: value.clone(),
                len: rows,
            }
        }
        ColumnData::Dictionary { keys, values: dv } => {
            charge(
                rows.checked_mul(usize::from(keys.key_bits() / 8))
                    .ok_or(ArrowError::OutOfMemory)?,
            )?;
            let mut out = Vec::new();
            reserve_exact(&mut out, rows)?;
            for (i, &rlen) in run_lens.iter().enumerate() {
                out.extend(core::iter::repeat_n(keys.get(i) as u32, rlen));
            }
            ColumnData::Dictionary {
                keys: DictKeys::from_u32_vec(out, dv.len()),
                values: Arc::clone(dv),
            }
        }
        ColumnData::Variant(vc) => {
            charge(
                rows.checked_mul(core::mem::size_of::<StringView>())
                    .ok_or(ArrowError::OutOfMemory)?,
            )?;
            let mut out_views = Vec::new();
            reserve_exact(&mut out_views, rows)?;
            for (&sv, &rlen) in vc.values.iter().zip(run_lens) {
                out_views.extend(core::iter::repeat_n(sv, rlen));
            }
            let meta = match &vc.metadata {
                VariantMeta::Shared(a) => VariantMeta::Shared(Arc::clone(a)),
                VariantMeta::PerRow { views, buffers } => {
                    charge(
                        rows.checked_mul(core::mem::size_of::<StringView>())
                            .ok_or(ArrowError::OutOfMemory)?,
                    )?;
                    let mut mv = Vec::new();
                    reserve_exact(&mut mv, rows)?;
                    for (&sv, &rlen) in views.iter().zip(run_lens) {
                        mv.extend(core::iter::repeat_n(sv, rlen));
                    }
                    VariantMeta::PerRow {
                        views: mv,
                        buffers: buffers.clone(),
                    }
                }
            };
            ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                meta,
                out_views,
                vc.buffers.clone(),
            )))
        }
        ColumnData::Struct { fields, .. } => {
            let mut out_fields = Vec::with_capacity(fields.len());
            for (nm, fc) in fields {
                out_fields.push((
                    nm.clone(),
                    expand_ree_column(fc, run_lens, rows, charge, depth + 1)?,
                ));
            }
            ColumnData::Struct {
                fields: out_fields,
                len: rows,
            }
        }
        ColumnData::List {
            offsets,
            values: elem_col,
        } => {
            let rp1 = rows.checked_add(1).ok_or(ArrowError::OutOfMemory)?;
            charge(rp1.checked_mul(4).ok_or(ArrowError::OutOfMemory)?)?;
            let mut total_elems = 0usize;
            for (i, &rlen) in run_lens.iter().enumerate() {
                let elen = (offsets[i + 1] - offsets[i]) as usize;
                let prod = elen.checked_mul(rlen).ok_or(ArrowError::OutOfMemory)?;
                total_elems = total_elems
                    .checked_add(prod)
                    .ok_or(ArrowError::OutOfMemory)?;
            }
            ensure(
                u32::try_from(total_elems).is_ok(),
                "REE expanded list offsets overflow",
            )?;
            charge(total_elems.checked_mul(4).ok_or(ArrowError::OutOfMemory)?)?;
            let mut new_offs = Vec::new();
            reserve_exact(&mut new_offs, rp1)?;
            new_offs.push(0u32);
            let mut elem_idx = Vec::new();
            reserve_exact(&mut elem_idx, total_elems)?;
            for (i, &rlen) in run_lens.iter().enumerate() {
                let (s, e) = (offsets[i], offsets[i + 1]);
                for _ in 0..rlen {
                    elem_idx.extend(s..e);
                    new_offs.push(elem_idx.len() as u32);
                }
            }
            let inner = expand_list_child_by_indices(elem_col, &elem_idx, charge, depth + 1)?;
            ColumnData::List {
                offsets: new_offs,
                values: Box::new(inner),
            }
        }
    };
    Ok(ColumnVector::with_validity(
        values.logical_type.clone(),
        data,
        val,
    ))
}

fn rows_bitwise_eq(col: &ColumnVector<'_>, a: usize, b: usize) -> bool {
    let va = col.is_valid(a);
    let vb = col.is_valid(b);
    if va != vb {
        return false;
    }
    if !va {
        return col.is_absent(a) == col.is_absent(b);
    }
    match &col.data {
        ColumnData::FlatBool(v) => v[a] == v[b],
        ColumnData::FlatI32(v) => v[a] == v[b],
        ColumnData::FlatI64(v) => v[a] == v[b],
        ColumnData::FlatU64(v) => v[a] == v[b],
        ColumnData::FlatI128(v) => v[a] == v[b],
        ColumnData::FlatF64(v) => v[a].to_bits() == v[b].to_bits(),
        ColumnData::StringView { views, buffers } => {
            let bs = buffers.as_slice() as &[BufferBacking<'_>];
            views[a].as_bytes(bs) == views[b].as_bytes(bs)
        }
        ColumnData::Constant { .. } => true,
        ColumnData::Dictionary { keys, values } => {
            let (ka, kb) = (keys.get(a), keys.get(b));
            ka == kb || rows_bitwise_eq(values, ka, kb)
        }
        ColumnData::Variant(vc) => {
            vc.meta_for_row(a) == vc.meta_for_row(b) && vc.raw_value(a) == vc.raw_value(b)
        }
        ColumnData::Struct { fields, .. } => fields.iter().all(|(_, fc)| rows_bitwise_eq(fc, a, b)),
        ColumnData::List { offsets, values } => {
            let (sa, ea) = (offsets[a] as usize, offsets[a + 1] as usize);
            let (sb, eb) = (offsets[b] as usize, offsets[b + 1] as usize);
            (ea - sa) == (eb - sb)
                && (0..(ea - sa)).all(|k| rows_bitwise_eq(values, sa + k, sb + k))
        }
    }
}

/// Run-length encodes `col` into `(run_ends_col, values_col)` matching `run_ends_type`
/// (`Int16`, `Int32`, or `Int64`).
pub(crate) fn encode_ree_column(
    run_ends_type: &ArrowType,
    col: &ColumnVector<'_>,
) -> Result<(ColumnVector<'static>, ColumnVector<'static>), ArrowError> {
    let rows = col.len();
    let max_end: usize = match run_ends_type {
        ArrowType::Int16 => i16::MAX as usize,
        ArrowType::Int32 => i32::MAX as usize,
        ArrowType::Int64 => usize::MAX,
        _ => {
            return Err(ArrowError::InvalidArgument(
                "RunEndEncoded run_ends must be Int16, Int32, or Int64",
            ));
        }
    };
    if rows > max_end {
        return Err(ArrowError::InvalidArgument(
            "RunEndEncoded row count exceeds run_ends integer width",
        ));
    }
    let mut ends: Vec<usize> = Vec::new();
    let mut value_rows: Vec<u32> = Vec::new();
    if rows > 0 {
        let mut run_start = 0usize;
        for i in 1..rows {
            if !rows_bitwise_eq(col, run_start, i) {
                ends.push(i);
                value_rows.push(u32::try_from(run_start).map_err(|_| ArrowError::OutOfMemory)?);
                run_start = i;
            }
        }
        ends.push(rows);
        value_rows.push(u32::try_from(run_start).map_err(|_| ArrowError::OutOfMemory)?);
    }
    let run_ends_col = match run_ends_type {
        ArrowType::Int16 | ArrowType::Int32 => ColumnVector::new(
            LogicalType::Int32,
            ColumnData::FlatI32(ends.into_iter().map(|e| e as i32).collect()),
        ),
        ArrowType::Int64 => ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(ends.into_iter().map(|e| e as i64).collect()),
        ),
        _ => unreachable!(),
    };
    let mut vals_col = col.clone().into_owned();
    vals_col.compact_by_sel(&value_rows);
    Ok((run_ends_col, vals_col))
}

/// Estimates total heap bytes held by a [`VariantColumn`] for dictionary budget accounting.
#[inline]
pub(crate) fn variant_mem_bytes(vc: &VariantColumn<'_>) -> usize {
    let vb = vc
        .values
        .len()
        .saturating_mul(core::mem::size_of::<StringView>());
    let bb = vc
        .buffers
        .as_slice()
        .iter()
        .map(|b| b.as_slice().len())
        .fold(vb, usize::saturating_add);
    let mb = match &vc.metadata {
        VariantMeta::Shared(a) => a.len(),
        VariantMeta::PerRow { views, buffers } => views
            .len()
            .saturating_mul(core::mem::size_of::<StringView>())
            .saturating_add(
                buffers
                    .as_slice()
                    .iter()
                    .map(|b| b.as_slice().len())
                    .fold(0, usize::saturating_add),
            ),
    };
    bb.saturating_add(mb)
}

/// Guarded helper ensuring a slice can be packed into `StringView` buffers within
/// `MAX_BUFFER_CHUNK_BYTES`.
#[inline]
pub(crate) fn pack_bytes_view(
    bytes: &[u8],
    outline: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<StringView, ArrowError> {
    if bytes.len() <= 12 {
        return Ok(StringView::new_inline(bytes));
    }
    if bytes.len() > MAX_BUFFER_CHUNK_BYTES {
        return Err(ArrowError::OutOfMemory);
    }
    if !outline.is_empty() && outline.len().saturating_add(bytes.len()) > MAX_BUFFER_CHUNK_BYTES {
        let v = core::mem::take(outline);
        let bk = BufferBacking::from_vec_with_budget(v, budget).ok_or(ArrowError::OutOfMemory)?;
        let _ = buffers.push(bk);
    }
    let off = outline.len() as u32;
    outline
        .try_reserve(bytes.len())
        .map_err(|_| ArrowError::OutOfMemory)?;
    outline.extend_from_slice(bytes);
    StringView::try_new_outline(bytes, buffers.as_slice().len() as u32, off)
        .ok_or(bad("FixedSizeBinary view"))
}
