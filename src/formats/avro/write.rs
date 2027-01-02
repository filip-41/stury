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
    BATCH_SIZE, ColumnData, ColumnVector, DecodedSlice, LogicalType, PhysData, ScalarValue,
    TimeUnit, VariantRef, VectorBatch, decode_variant_framed,
};
use crate::model::format::FormatId;
use crate::model::value_view::ValueView;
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
fn encode_variant_view(val: ValueView<'_>, out: &mut Vec<u8>) -> Result<(), WriteError> {
    // Variant union: [null, boolean, long, double, bytes, string]
    match val {
        ValueView::Null | ValueView::Absent => write_zigzag_i32(0, out),
        ValueView::Bool(b) => {
            write_zigzag_i32(1, out);
            out.push(u8::from(b));
        }
        ValueView::Int32(v) | ValueView::Date32(v) => {
            write_zigzag_i32(2, out);
            write_zigzag_i64(i64::from(v), out);
        }
        ValueView::Int64(v) | ValueView::Timestamp64 { ticks: v, .. } => {
            write_zigzag_i32(2, out);
            write_zigzag_i64(v, out);
        }
        ValueView::UInt64(u) => {
            if let Ok(iv) = i64::try_from(u) {
                write_zigzag_i32(2, out);
                write_zigzag_i64(iv, out);
            } else {
                let mut b20 = [0u8; 20];
                let s = crate::model::write::format_u64_buf(u, &mut b20);
                write_zigzag_i32(5, out);
                write_bytes(s, out);
            }
        }
        ValueView::Decimal128 { value, scale, .. } => {
            struct StackAscii {
                buf: [u8; 176],
                len: usize,
            }
            impl crate::model::write::AsciiSink for StackAscii {
                #[inline(always)]
                fn push_ascii(&mut self, b: u8) {
                    self.buf[self.len] = b;
                    self.len += 1;
                }
                #[inline(always)]
                fn extend_ascii(&mut self, s: &[u8]) {
                    self.buf[self.len..self.len + s.len()].copy_from_slice(s);
                    self.len += s.len();
                }
                #[inline(always)]
                fn reserve_extra(&mut self, _additional: usize) {}
            }
            let mut sbuf = StackAscii {
                buf: [0u8; 176],
                len: 0,
            };
            crate::model::write::write_decimal128_bytes(value.get(), scale, &mut sbuf);
            write_zigzag_i32(5, out);
            write_bytes(&sbuf.buf[..sbuf.len], out);
        }
        ValueView::Float64(v) => {
            write_zigzag_i32(3, out);
            out.extend_from_slice(&v.to_le_bytes());
        }
        ValueView::Binary(b) => {
            write_zigzag_i32(4, out);
            write_bytes(b, out);
        }
        ValueView::Utf8(s) => {
            write_zigzag_i32(5, out);
            write_bytes(s, out);
        }
        ValueView::Variant(b) => {
            let vr = decode_variant_framed(b)
                .and_then(|(m, v)| VariantRef::decode(m, v))
                .ok_or(WriteError::UnsupportedValue(
                    "malformed framed variant payload",
                ))?;
            return encode_variant_ref(vr, out);
        }
        _ => {
            return Err(WriteError::UnsupportedValue(
                "unsupported value type for Avro variant union encoding",
            ));
        }
    }
    Ok(())
}

#[inline]
fn encode_variant_ref(vr: VariantRef<'_>, out: &mut Vec<u8>) -> Result<(), WriteError> {
    match vr {
        VariantRef::Decimal4 { value, scale: 0 } => {
            write_zigzag_i32(2, out);
            write_zigzag_i64(i64::from(value), out);
            Ok(())
        }
        VariantRef::Decimal8 { value, scale: 0 } => {
            write_zigzag_i32(2, out);
            write_zigzag_i64(value, out);
            Ok(())
        }
        _ => {
            let view = vr.as_value_view().ok_or(WriteError::UnsupportedValue(
                "unsupported nested variant container for Avro union encoding",
            ))?;
            encode_variant_view(view, out)
        }
    }
}

fn encode_value_view(
    val: ValueView<'_>,
    ty: &AvroType,
    out: &mut Vec<u8>,
) -> Result<(), WriteError> {
    if let Some((null_idx, inner)) = ty.as_nullable_union() {
        if val.is_null_or_absent() {
            write_zigzag_i32(i32::from(null_idx), out);
            return Ok(());
        }
        write_zigzag_i32(i32::from(1 - null_idx), out);
        return encode_value_view(val, inner, out);
    }

    match (val, ty) {
        (ValueView::Null | ValueView::Absent, AvroType::Null) => Ok(()),
        (ValueView::Bool(b), AvroType::Boolean) => {
            out.push(u8::from(b));
            Ok(())
        }
        (ValueView::Int32(v) | ValueView::Date32(v), AvroType::Int(_)) => {
            write_zigzag_i32(v, out);
            Ok(())
        }
        (ValueView::Int64(v), AvroType::Long(_)) => {
            write_zigzag_i64(v, out);
            Ok(())
        }
        (ValueView::Int32(v), AvroType::Long(_)) => {
            write_zigzag_i64(i64::from(v), out);
            Ok(())
        }
        (ValueView::Timestamp64 { ticks, unit, .. }, AvroType::Long(Some(lt))) => {
            write_zigzag_i64(scale_ts_ticks(ticks, unit, *lt)?, out);
            Ok(())
        }
        (ValueView::UInt64(v), AvroType::Bytes(Some(AvroLogicalType::Decimal { .. }))) => {
            encode_decimal_be_minimal(i128::from(v), out);
            Ok(())
        }
        (ValueView::Int64(v), AvroType::Bytes(Some(AvroLogicalType::Decimal { .. }))) => {
            encode_decimal_be_minimal(i128::from(v), out);
            Ok(())
        }
        (ValueView::Int32(v), AvroType::Bytes(Some(AvroLogicalType::Decimal { .. }))) => {
            encode_decimal_be_minimal(i128::from(v), out);
            Ok(())
        }
        (ValueView::Float64(v), AvroType::Double) => {
            out.extend_from_slice(&v.to_le_bytes());
            Ok(())
        }
        (ValueView::Float64(v), AvroType::Float) => {
            out.extend_from_slice(&(v as f32).to_le_bytes());
            Ok(())
        }
        (
            ValueView::Decimal128 { value, .. },
            AvroType::Bytes(Some(AvroLogicalType::Decimal { precision, .. })),
        ) => {
            let x = value.get();
            if !fits_decimal_precision(x, *precision) {
                return Err(WriteError::UnsupportedValue(
                    "decimal value exceeds declared Avro precision",
                ));
            }
            encode_decimal_be_minimal(x, out);
            Ok(())
        }
        (ValueView::Decimal128 { value, .. }, AvroType::Bytes(_)) => {
            encode_decimal_be_minimal(value.get(), out);
            Ok(())
        }
        (ValueView::Utf8(b), AvroType::String(_)) | (ValueView::Binary(b), AvroType::Bytes(_)) => {
            write_bytes(b, out);
            Ok(())
        }
        (ValueView::List(items), AvroType::Array(elem_ty)) => {
            if !items.is_empty() {
                write_zigzag_i64(items.len() as i64, out);
                for it in items {
                    encode_value_view(it.as_view(), elem_ty, out)?;
                }
            }
            out.push(0);
            Ok(())
        }
        (ValueView::Struct(fields), AvroType::Record(rec)) => {
            if fields.len() != rec.fields.len() {
                return Err(WriteError::UnsupportedValue(
                    "avro struct field count mismatch",
                ));
            }
            for ((_, fv), af) in fields.iter().zip(rec.fields.iter()) {
                encode_value_view(fv.as_view(), &af.schema, out)?;
            }
            Ok(())
        }
        (other, AvroType::Union(bs)) if bs.len() >= 6 => encode_variant_view(other, out),
        _ => Err(WriteError::UnsupportedValue(
            "value type does not match target Avro schema",
        )),
    }
}

pub(super) fn encode_scalar(
    val: &ScalarValue,
    ty: &AvroType,
    out: &mut Vec<u8>,
) -> Result<(), WriteError> {
    encode_value_view(val.as_view(), ty, out)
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
        let decoded: Vec<DecodedSlice<'_>> =
            batch.columns.iter().map(ColumnVector::decode).collect();
        let sel = batch.sel.as_deref();
        for row_idx in 0..batch.len() {
            let phys = sel.map_or(row_idx, |s| s[row_idx] as usize);
            for ((col, &dec), field) in batch
                .columns
                .iter()
                .zip(decoded.iter())
                .zip(self.root_fields.iter())
            {
                if let PhysData::Variant(vc) = dec.data
                    && matches!(&field.schema, AvroType::Union(bs) if bs.len() >= 6)
                {
                    if !dec.is_valid(phys) {
                        write_zigzag_i32(0, &mut self.raw_block);
                    } else {
                        let vr = vc.value_ref(dec.encoding.map_row(phys)).ok_or(
                            WriteError::UnsupportedValue(
                                "malformed VariantColumn entry for Avro encoding",
                            ),
                        )?;
                        encode_variant_ref(vr, &mut self.raw_block)?;
                    }
                } else if let ColumnData::Dictionary { values, .. } = &col.data
                    && dec.is_valid(phys)
                    && values
                        .validity()
                        .is_some_and(|m| !m.is_valid(dec.encoding.map_row(phys)))
                {
                    encode_value_view(ValueView::Null, &field.schema, &mut self.raw_block)?;
                } else if let Some(view) = dec.row_view(phys) {
                    encode_value_view(view, &field.schema, &mut self.raw_block)?;
                } else {
                    let scalar = col.slice_row_typed_scalar(phys);
                    encode_scalar(&scalar, &field.schema, &mut self.raw_block)?;
                }
            }
            self.buffered_rows += 1;
            if self.buffered_rows >= block_cap {
                self.flush_block(out)?;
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
