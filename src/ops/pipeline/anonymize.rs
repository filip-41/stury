//! In-process `VectorBatch` column anonymization reusing `crate::ops::anonymize` with zero
//! intermediate JSON serialization (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::host::CancelToken;
use crate::model::columnar::{
    BufferBacking, BufferBackingList, ColumnData, ColumnVector, LogicalType, OwnedBatch,
    ScalarValue, StringView, TimeUnit, ValidityBitmap, VariantRef, decode_variant_framed,
    widen_logical_type,
};
use crate::model::decimal::decimal_to_f64;
use crate::model::value_view::ValueView;
use crate::model::write::{
    JsonSink, write_date32_bytes, write_decimal128_bytes, write_i64_bytes, write_i128_bytes,
    write_timestamp64_bytes, write_u64_bytes, write_variant_ref_json,
};
use crate::ops::anonymize::transform::{
    MAX_CIVIL_DAYS, MIN_CIVIL_DAYS, anon_numeric_bucket, anon_numeric_jitter,
};
use crate::ops::anonymize::{
    AnonClass, Anonymizer, build_scope, compute_date_shift, format_rule_path,
};

use super::PipelineError;

const MAX_PACK_BUF_BYTES: usize = 64 * 1024;

/// Aggregate counters collected during an in-process anonymize stage (zero raw values).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AnonBatchStats {
    /// Total cells transformed across all matched columns.
    pub cells_transformed: u64,
    /// Number of columns dropped by `AnonClass::Drop` rules.
    pub columns_dropped: usize,
    /// Total date values clamped to `[0001-01-01, 9999-12-31]`.
    pub dates_clamped: u64,
}

/// Direct `StringView` column builder avoiding intermediate `Vec<ScalarValue>` double-copies.
struct Utf8ColBuilder {
    views: Vec<StringView>,
    cur: Vec<u8>,
    buffers: BufferBackingList<'static>,
    valid: ValidityBitmap,
    any_null: bool,
}

impl Utf8ColBuilder {
    fn with_capacity(n_rows: usize) -> Self {
        Self {
            views: Vec::with_capacity(n_rows),
            cur: Vec::new(),
            buffers: BufferBackingList::Empty,
            valid: ValidityBitmap::all_valid(n_rows),
            any_null: false,
        }
    }

    #[inline]
    fn push_null(&mut self, row: usize) {
        self.views.push(StringView::EMPTY);
        self.valid.set_null(row);
        self.any_null = true;
    }

    #[inline]
    fn push_str(&mut self, s: &str) -> Result<(), PipelineError> {
        let b = s.as_bytes();
        if let Some(inline) = StringView::try_new_inline(b) {
            self.views.push(inline);
        } else {
            if !self.cur.is_empty() && self.cur.len().saturating_add(b.len()) > MAX_PACK_BUF_BYTES {
                let flushed = core::mem::take(&mut self.cur);
                let _ = self.buffers.push(BufferBacking::from_vec(flushed));
            }
            let bidx = u32::try_from(self.buffers.len()).map_err(|_| {
                PipelineError::Stage(String::from("anonymize buffer index overflow"))
            })?;
            let off = u32::try_from(self.cur.len()).map_err(|_| {
                PipelineError::Stage(String::from("anonymize buffer offset overflow"))
            })?;
            self.cur.extend_from_slice(b);
            self.views.push(StringView::new_outline(b, bidx, off));
        }
        Ok(())
    }

    fn finish(mut self) -> ColumnVector<'static> {
        if !self.cur.is_empty() {
            let _ = self.buffers.push(BufferBacking::from_vec(self.cur));
        }
        ColumnVector::with_validity(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: self.views,
                buffers: self.buffers,
            },
            self.any_null.then_some(self.valid),
        )
    }
}

fn variant_ref_to_string<'a>(vref: VariantRef<'_>, buf: &'a mut String) -> Option<&'a str> {
    buf.clear();
    match vref {
        VariantRef::Null => return None,
        VariantRef::Bool(b) => buf.push_str(if b { "true" } else { "false" }),
        VariantRef::Int8(v) => write_i64_bytes(i64::from(v), buf),
        VariantRef::Int16(v) => write_i64_bytes(i64::from(v), buf),
        VariantRef::Int32(v) => write_i64_bytes(i64::from(v), buf),
        VariantRef::Int64(v) => write_i64_bytes(v, buf),
        VariantRef::Float64(f) => {
            let _ = core::fmt::write(buf, format_args!("{f}"));
        }
        VariantRef::Decimal4 { value, scale } => {
            write_decimal128_bytes(i128::from(value), scale, buf);
        }
        VariantRef::Decimal8 { value, scale } => {
            write_decimal128_bytes(i128::from(value), scale, buf);
        }
        VariantRef::Decimal16 { value, scale } => {
            write_decimal128_bytes(value, scale, buf);
        }
        VariantRef::Date32(d) => write_date32_bytes(d, buf),
        VariantRef::Timestamp64 { ticks, unit, tz_id } => {
            write_timestamp64_bytes(ticks, unit, tz_id, buf);
        }
        VariantRef::Str(b) => {
            let s = core::str::from_utf8(b).ok()?;
            buf.push_str(s);
        }
        VariantRef::Binary(b) => {
            crate::model::write::encode_hex_lower(b, buf);
        }
        VariantRef::Array(_) | VariantRef::Object(_) => {
            let mut tmp = Vec::new();
            let mut sink = JsonSink::compact_direct(&mut tmp);
            write_variant_ref_json(vref, 0, &mut sink).ok()?;
            sink.flush_buf().ok()?;
            let s = core::str::from_utf8(&tmp).ok()?;
            buf.push_str(s);
        }
    }
    Some(buf.as_str())
}

fn value_view_to_string<'a>(view: ValueView<'_>, buf: &'a mut String) -> Option<&'a str> {
    buf.clear();
    match view {
        ValueView::Null | ValueView::Absent => return None,
        ValueView::Bool(b) => buf.push_str(if b { "true" } else { "false" }),
        ValueView::Int32(v) => write_i64_bytes(i64::from(v), buf),
        ValueView::Int64(v) => write_i64_bytes(v, buf),
        ValueView::UInt64(v) => write_u64_bytes(v, buf),
        ValueView::Int128(v) => write_i128_bytes(v.get(), buf),
        ValueView::Decimal128 { value, scale, .. } => {
            write_decimal128_bytes(value.get(), scale, buf);
        }
        ValueView::Date32(d) => write_date32_bytes(d, buf),
        ValueView::Timestamp64 { ticks, unit, tz_id } => {
            write_timestamp64_bytes(ticks, unit, tz_id, buf);
        }
        ValueView::Float64(f) => {
            let _ = core::fmt::write(buf, format_args!("{f}"));
        }
        ValueView::Utf8(b) => {
            let s = core::str::from_utf8(b).ok()?;
            buf.push_str(s);
        }
        ValueView::Binary(b) => {
            crate::model::write::encode_hex_lower(b, buf);
        }
        ValueView::Variant(raw) => {
            let (meta, val) = decode_variant_framed(raw)?;
            let vref = VariantRef::decode(meta, val)?;
            return variant_ref_to_string(vref, buf);
        }
        _ => return None,
    }
    Some(buf.as_str())
}

fn variant_ref_to_f64(vref: VariantRef<'_>) -> Option<f64> {
    match vref {
        VariantRef::Int8(v) => Some(f64::from(v)),
        VariantRef::Int16(v) => Some(f64::from(v)),
        VariantRef::Int32(v) => Some(f64::from(v)),
        VariantRef::Int64(v) => Some(v as f64),
        VariantRef::Float64(f) if f.is_finite() => Some(f),
        VariantRef::Decimal4 { value, scale } => {
            let f = decimal_to_f64(i128::from(value), scale);
            f.is_finite().then_some(f)
        }
        VariantRef::Decimal8 { value, scale } => {
            let f = decimal_to_f64(i128::from(value), scale);
            f.is_finite().then_some(f)
        }
        VariantRef::Decimal16 { value, scale } => {
            let f = decimal_to_f64(value, scale);
            f.is_finite().then_some(f)
        }
        VariantRef::Str(b) => core::str::from_utf8(b)
            .ok()
            .and_then(|s| s.trim().parse::<f64>().ok())
            .filter(|f| f.is_finite()),
        _ => None,
    }
}

fn value_view_to_f64(view: ValueView<'_>) -> Option<f64> {
    match view {
        ValueView::Int32(v) => Some(f64::from(v)),
        ValueView::Int64(v) => Some(v as f64),
        ValueView::UInt64(v) => Some(v as f64),
        ValueView::Int128(v) => {
            let f = v.get() as f64;
            f.is_finite().then_some(f)
        }
        ValueView::Float64(f) if f.is_finite() => Some(f),
        ValueView::Decimal128 { value, scale, .. } => {
            let f = decimal_to_f64(value.get(), scale);
            f.is_finite().then_some(f)
        }
        ValueView::Utf8(b) => core::str::from_utf8(b)
            .ok()
            .and_then(|s| s.trim().parse::<f64>().ok())
            .filter(|f| f.is_finite()),
        ValueView::Variant(raw) => {
            let (meta, val) = decode_variant_framed(raw)?;
            let vref = VariantRef::decode(meta, val)?;
            variant_ref_to_f64(vref)
        }
        _ => None,
    }
}

/// Replaces every valid row in `col` with `"[REDACTED]"` while preserving `NULL`s and `Absent`s.
fn redact_column(
    col: &ColumnVector<'_>,
    n_rows: usize,
    stats: &mut AnonBatchStats,
) -> Result<ColumnVector<'static>, PipelineError> {
    let mut builder = Utf8ColBuilder::with_capacity(n_rows);
    let mut absent_bm = col.absent().cloned();
    if absent_bm.is_none()
        && matches!(
            col.data,
            ColumnData::Constant {
                value: ScalarValue::Absent,
                ..
            }
        )
    {
        absent_bm = Some(ValidityBitmap::all_valid(n_rows));
    }
    for r in 0..n_rows {
        if !col.is_valid(r) {
            builder.push_null(r);
        } else {
            builder.push_str("[REDACTED]")?;
            stats.cells_transformed += 1;
        }
    }
    let mut out = builder.finish();
    if let Some(ab) = absent_bm {
        let valid = out.validity().cloned();
        out.set_validity_and_absent(valid, Some(Box::new(ab)));
    }
    Ok(out)
}

#[allow(clippy::too_many_arguments)]
fn anonymize_column(
    mut col: ColumnVector<'static>,
    path: &mut Vec<String>,
    anonymizer: &mut Anonymizer,
    key_bytes: &[u8],
    salt_tag: Option<&str>,
    stage_per_field: bool,
    entity_vals: Option<&[Option<String>]>,
    stats: &mut AnonBatchStats,
    scratch: &mut String,
    cancel: &dyn CancelToken,
) -> Result<Option<ColumnVector<'static>>, PipelineError> {
    if cancel.is_cancelled() {
        return Err(PipelineError::Cancelled);
    }
    let n_rows = col.len();
    let matched_rule = anonymizer.match_rule(path).cloned();

    // Materialize `Constant { value: Struct | List }` into container columns so nested rules
    // recurse cleanly instead of passing constant containers through untouched.
    if matches!(
        &col.data,
        ColumnData::Constant {
            value: ScalarValue::Struct(_) | ScalarValue::List(_),
            ..
        }
    ) {
        let validity = col.validity().cloned();
        let absent = col.absent().cloned().map(Box::new);
        let orig_ty = col.logical_type;
        match col.data {
            ColumnData::Constant {
                value: ScalarValue::Struct(fields),
                len,
            } => {
                let declared: Option<&[(Box<str>, LogicalType)]> = match &orig_ty {
                    LogicalType::Struct(fs) => Some(fs.as_ref()),
                    _ => None,
                };
                let mut cfields = Vec::with_capacity(fields.len());
                let mut ctypes = Vec::with_capacity(fields.len());
                for (i, (fname, fval)) in fields.into_iter().enumerate() {
                    let fty = declared
                        .and_then(|ds| {
                            ds.get(i)
                                .filter(|(n, _)| n == &fname)
                                .map(|(_, t)| t.clone())
                        })
                        .unwrap_or_else(|| fval.logical_type());
                    ctypes.push((fname.clone(), fty.clone()));
                    cfields.push((
                        fname,
                        ColumnVector::new(fty, ColumnData::Constant { value: fval, len }),
                    ));
                }
                col = ColumnVector::with_validity_and_absent(
                    LogicalType::Struct(ctypes.into()),
                    ColumnData::Struct {
                        fields: cfields,
                        len,
                    },
                    validity,
                    absent,
                );
            }
            ColumnData::Constant {
                value: ScalarValue::List(items),
                len,
            } => {
                let mut elem_ty = match orig_ty {
                    LogicalType::List(inner) => *inner,
                    _ => LogicalType::Null,
                };
                if elem_ty == LogicalType::Null {
                    for it in &items {
                        elem_ty = widen_logical_type(&elem_ty, &it.logical_type());
                    }
                }
                let mut offsets = Vec::with_capacity(len.saturating_add(1));
                offsets.push(0u32);
                let total = len.checked_mul(items.len()).ok_or_else(|| {
                    PipelineError::Stage(String::from("constant list element count overflow"))
                })?;
                let mut flat = Vec::with_capacity(total);
                let mut cur = 0u32;
                for r in 0..len {
                    let row_valid = validity.as_ref().is_none_or(|bm| bm.is_valid(r));
                    if row_valid && !items.is_empty() {
                        flat.extend(items.iter().cloned());
                        let add = u32::try_from(items.len()).map_err(|_| {
                            PipelineError::Stage(String::from("constant list offset overflow"))
                        })?;
                        cur = cur.checked_add(add).ok_or_else(|| {
                            PipelineError::Stage(String::from("constant list offset overflow"))
                        })?;
                    }
                    offsets.push(cur);
                }
                let values = if flat.is_empty() {
                    ColumnVector::new(
                        elem_ty.clone(),
                        ColumnData::Constant {
                            value: ScalarValue::Null,
                            len: 0,
                        },
                    )
                } else {
                    ColumnVector::try_from_scalars(elem_ty.clone(), &flat).ok_or_else(|| {
                        PipelineError::Stage(String::from("constant list materialization failed"))
                    })?
                };
                col = ColumnVector::with_validity_and_absent(
                    LogicalType::List(Box::new(values.logical_type.clone())),
                    ColumnData::List {
                        offsets,
                        values: Box::new(values),
                    },
                    validity,
                    absent,
                );
            }
            _ => unreachable!(),
        }
    }

    // Handle container columns (`Struct` / `List`) safely without turning non-null cells into NULL.
    if matches!(
        col.data,
        ColumnData::Struct { .. } | ColumnData::List { .. }
    ) {
        if let Some(ref rule) = matched_rule {
            match rule.class {
                AnonClass::Drop => {
                    stats.columns_dropped += 1;
                    return Ok(None);
                }
                AnonClass::Keep => return Ok(Some(col)),
                AnonClass::Redact => {
                    return Ok(Some(redact_column(&col, n_rows, stats)?));
                }
                AnonClass::Token => {
                    return Err(PipelineError::Stage(format!(
                        "cannot apply token class to container column '{}' (fail-closed)",
                        format_rule_path(path)
                    )));
                }
                _ => {}
            }
        }

        let validity = col.validity().cloned();
        let absent = col.absent().cloned().map(Box::new);
        match col.data {
            ColumnData::Struct { fields, len } => {
                let mut new_fields = Vec::with_capacity(fields.len());
                let mut new_types = Vec::with_capacity(fields.len());
                for (fname, fcol) in fields {
                    path.push(String::from(fname.as_ref()));
                    let res = anonymize_column(
                        fcol,
                        path,
                        anonymizer,
                        key_bytes,
                        salt_tag,
                        stage_per_field,
                        entity_vals,
                        stats,
                        scratch,
                        cancel,
                    )?;
                    path.pop();
                    if let Some(nf) = res {
                        new_types.push((fname.clone(), nf.logical_type.clone()));
                        new_fields.push((fname, nf));
                    }
                }
                let ty = LogicalType::Struct(new_types.into());
                return Ok(Some(ColumnVector::with_validity_and_absent(
                    ty,
                    ColumnData::Struct {
                        fields: new_fields,
                        len,
                    },
                    validity,
                    absent,
                )));
            }
            ColumnData::List { offsets, values } => {
                // Expand per-row entity values to per-element only when needed, padding leading
                // `offsets[0]` elements so sliced `ColumnData::List` aligns with `values`.
                let expanded_entity: Option<Vec<Option<String>>> = entity_vals.map(|ev| {
                    let total_elems = values.len();
                    let mut out = Vec::with_capacity(total_elems);
                    let start_pad =
                        (offsets.first().copied().unwrap_or(0) as usize).min(total_elems);
                    out.resize(start_pad, None);
                    for (r, win) in offsets.windows(2).enumerate() {
                        let count = (win[1].saturating_sub(win[0])) as usize;
                        let ent = ev.get(r).and_then(|o| o.as_ref());
                        for _ in 0..count {
                            out.push(ent.cloned());
                        }
                    }
                    out
                });
                path.push(String::from("*"));
                let elem_res = anonymize_column(
                    *values,
                    path,
                    anonymizer,
                    key_bytes,
                    salt_tag,
                    stage_per_field,
                    expanded_entity.as_deref(),
                    stats,
                    scratch,
                    cancel,
                )?;
                path.pop();
                let (new_offsets, new_values) = match elem_res {
                    Some(nv) => (offsets, nv),
                    None => (
                        alloc::vec![0u32; n_rows + 1],
                        ColumnVector::new(
                            LogicalType::Null,
                            ColumnData::Constant {
                                value: crate::model::columnar::ScalarValue::Null,
                                len: 0,
                            },
                        ),
                    ),
                };
                let ty = LogicalType::List(Box::new(new_values.logical_type.clone()));
                return Ok(Some(ColumnVector::with_validity_and_absent(
                    ty,
                    ColumnData::List {
                        offsets: new_offsets,
                        values: Box::new(new_values),
                    },
                    validity,
                    absent,
                )));
            }
            _ => unreachable!(),
        }
    }

    let Some(rule) = matched_rule else {
        // Unmatched column: O(1) zero-copy passthrough preserving exact logical type.
        return Ok(Some(col));
    };

    let effective_per_field = rule.per_field || stage_per_field;
    let ty = &col.logical_type;

    match &rule.class {
        AnonClass::Drop => {
            stats.columns_dropped += 1;
            Ok(None)
        }
        AnonClass::Keep => Ok(Some(col)),
        AnonClass::Redact => Ok(Some(redact_column(&col, n_rows, stats)?)),
        AnonClass::DateShift { max_days } if matches!(ty.unwrap_dict(), LogicalType::Date32) => {
            let static_shift = entity_vals.is_none().then(|| {
                compute_date_shift(
                    key_bytes,
                    salt_tag,
                    effective_per_field,
                    path,
                    *max_days,
                    None,
                )
            });
            let dec = col.decode();
            let mut vals = Vec::with_capacity(n_rows);
            let mut valid = ValidityBitmap::all_valid(n_rows);
            let mut any_null = false;
            for r in 0..n_rows {
                match dec.row_view(r) {
                    Some(ValueView::Date32(d)) => {
                        let shift = static_shift.unwrap_or_else(|| {
                            compute_date_shift(
                                key_bytes,
                                salt_tag,
                                effective_per_field,
                                path,
                                *max_days,
                                entity_vals.and_then(|v| v.get(r).and_then(|o| o.as_deref())),
                            )
                        });
                        let shifted = i64::from(d) + i64::from(shift);
                        let clamped = shifted.clamp(MIN_CIVIL_DAYS, MAX_CIVIL_DAYS);
                        if clamped != shifted {
                            stats.dates_clamped += 1;
                        }
                        vals.push(clamped as i32);
                        stats.cells_transformed += 1;
                    }
                    _ => {
                        vals.push(0);
                        valid.set_null(r);
                        any_null = true;
                    }
                }
            }
            Ok(Some(ColumnVector::with_validity(
                LogicalType::Date32,
                ColumnData::FlatI32(vals),
                any_null.then_some(valid),
            )))
        }
        AnonClass::DateShift { max_days }
            if matches!(ty.unwrap_dict(), LogicalType::Timestamp64 { .. }) =>
        {
            let LogicalType::Timestamp64 { unit, tz_id } = *ty.unwrap_dict() else {
                unreachable!()
            };
            let ticks_per_day: i128 = match unit {
                TimeUnit::Second => 86_400,
                TimeUnit::Millisecond => 86_400_000,
                TimeUnit::Microsecond => 86_400_000_000,
                TimeUnit::Nanosecond => 86_400_000_000_000,
            };
            let min_ticks = i128::from(MIN_CIVIL_DAYS) * ticks_per_day;
            let max_ticks = i128::from(MAX_CIVIL_DAYS) * ticks_per_day + (ticks_per_day - 1);
            let static_shift = entity_vals.is_none().then(|| {
                compute_date_shift(
                    key_bytes,
                    salt_tag,
                    effective_per_field,
                    path,
                    *max_days,
                    None,
                )
            });
            let dec = col.decode();
            let mut vals = Vec::with_capacity(n_rows);
            let mut valid = ValidityBitmap::all_valid(n_rows);
            let mut any_null = false;
            for r in 0..n_rows {
                match dec.row_view(r) {
                    Some(ValueView::Timestamp64 { ticks, .. }) => {
                        let shift = static_shift.unwrap_or_else(|| {
                            compute_date_shift(
                                key_bytes,
                                salt_tag,
                                effective_per_field,
                                path,
                                *max_days,
                                entity_vals.and_then(|v| v.get(r).and_then(|o| o.as_deref())),
                            )
                        });
                        let shifted = i128::from(ticks) + i128::from(shift) * ticks_per_day;
                        let clamped = shifted.clamp(
                            min_ticks.max(i128::from(i64::MIN)),
                            max_ticks.min(i128::from(i64::MAX)),
                        );
                        if clamped != shifted {
                            stats.dates_clamped += 1;
                        }
                        vals.push(clamped as i64);
                        stats.cells_transformed += 1;
                    }
                    _ => {
                        vals.push(0);
                        valid.set_null(r);
                        any_null = true;
                    }
                }
            }
            let ts_ty = LogicalType::Timestamp64 { unit, tz_id };
            Ok(Some(ColumnVector::with_validity(
                ts_ty,
                ColumnData::FlatI64(vals),
                any_null.then_some(valid),
            )))
        }
        AnonClass::NumericBucket { width } => {
            let dec = col.decode();
            let mut vals = Vec::with_capacity(n_rows);
            let mut valid = ValidityBitmap::all_valid(n_rows);
            let mut any_null = false;
            for r in 0..n_rows {
                let num_opt = dec
                    .row_view(r)
                    .and_then(value_view_to_f64)
                    .or_else(|| dec.row_variant_ref(r).and_then(variant_ref_to_f64));
                if let Some(v) = num_opt
                    && let Some(bucketed) = anon_numeric_bucket(v, *width)
                {
                    vals.push(bucketed);
                    stats.cells_transformed += 1;
                } else {
                    vals.push(0.0);
                    valid.set_null(r);
                    any_null = true;
                }
            }
            Ok(Some(ColumnVector::with_validity(
                LogicalType::Float64,
                ColumnData::FlatF64(vals),
                any_null.then_some(valid),
            )))
        }
        AnonClass::NumericJitter { rel } => {
            let dec = col.decode();
            let mut vals = Vec::with_capacity(n_rows);
            let mut valid = ValidityBitmap::all_valid(n_rows);
            let mut any_null = false;
            let scope = build_scope(salt_tag, effective_per_field, path);
            for r in 0..n_rows {
                let raw_opt = if let Some(view) = dec.row_view(r) {
                    value_view_to_string(view, scratch)
                } else if let Some(vref) = dec.row_variant_ref(r) {
                    variant_ref_to_string(vref, scratch)
                } else {
                    None
                };
                if let Some(s) = raw_opt
                    && let Some(jittered) = anon_numeric_jitter(key_bytes, &scope, s, *rel)
                {
                    vals.push(jittered);
                    stats.cells_transformed += 1;
                } else {
                    vals.push(0.0);
                    valid.set_null(r);
                    any_null = true;
                }
            }
            Ok(Some(ColumnVector::with_validity(
                LogicalType::Float64,
                ColumnData::FlatF64(vals),
                any_null.then_some(valid),
            )))
        }
        _ => {
            // String-output classes: Email, Ipv4, Ipv6, Uuid, Phone, StringShape, Token,
            // or DateShift on Utf8. Built directly into `StringView` with zero `ScalarValue` copy.
            let dec = col.decode();
            let mut builder = Utf8ColBuilder::with_capacity(n_rows);
            for r in 0..n_rows {
                if (r & 127) == 0 && cancel.is_cancelled() {
                    return Err(PipelineError::Cancelled);
                }
                let raw_opt = if let Some(view) = dec.row_view(r) {
                    value_view_to_string(view, scratch)
                } else if let Some(vref) = dec.row_variant_ref(r) {
                    variant_ref_to_string(vref, scratch)
                } else {
                    None
                };
                let Some(raw_str) = raw_opt else {
                    builder.push_null(r);
                    continue;
                };
                let ent = entity_vals.and_then(|v| v.get(r).and_then(|o| o.as_deref()));
                let (replaced, _, clamped, changed) =
                    anonymizer.transform_str_with_status(&rule, path, raw_str, ent);
                if clamped {
                    stats.dates_clamped += 1;
                }
                if changed {
                    stats.cells_transformed += 1;
                }
                match replaced {
                    Some(s) => builder.push_str(&s)?,
                    None => builder.push_null(r),
                }
            }
            Ok(Some(builder.finish()))
        }
    }
}

/// Applies `anonymizer` directly to `batch` in-process without intermediate JSON serialization.
///
/// Unmatched columns and `Keep` columns are moved O(1) untouched, preserving exact `Decimal128`,
/// `Date32`, `Timestamp64`, `Binary`, `Variant`, `Dict`, `Struct`, and `List` representations.
/// `DateShift` over `Date32` or `Timestamp64` columns shifts ticks/days natively in place,
/// preserving their exact temporal [`LogicalType`].
#[allow(clippy::too_many_arguments)]
pub(crate) fn anonymize_batch_in_process(
    mut batch: OwnedBatch,
    col_names: &[String],
    schema: &[LogicalType],
    anonymizer: &mut Anonymizer,
    key_bytes: &[u8],
    salt_tag: Option<&str>,
    stage_per_field: bool,
    entity_col_name: Option<&str>,
    stats: &mut AnonBatchStats,
    cancel: &dyn CancelToken,
) -> Result<(OwnedBatch, Vec<String>, Vec<LogicalType>), PipelineError> {
    if cancel.is_cancelled() {
        return Err(PipelineError::Cancelled);
    }
    if batch.sel.is_some() {
        batch.compact();
    }
    let n_rows = batch.len();

    // Pre-extract entity key strings if `per_entity_shift` is configured.
    let entity_vals: Option<Vec<Option<String>>> = entity_col_name.and_then(|ename| {
        let eidx = col_names.iter().position(|n| n == ename)?;
        let col = batch.columns.get(eidx)?;
        let dec = col.decode();
        let mut tmp = String::new();
        let mut vals = Vec::with_capacity(n_rows);
        for r in 0..n_rows {
            let opt = dec
                .row_view(r)
                .and_then(|v| value_view_to_string(v, &mut tmp).map(String::from));
            vals.push(opt);
        }
        Some(vals)
    });

    let mut out_cols = Vec::with_capacity(batch.columns.len());
    let mut out_names = Vec::with_capacity(col_names.len());
    let mut out_schema = Vec::with_capacity(schema.len());
    let mut scratch = String::new();
    let mut path = Vec::with_capacity(4);

    for (col, name) in batch.columns.into_iter().zip(col_names.iter()) {
        path.clear();
        path.push(name.clone());
        if let Some(new_col) = anonymize_column(
            col,
            &mut path,
            anonymizer,
            key_bytes,
            salt_tag,
            stage_per_field,
            entity_vals.as_deref(),
            stats,
            &mut scratch,
            cancel,
        )? {
            out_schema.push(new_col.logical_type.clone());
            out_cols.push(new_col);
            out_names.push(name.clone());
        }
    }

    let out_batch = OwnedBatch::dense(out_cols, n_rows, batch.batch_seq);
    Ok((out_batch, out_names, out_schema))
}
