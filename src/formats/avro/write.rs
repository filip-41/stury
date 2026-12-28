//! Streaming Apache Avro 1.11.1 OCF writer ([`AvroBatchWriter`]) with direct columnar fast paths
//! bypassing per-cell `ScalarValue` allocation.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::BTreeSet;
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::{ByteWrite, Rng, SplitMix64};
use crate::model::columnar::{
    BATCH_SIZE, ColumnData, ColumnVector, DictKeys, LogicalType, ScalarValue, TimeUnit,
    ValidityBitmap, VariantColumn, VariantRef, VectorBatch,
};
use crate::model::format::FormatId;
use crate::model::write::{FormatBatchWriter, WriteError, WriteOptions, WriteReport};

use super::codec::{
    encode_decimal_be_minimal, fits_decimal_precision, write_bytes, write_zigzag_i32,
    write_zigzag_i64,
};
use super::container::{write_avro_block, write_avro_header};
use super::schema::{AvroField, AvroLogicalType, AvroRecord, AvroType, write_avro_type_json};
use super::{AVRO_SYNC_SIZE, AvroCodec, AvroError, DEFAULT_SYNC_SEED};

/// Options controlling [`AvroBatchWriter`] framing, compression, and deterministic sync marker.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AvroWriteOptions {
    /// Block compression codec (`Null`, `Deflate`, `Snappy`, or `Zstandard`).
    pub codec: AvroCodec,
    /// Optional explicit 16-byte sync marker (`None` derives one deterministically from `seed`).
    pub sync_marker: Option<[u8; AVRO_SYNC_SIZE]>,
    /// Deterministic PRNG seed used when `sync_marker` is `None` (zero ambient OS entropy).
    pub seed: u64,
    /// Maximum rows buffered into a single OCF data block before flushing.
    pub rows_per_block: usize,
}

impl Default for AvroWriteOptions {
    fn default() -> Self {
        Self {
            codec: AvroCodec::Null,
            sync_marker: None,
            seed: DEFAULT_SYNC_SEED,
            rows_per_block: BATCH_SIZE,
        }
    }
}

impl AvroWriteOptions {
    fn resolve_sync_marker(&self) -> [u8; AVRO_SYNC_SIZE] {
        if let Some(m) = self.sync_marker {
            return m;
        }
        let mut rng = SplitMix64::new(self.seed);
        let lo = rng.next_u64().to_le_bytes();
        let hi = rng.next_u64().to_le_bytes();
        let mut out = [0u8; AVRO_SYNC_SIZE];
        out[..8].copy_from_slice(&lo);
        out[8..].copy_from_slice(&hi);
        out
    }
}

/// Sanitizes an arbitrary column/field name into a valid Avro identifier `[A-Za-z_][A-Za-z0-9_]*`.
fn sanitize_avro_ident(raw: &str, fallback_idx: usize) -> String {
    let mut out = String::with_capacity(raw.len().max(1));
    for (i, ch) in raw.chars().enumerate() {
        let valid = if i == 0 {
            ch.is_ascii_alphabetic() || ch == '_'
        } else {
            ch.is_ascii_alphanumeric() || ch == '_'
        };
        if valid {
            out.push(ch);
        } else {
            out.push('_');
        }
    }
    if out.is_empty() {
        format!("col_{fallback_idx}")
    } else if out.as_bytes()[0].is_ascii_digit() {
        format!("_{out}")
    } else {
        out
    }
}

fn unique_ident(raw: &str, idx: usize, used: &mut BTreeSet<String>) -> String {
    let base = sanitize_avro_ident(raw, idx);
    if used.insert(base.clone()) {
        return base;
    }
    let mut n = 1usize;
    loop {
        let cand = format!("{base}_{n}");
        if used.insert(cand.clone()) {
            return cand;
        }
        n += 1;
    }
}

fn logical_to_avro_inner(lt: &LogicalType, next_rec: &mut usize) -> Result<AvroType, WriteError> {
    Ok(match lt.unwrap_dict() {
        LogicalType::Null => AvroType::Null,
        LogicalType::Bool => AvroType::Boolean,
        LogicalType::Int32 => AvroType::Int(None),
        LogicalType::Int64 => AvroType::Long(None),
        // Avro has no unsigned 64-bit integer; decimal(20, 0) roundtrips 0..=u64::MAX losslessly.
        LogicalType::UInt64 => AvroType::Bytes(Some(AvroLogicalType::Decimal {
            precision: 20,
            scale: 0,
        })),
        LogicalType::Float64 => AvroType::Double,
        LogicalType::Date32 => AvroType::Int(Some(AvroLogicalType::Date)),
        LogicalType::Timestamp64 { unit, tz_id } => {
            let l = match (*tz_id != 0, unit) {
                (true, TimeUnit::Second | TimeUnit::Millisecond) => {
                    AvroLogicalType::TimestampMillis
                }
                (true, TimeUnit::Microsecond | TimeUnit::Nanosecond) => {
                    AvroLogicalType::TimestampMicros
                }
                (false, TimeUnit::Second | TimeUnit::Millisecond) => {
                    AvroLogicalType::LocalTimestampMillis
                }
                (false, TimeUnit::Microsecond | TimeUnit::Nanosecond) => {
                    AvroLogicalType::LocalTimestampMicros
                }
            };
            AvroType::Long(Some(l))
        }
        LogicalType::Decimal { precision, scale } => {
            if !(1..=38).contains(precision)
                || *scale < 0
                || (*scale as i16) > i16::from(*precision)
            {
                return Err(WriteError::UnsupportedValue(
                    "Avro decimal requires precision in 1..=38 and scale in 0..=precision",
                ));
            }
            AvroType::Bytes(Some(AvroLogicalType::Decimal {
                precision: *precision,
                scale: *scale as u8,
            }))
        }
        LogicalType::Utf8 => AvroType::String(None),
        LogicalType::Binary => AvroType::Bytes(None),
        LogicalType::List(inner) => {
            let elem = logical_to_avro_nullable(inner, next_rec)?;
            AvroType::Array(Box::new(elem))
        }
        LogicalType::Struct(fields) => {
            let id = *next_rec;
            *next_rec += 1;
            let name = format!("stury_rec_{id}");
            let mut used = BTreeSet::new();
            let mut avro_fields = Vec::with_capacity(fields.len());
            for (i, (fname, fty)) in fields.iter().enumerate() {
                avro_fields.push(AvroField {
                    name: unique_ident(fname, i, &mut used),
                    schema: logical_to_avro_nullable(fty, next_rec)?,
                    aliases: Vec::new(),
                    default_json: None,
                });
            }
            AvroType::Record(AvroRecord {
                name: name.clone(),
                namespace: None,
                fullname: name,
                aliases: Vec::new(),
                fields: avro_fields,
            })
        }
        LogicalType::Variant => AvroType::Union(vec![
            AvroType::Null,
            AvroType::Boolean,
            AvroType::Long(None),
            AvroType::Double,
            AvroType::Bytes(None),
            AvroType::String(None),
        ]),
        LogicalType::Dict { value_type, .. } => logical_to_avro_inner(value_type, next_rec)?,
    })
}

fn logical_to_avro_nullable(
    lt: &LogicalType,
    next_rec: &mut usize,
) -> Result<AvroType, WriteError> {
    let inner = logical_to_avro_inner(lt, next_rec)?;
    Ok(if matches!(inner, AvroType::Null | AvroType::Union(_)) {
        inner
    } else {
        AvroType::Union(vec![AvroType::Null, inner])
    })
}

fn build_root_record(names: &[&str], schema: &[LogicalType]) -> Result<AvroType, WriteError> {
    let mut next_rec = 0usize;
    let mut used = BTreeSet::new();
    let mut fields = Vec::with_capacity(names.len());
    for (i, (&n, ty)) in names.iter().zip(schema.iter()).enumerate() {
        fields.push(AvroField {
            name: unique_ident(n, i, &mut used),
            schema: logical_to_avro_nullable(ty, &mut next_rec)?,
            aliases: Vec::new(),
            default_json: None,
        });
    }
    Ok(AvroType::Record(AvroRecord {
        name: String::from("stury_row"),
        namespace: None,
        fullname: String::from("stury_row"),
        aliases: Vec::new(),
        fields,
    }))
}

fn map_err(e: AvroError) -> WriteError {
    match e {
        AvroError::Io(io) => WriteError::Io(io),
        AvroError::OutOfMemory => WriteError::OutOfMemory,
        AvroError::Unsupported(m) | AvroError::Corrupt(m) => WriteError::UnsupportedValue(m),
        AvroError::InvalidArgument(m) => WriteError::BadOption(m),
        _ => WriteError::UnsupportedValue("avro write failed"),
    }
}

#[inline]
fn encode_variant_ref(
    vr: crate::model::columnar::VariantRef<'_>,
    out: &mut Vec<u8>,
) -> Result<(), WriteError> {
    use crate::model::columnar::VariantRef;
    match vr {
        VariantRef::Null => write_zigzag_i32(0, out),
        VariantRef::Bool(bv) => {
            write_zigzag_i32(1, out);
            out.push(u8::from(bv));
        }
        VariantRef::Int8(iv) => {
            write_zigzag_i32(2, out);
            write_zigzag_i64(i64::from(iv), out);
        }
        VariantRef::Int16(iv) => {
            write_zigzag_i32(2, out);
            write_zigzag_i64(i64::from(iv), out);
        }
        VariantRef::Int32(iv) | VariantRef::Date32(iv) => {
            write_zigzag_i32(2, out);
            write_zigzag_i64(i64::from(iv), out);
        }
        VariantRef::Int64(iv) => {
            write_zigzag_i32(2, out);
            write_zigzag_i64(iv, out);
        }
        VariantRef::Float64(fv) => {
            write_zigzag_i32(3, out);
            out.extend_from_slice(&fv.to_le_bytes());
        }
        VariantRef::Decimal4 { value, scale } => {
            if scale == 0 {
                write_zigzag_i32(2, out);
                write_zigzag_i64(i64::from(value), out);
            } else {
                let mut s = String::new();
                crate::model::write::format_decimal128(i128::from(value), scale, &mut s);
                write_zigzag_i32(5, out);
                write_bytes(s.as_bytes(), out);
            }
        }
        VariantRef::Decimal8 { value, scale } => {
            if scale == 0 {
                write_zigzag_i32(2, out);
                write_zigzag_i64(value, out);
            } else {
                let mut s = String::new();
                crate::model::write::format_decimal128(i128::from(value), scale, &mut s);
                write_zigzag_i32(5, out);
                write_bytes(s.as_bytes(), out);
            }
        }
        VariantRef::Decimal16 { value, scale } => {
            let mut s = String::new();
            crate::model::write::format_decimal128(value, scale, &mut s);
            write_zigzag_i32(5, out);
            write_bytes(s.as_bytes(), out);
        }
        VariantRef::Timestamp64 { ticks, .. } => {
            write_zigzag_i32(2, out);
            write_zigzag_i64(ticks, out);
        }
        VariantRef::Binary(raw) => {
            write_zigzag_i32(4, out);
            write_bytes(raw, out);
        }
        VariantRef::Str(sv) => {
            write_zigzag_i32(5, out);
            write_bytes(sv, out);
        }
        VariantRef::Array(_) | VariantRef::Object(_) => {
            return Err(WriteError::UnsupportedValue(
                "unsupported nested variant container for Avro union encoding",
            ));
        }
    }
    Ok(())
}

pub(super) fn encode_scalar(
    val: &ScalarValue,
    ty: &AvroType,
    out: &mut Vec<u8>,
) -> Result<(), WriteError> {
    if let Some((null_idx, inner)) = ty.as_nullable_union() {
        if val.is_null_or_absent() {
            write_zigzag_i32(i32::from(null_idx), out);
            return Ok(());
        }
        let val_idx = 1 - null_idx;
        write_zigzag_i32(i32::from(val_idx), out);
        return encode_scalar(val, inner, out);
    }

    match (val, ty) {
        (ScalarValue::Null, AvroType::Null) => Ok(()),
        (ScalarValue::Bool(b), AvroType::Boolean) => {
            out.push(u8::from(*b));
            Ok(())
        }
        (ScalarValue::Int32(v), AvroType::Int(_)) => {
            write_zigzag_i32(*v, out);
            Ok(())
        }
        (ScalarValue::Date32(d), AvroType::Int(_)) => {
            write_zigzag_i32(*d, out);
            Ok(())
        }
        (ScalarValue::Int64(v), AvroType::Long(_)) => {
            write_zigzag_i64(*v, out);
            Ok(())
        }
        (ScalarValue::Int32(v), AvroType::Long(_)) => {
            write_zigzag_i64(i64::from(*v), out);
            Ok(())
        }
        (ScalarValue::UInt64(v), AvroType::Bytes(Some(AvroLogicalType::Decimal { .. }))) => {
            encode_decimal_be_minimal(i128::from(*v), out);
            Ok(())
        }
        (ScalarValue::Int64(v), AvroType::Bytes(Some(AvroLogicalType::Decimal { .. }))) => {
            encode_decimal_be_minimal(i128::from(*v), out);
            Ok(())
        }
        (ScalarValue::Int32(v), AvroType::Bytes(Some(AvroLogicalType::Decimal { .. }))) => {
            encode_decimal_be_minimal(i128::from(*v), out);
            Ok(())
        }
        (ScalarValue::Timestamp64 { ticks, unit, .. }, AvroType::Long(Some(lt))) => {
            let scaled = scale_ts_ticks(*ticks, *unit, *lt)?;
            write_zigzag_i64(scaled, out);
            Ok(())
        }
        (ScalarValue::Float64(v), AvroType::Double) => {
            out.extend_from_slice(&v.to_le_bytes());
            Ok(())
        }
        (ScalarValue::Float64(v), AvroType::Float) => {
            out.extend_from_slice(&(*v as f32).to_le_bytes());
            Ok(())
        }
        (
            ScalarValue::Decimal128 { value, .. },
            AvroType::Bytes(Some(AvroLogicalType::Decimal { precision, .. })),
        ) => {
            if !fits_decimal_precision(*value, *precision) {
                return Err(WriteError::UnsupportedValue(
                    "decimal value exceeds declared Avro precision",
                ));
            }
            encode_decimal_be_minimal(*value, out);
            Ok(())
        }
        (ScalarValue::Decimal128 { value, .. }, AvroType::Bytes(_)) => {
            encode_decimal_be_minimal(*value, out);
            Ok(())
        }
        (ScalarValue::Utf8(s), AvroType::String(_)) => {
            write_bytes(s.as_bytes(), out);
            Ok(())
        }
        (ScalarValue::Binary(b), AvroType::Bytes(_)) => {
            write_bytes(b, out);
            Ok(())
        }
        (ScalarValue::List(items), AvroType::Array(elem_ty)) => {
            if !items.is_empty() {
                write_zigzag_i64(items.len() as i64, out);
                for it in items {
                    encode_scalar(it, elem_ty, out)?;
                }
            }
            out.push(0);
            Ok(())
        }
        (ScalarValue::Struct(fields), AvroType::Record(rec)) => {
            if fields.len() != rec.fields.len() {
                return Err(WriteError::UnsupportedValue(
                    "avro struct field count mismatch",
                ));
            }
            for ((_, fv), af) in fields.iter().zip(rec.fields.iter()) {
                encode_scalar(fv, &af.schema, out)?;
            }
            Ok(())
        }
        (other, AvroType::Union(bs)) if bs.len() >= 6 => {
            // Variant union: [null, boolean, long, double, bytes, string]
            match other {
                ScalarValue::Null | ScalarValue::Absent => {
                    write_zigzag_i32(0, out);
                    Ok(())
                }
                ScalarValue::Bool(b) => {
                    write_zigzag_i32(1, out);
                    out.push(u8::from(*b));
                    Ok(())
                }
                ScalarValue::Int32(v) => {
                    write_zigzag_i32(2, out);
                    write_zigzag_i64(i64::from(*v), out);
                    Ok(())
                }
                ScalarValue::Date32(d) => {
                    write_zigzag_i32(2, out);
                    write_zigzag_i64(i64::from(*d), out);
                    Ok(())
                }
                ScalarValue::Int64(v) => {
                    write_zigzag_i32(2, out);
                    write_zigzag_i64(*v, out);
                    Ok(())
                }
                ScalarValue::Timestamp64 { ticks, .. } => {
                    write_zigzag_i32(2, out);
                    write_zigzag_i64(*ticks, out);
                    Ok(())
                }
                ScalarValue::UInt64(u) => {
                    if let Ok(iv) = i64::try_from(*u) {
                        write_zigzag_i32(2, out);
                        write_zigzag_i64(iv, out);
                    } else {
                        let s = alloc::format!("{u}");
                        write_zigzag_i32(5, out);
                        write_bytes(s.as_bytes(), out);
                    }
                    Ok(())
                }
                ScalarValue::Decimal128 { value, scale, .. } => {
                    let mut s = String::new();
                    crate::model::write::format_decimal128(*value, *scale, &mut s);
                    write_zigzag_i32(5, out);
                    write_bytes(s.as_bytes(), out);
                    Ok(())
                }
                ScalarValue::Float64(v) => {
                    write_zigzag_i32(3, out);
                    out.extend_from_slice(&v.to_le_bytes());
                    Ok(())
                }
                ScalarValue::Binary(b) => {
                    write_zigzag_i32(4, out);
                    write_bytes(b, out);
                    Ok(())
                }
                ScalarValue::Utf8(s) => {
                    write_zigzag_i32(5, out);
                    write_bytes(s.as_bytes(), out);
                    Ok(())
                }
                ScalarValue::Variant(b) => {
                    use crate::model::columnar::decode_variant_framed;
                    let vr = decode_variant_framed(b)
                        .and_then(|(m, v)| VariantRef::decode(m, v))
                        .ok_or(WriteError::UnsupportedValue(
                            "malformed framed variant payload",
                        ))?;
                    encode_variant_ref(vr, out)
                }
                _ => Err(WriteError::UnsupportedValue(
                    "unsupported value type for Avro variant union encoding",
                )),
            }
        }
        _ => Err(WriteError::UnsupportedValue(
            "value type does not match target Avro schema",
        )),
    }
}

#[inline]
fn scale_ts_ticks(ticks: i64, unit: TimeUnit, lt: AvroLogicalType) -> Result<i64, WriteError> {
    match (unit, lt) {
        (
            TimeUnit::Second,
            AvroLogicalType::TimestampMillis | AvroLogicalType::LocalTimestampMillis,
        ) => ticks.checked_mul(1_000).ok_or(WriteError::UnsupportedValue(
            "timestamp-millis overflows i64 when scaling seconds",
        )),
        (
            TimeUnit::Nanosecond,
            AvroLogicalType::TimestampMicros | AvroLogicalType::LocalTimestampMicros,
        ) => Ok(ticks.div_euclid(1_000)),
        _ => Ok(ticks),
    }
}

/// Direct borrowed column encoder avoiding per-cell `ScalarValue` materialization.
enum ColEnc<'a> {
    Null,
    Bool(&'a [u8], Option<&'a ValidityBitmap>, Option<u8>),
    I32(&'a [i32], Option<&'a ValidityBitmap>, Option<u8>),
    I64(&'a [i64], Option<&'a ValidityBitmap>, Option<u8>),
    U64Dec(&'a [u64], Option<&'a ValidityBitmap>, Option<u8>),
    F64(&'a [f64], Option<&'a ValidityBitmap>, Option<u8>),
    TsI64(
        &'a [i64],
        TimeUnit,
        AvroLogicalType,
        Option<&'a ValidityBitmap>,
        Option<u8>,
    ),
    DecI32(&'a [i32], u8, Option<&'a ValidityBitmap>, Option<u8>),
    DecI64(&'a [i64], u8, Option<&'a ValidityBitmap>, Option<u8>),
    DecI128(&'a [i128], u8, Option<&'a ValidityBitmap>, Option<u8>),
    Str(
        &'a [crate::model::columnar::StringView],
        &'a [crate::model::columnar::BufferBacking<'a>],
        Option<&'a ValidityBitmap>,
        Option<u8>,
    ),
    DictStr(
        &'a DictKeys,
        &'a [crate::model::columnar::StringView],
        &'a [crate::model::columnar::BufferBacking<'a>],
        Option<&'a ValidityBitmap>,
        Option<&'a ValidityBitmap>,
        Option<u8>,
    ),
    Variant(&'a VariantColumn<'a>, Option<&'a ValidityBitmap>),
    Fallback(&'a ColumnVector<'a>, &'a AvroType),
}

impl<'a> ColEnc<'a> {
    fn from_col(col: &'a ColumnVector<'a>, field: &'a AvroField) -> Self {
        let null_idx = field.schema.as_nullable_union().map(|(ni, _)| ni);
        let inner = field
            .schema
            .as_nullable_union()
            .map_or(&field.schema, |(_, t)| t);
        let bm = col.validity();
        match (&col.data, inner) {
            (_, AvroType::Null) => Self::Null,
            (ColumnData::FlatBool(v), AvroType::Boolean) => Self::Bool(v, bm, null_idx),
            (ColumnData::FlatI32(v), AvroType::Int(_)) => Self::I32(v, bm, null_idx),
            (ColumnData::FlatI64(v), AvroType::Long(None)) => Self::I64(v, bm, null_idx),
            (ColumnData::FlatI64(v), AvroType::Long(Some(lt))) => {
                let unit = match col.logical_type.unwrap_dict() {
                    LogicalType::Timestamp64 { unit, .. } => *unit,
                    _ => TimeUnit::Nanosecond,
                };
                Self::TsI64(v, unit, *lt, bm, null_idx)
            }
            (ColumnData::FlatU64(v), AvroType::Bytes(Some(AvroLogicalType::Decimal { .. }))) => {
                Self::U64Dec(v, bm, null_idx)
            }
            (ColumnData::FlatF64(v), AvroType::Double) => Self::F64(v, bm, null_idx),
            (
                ColumnData::FlatI32(v),
                AvroType::Bytes(Some(AvroLogicalType::Decimal { precision, .. })),
            ) => Self::DecI32(v, *precision, bm, null_idx),
            (
                ColumnData::FlatI64(v),
                AvroType::Bytes(Some(AvroLogicalType::Decimal { precision, .. })),
            ) => Self::DecI64(v, *precision, bm, null_idx),
            (
                ColumnData::FlatI128(v),
                AvroType::Bytes(Some(AvroLogicalType::Decimal { precision, .. })),
            ) => Self::DecI128(v, *precision, bm, null_idx),
            (
                ColumnData::StringView { views, buffers },
                AvroType::String(_) | AvroType::Bytes(_),
            ) => Self::Str(views, buffers.as_slice(), bm, null_idx),
            (ColumnData::Dictionary { keys, values }, AvroType::String(_) | AvroType::Bytes(_)) => {
                if let ColumnData::StringView { views, buffers } = &values.data {
                    Self::DictStr(
                        keys,
                        views,
                        buffers.as_slice(),
                        bm,
                        values.validity(),
                        null_idx,
                    )
                } else {
                    Self::Fallback(col, &field.schema)
                }
            }
            (ColumnData::Variant(vc), AvroType::Union(bs)) if bs.len() >= 6 => {
                Self::Variant(vc, bm)
            }
            _ => Self::Fallback(col, &field.schema),
        }
    }

    #[inline]
    fn write_row(&self, phys: usize, out: &mut Vec<u8>) -> Result<(), WriteError> {
        #[inline]
        fn tag_valid(null_idx: Option<u8>, out: &mut Vec<u8>) {
            if let Some(ni) = null_idx {
                out.push((1 - ni) << 1);
            }
        }
        #[inline]
        fn tag_null(null_idx: Option<u8>, out: &mut Vec<u8>) {
            if let Some(ni) = null_idx {
                out.push(ni << 1);
            }
        }
        match *self {
            Self::Null => Ok(()),
            Self::Bool(v, bm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    tag_valid(ni, out);
                    out.push(u8::from(v[phys] != 0));
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::I32(v, bm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    tag_valid(ni, out);
                    write_zigzag_i32(v[phys], out);
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::I64(v, bm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    tag_valid(ni, out);
                    write_zigzag_i64(v[phys], out);
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::U64Dec(v, bm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    tag_valid(ni, out);
                    encode_decimal_be_minimal(i128::from(v[phys]), out);
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::F64(v, bm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    tag_valid(ni, out);
                    out.extend_from_slice(&v[phys].to_le_bytes());
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::TsI64(v, unit, lt, bm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    let scaled = scale_ts_ticks(v[phys], unit, lt)?;
                    tag_valid(ni, out);
                    write_zigzag_i64(scaled, out);
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::DecI32(v, prec, bm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    let x = i128::from(v[phys]);
                    if !fits_decimal_precision(x, prec) {
                        return Err(WriteError::UnsupportedValue(
                            "decimal value exceeds declared Avro precision",
                        ));
                    }
                    tag_valid(ni, out);
                    encode_decimal_be_minimal(x, out);
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::DecI64(v, prec, bm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    let x = i128::from(v[phys]);
                    if !fits_decimal_precision(x, prec) {
                        return Err(WriteError::UnsupportedValue(
                            "decimal value exceeds declared Avro precision",
                        ));
                    }
                    tag_valid(ni, out);
                    encode_decimal_be_minimal(x, out);
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::DecI128(v, prec, bm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    let x = v[phys];
                    if !fits_decimal_precision(x, prec) {
                        return Err(WriteError::UnsupportedValue(
                            "decimal value exceeds declared Avro precision",
                        ));
                    }
                    tag_valid(ni, out);
                    encode_decimal_be_minimal(x, out);
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::Str(views, bufs, bm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    tag_valid(ni, out);
                    write_bytes(views[phys].as_bytes(bufs), out);
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::DictStr(keys, views, bufs, bm, dvm, ni) => {
                if bm.is_none_or(|m| m.is_valid(phys)) {
                    let k = match keys {
                        DictKeys::U16(kv) => kv[phys] as usize,
                        DictKeys::U32(kv) => kv[phys] as usize,
                    };
                    if dvm.is_none_or(|m| m.is_valid(k)) {
                        tag_valid(ni, out);
                        write_bytes(views[k].as_bytes(bufs), out);
                    } else {
                        tag_null(ni, out);
                    }
                } else {
                    tag_null(ni, out);
                }
                Ok(())
            }
            Self::Variant(vc, bm) => {
                if bm.is_some_and(|m| !m.is_valid(phys)) {
                    write_zigzag_i32(0, out);
                    Ok(())
                } else {
                    let vr = vc.value_ref(phys).ok_or(WriteError::UnsupportedValue(
                        "malformed VariantColumn entry for Avro encoding",
                    ))?;
                    encode_variant_ref(vr, out)
                }
            }
            Self::Fallback(col, ty) => {
                let scalar = col.slice_row_typed_scalar(phys);
                encode_scalar(&scalar, ty, out)
            }
        }
    }
}

/// Streaming [`FormatBatchWriter`] emitting Apache Avro 1.11.1 Object Container Files.
pub struct AvroBatchWriter {
    opts: AvroWriteOptions,
    sync_marker: [u8; AVRO_SYNC_SIZE],
    root_fields: Vec<AvroField>,
    raw_block: Vec<u8>,
    comp_buf: Vec<u8>,
    buffered_rows: usize,
    bytes_written: u64,
    started: bool,
    finished: bool,
}

impl AvroBatchWriter {
    /// Creates a new [`AvroBatchWriter`] with explicit [`AvroWriteOptions`].
    #[must_use]
    pub fn new(opts: AvroWriteOptions) -> Self {
        let sync_marker = opts.resolve_sync_marker();
        Self {
            opts,
            sync_marker,
            root_fields: Vec::new(),
            raw_block: Vec::new(),
            comp_buf: Vec::new(),
            buffered_rows: 0,
            bytes_written: 0,
            started: false,
            finished: false,
        }
    }

    /// Constructs an [`AvroBatchWriter`] from generic [`WriteOptions`].
    pub fn from_write_options(_opts: WriteOptions) -> Result<Self, WriteError> {
        Ok(Self::new(AvroWriteOptions::default()))
    }

    fn flush_block(&mut self, out: &mut dyn ByteWrite) -> Result<(), WriteError> {
        if self.buffered_rows == 0 {
            return Ok(());
        }
        let n = write_avro_block(
            self.opts.codec,
            self.buffered_rows,
            &self.raw_block,
            &self.sync_marker,
            &mut self.comp_buf,
            out,
        )
        .map_err(map_err)?;
        self.bytes_written = self.bytes_written.saturating_add(n);
        self.raw_block.clear();
        self.buffered_rows = 0;
        Ok(())
    }
}

impl FormatBatchWriter for AvroBatchWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Avro
    }

    fn begin(
        &mut self,
        names: &[&str],
        schema: &[LogicalType],
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if self.started {
            return Err(WriteError::BadOption("begin called twice"));
        }
        if names.len() != schema.len() {
            return Err(WriteError::BadOption("column_names length mismatch"));
        }
        let root = build_root_record(names, schema)?;
        let mut schema_json = String::new();
        write_avro_type_json(&root, &mut schema_json);
        let AvroType::Record(rec) = root else {
            unreachable!();
        };
        self.root_fields = rec.fields;
        let written = write_avro_header(&schema_json, self.opts.codec, &self.sync_marker, out)
            .map_err(map_err)?;
        self.bytes_written = self.bytes_written.saturating_add(written);
        self.started = true;
        Ok(())
    }

    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if !self.started || self.finished {
            return Err(WriteError::BadOption(
                "write_batch called outside begin..finish",
            ));
        }
        if batch.columns.len() != self.root_fields.len() {
            return Err(WriteError::BadOption("batch column count mismatch"));
        }
        let block_cap = self.opts.rows_per_block.max(1);
        let encs: Vec<ColEnc<'_>> = batch
            .columns
            .iter()
            .zip(self.root_fields.iter())
            .map(|(c, f)| ColEnc::from_col(c, f))
            .collect();
        let sel = batch.sel.as_deref();
        for row_idx in 0..batch.len() {
            let phys = sel.map_or(row_idx, |s| s[row_idx] as usize);
            for enc in &encs {
                enc.write_row(phys, &mut self.raw_block)?;
            }
            self.buffered_rows += 1;
            if self.buffered_rows >= block_cap {
                let n = write_avro_block(
                    self.opts.codec,
                    self.buffered_rows,
                    &self.raw_block,
                    &self.sync_marker,
                    &mut self.comp_buf,
                    out,
                )
                .map_err(map_err)?;
                self.bytes_written = self.bytes_written.saturating_add(n);
                self.raw_block.clear();
                self.buffered_rows = 0;
            }
        }
        Ok(())
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        if self.finished {
            return Ok(WriteReport {
                bytes_written: self.bytes_written,
                dropped_facts: Default::default(),
            });
        }
        if !self.started {
            return Err(WriteError::BadOption("finish called before begin"));
        }
        self.flush_block(out)?;
        self.finished = true;
        Ok(WriteReport {
            bytes_written: self.bytes_written,
            dropped_facts: Default::default(),
        })
    }
}

/// Convenience helper serializing columnar batches into an Avro OCF byte vector.
pub fn write_avro_file(
    names: &[&str],
    schema: &[LogicalType],
    batches: &[VectorBatch<'_>],
    opts: AvroWriteOptions,
) -> Result<Vec<u8>, WriteError> {
    let mut out = Vec::new();
    let mut w = AvroBatchWriter::new(opts);
    w.begin(names, schema, &mut out)?;
    for b in batches {
        w.write_batch(b, &mut out)?;
    }
    w.finish(&mut out)?;
    Ok(out)
}
