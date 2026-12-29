//! Path 3: `VectorBatch` batch decoder for `model_validate_many` / `iter_validate`.
//!
//! Strictly handles:
//! - `batch.sel: Option<Vec<u32>>`
//! - `col.validity()` AND `col.absent()` / `col.is_absent(row)` (distinguishing absent/missing
//!   fields from explicit `null` for defaults!)
//! - `batch.outlier_mask` AND `batch.outlier_rows` (routing unresolved outlier rows through Path 1
//!   JSON sink instead of reading placeholder cells!)
//! - ALL 12 `ColumnData` variants: `FlatI32`, `FlatI64`, `FlatU64`, `FlatI128`, `FlatF64`,
//!   `FlatBool`, `StringView`, `Dictionary`, `Constant`, `Variant`, `Struct`, `List`.
//! - Periodic `py.check_signals()` between batches.

use pyo3::prelude::*;
use stury::model::columnar::{
    ColumnData, ColumnVector, LogicalType, OwnedBatch, ScalarValue, TimezoneTable, VariantRef,
};

use super::errors::ErrorCollector;
use super::hooks::_CompiledModel;
use super::sink::validate_json_bytes;
use super::spec::DuplicateMode;
use super::validators::{CapturedVal, ValCtx, validate_captured};
use crate::convert::format_decimal;

fn scalar_to_captured(sv: &ScalarValue) -> Option<CapturedVal> {
    match sv {
        ScalarValue::Absent => None,
        ScalarValue::Null => Some(CapturedVal::Null),
        ScalarValue::Bool(b) => Some(CapturedVal::Bool(*b)),
        ScalarValue::Int32(n) => Some(CapturedVal::Int(i64::from(*n))),
        ScalarValue::Int64(n) => Some(CapturedVal::Int(*n)),
        ScalarValue::UInt64(n) => Some(CapturedVal::Uint(*n)),
        ScalarValue::Int128(n) => Some(CapturedVal::NumText(n.to_string())),
        ScalarValue::Float64(f) => Some(CapturedVal::Float(*f)),
        ScalarValue::Decimal128 { value, scale, .. } => {
            Some(CapturedVal::NumText(format_decimal(*value, *scale)))
        }
        ScalarValue::Date32(d) => Some(CapturedVal::Date32(*d)),
        ScalarValue::Timestamp64 { ticks, tz_id, unit } => Some(CapturedVal::Timestamp64 {
            ticks: *ticks,
            tz_id: *tz_id,
            unit: *unit as u8,
        }),
        ScalarValue::Utf8(s) => Some(CapturedVal::Str(s.clone())),
        ScalarValue::Binary(b) => Some(CapturedVal::Bytes(b.clone())),
        ScalarValue::Variant(raw) => {
            if let Some((meta, val)) = sv.variant_parts()
                && let Some(vr) = VariantRef::decode(meta, val)
            {
                Some(variant_to_captured(vr))
            } else {
                Some(CapturedVal::Bytes(raw.clone()))
            }
        }
        ScalarValue::List(items) => Some(CapturedVal::Array(
            items
                .iter()
                .map(|it| scalar_to_captured(it).unwrap_or(CapturedVal::Null))
                .collect(),
        )),
        ScalarValue::Struct(fields) => Some(CapturedVal::Object(
            fields
                .iter()
                .filter_map(|(k, v)| scalar_to_captured(v).map(|cv| (k.as_ref().to_owned(), cv)))
                .collect(),
        )),
        _ => Some(CapturedVal::Null),
    }
}

fn variant_to_captured(vr: VariantRef<'_>) -> CapturedVal {
    match vr {
        VariantRef::Null => CapturedVal::Null,
        VariantRef::Bool(b) => CapturedVal::Bool(b),
        VariantRef::Int8(n) => CapturedVal::Int(i64::from(n)),
        VariantRef::Int16(n) => CapturedVal::Int(i64::from(n)),
        VariantRef::Int32(n) => CapturedVal::Int(i64::from(n)),
        VariantRef::Int64(n) => CapturedVal::Int(n),
        VariantRef::Float64(f) => CapturedVal::Float(f),
        VariantRef::Decimal4 { value, scale } => {
            CapturedVal::NumText(format_decimal(i128::from(value), scale))
        }
        VariantRef::Decimal8 { value, scale } => {
            CapturedVal::NumText(format_decimal(i128::from(value), scale))
        }
        VariantRef::Decimal16 { value, scale } => {
            CapturedVal::NumText(format_decimal(value, scale))
        }
        VariantRef::Date32(d) => CapturedVal::Date32(d),
        VariantRef::Timestamp64 { ticks, tz_id, unit } => CapturedVal::Timestamp64 {
            ticks,
            tz_id,
            unit: unit as u8,
        },
        VariantRef::Str(b) => CapturedVal::Str(String::from_utf8_lossy(b).into_owned()),
        VariantRef::Binary(b) => CapturedVal::Bytes(b.to_vec()),
        VariantRef::Array(arr) => {
            let mut out = Vec::with_capacity(arr.len());
            for i in 0..arr.len() {
                if let Some(el) = arr.get(i) {
                    out.push(variant_to_captured(el));
                } else {
                    out.push(CapturedVal::Null);
                }
            }
            CapturedVal::Array(out)
        }
        VariantRef::Object(obj) => {
            let mut out = Vec::with_capacity(obj.len());
            for i in 0..obj.len() {
                if let Some((k, v)) = obj.get_at(i) {
                    out.push((
                        String::from_utf8_lossy(k).into_owned(),
                        variant_to_captured(v),
                    ));
                }
            }
            CapturedVal::Object(out)
        }
    }
}

/// Decodes physical row `row` of `col` across ALL 12 `ColumnData` variants.
///
/// Returns `None` when the cell is explicitly **absent** (so defaults/factories trigger),
/// and `Some(CapturedVal::Null)` when explicitly `null`.
pub fn decode_cell(col: &ColumnVector<'_>, row: usize) -> Option<CapturedVal> {
    // Distinguish absent from explicit null BEFORE reading physical storage!
    if col.is_absent(row) {
        return None;
    }
    if !col.is_valid(row) {
        return Some(CapturedVal::Null);
    }

    let lt = col.logical_type.unwrap_dict();
    match &col.data {
        ColumnData::FlatI32(v) => {
            let raw = *v.get(row)?;
            match *lt {
                LogicalType::Date32 => Some(CapturedVal::Date32(raw)),
                LogicalType::Decimal { scale, .. } => {
                    Some(CapturedVal::NumText(format_decimal(i128::from(raw), scale)))
                }
                _ => Some(CapturedVal::Int(i64::from(raw))),
            }
        }
        ColumnData::FlatI64(v) => {
            let raw = *v.get(row)?;
            match *lt {
                LogicalType::Timestamp64 { unit, tz_id } => Some(CapturedVal::Timestamp64 {
                    ticks: raw,
                    tz_id,
                    unit: unit as u8,
                }),
                LogicalType::Decimal { scale, .. } => {
                    Some(CapturedVal::NumText(format_decimal(i128::from(raw), scale)))
                }
                _ => Some(CapturedVal::Int(raw)),
            }
        }
        ColumnData::FlatU64(v) => Some(CapturedVal::Uint(*v.get(row)?)),
        ColumnData::FlatI128(v) => {
            let raw = *v.get(row)?;
            match *lt {
                LogicalType::Decimal { scale, .. } => {
                    Some(CapturedVal::NumText(format_decimal(raw, scale)))
                }
                _ => Some(CapturedVal::NumText(raw.to_string())),
            }
        }
        ColumnData::FlatF64(v) => Some(CapturedVal::Float(*v.get(row)?)),
        ColumnData::FlatBool(v) => Some(CapturedVal::Bool(*v.get(row)? != 0)),
        ColumnData::StringView { views, buffers } => {
            let bytes = views.get(row)?.as_bytes(buffers.as_slice());
            if matches!(lt, LogicalType::Binary) {
                Some(CapturedVal::Bytes(bytes.to_vec()))
            } else {
                Some(CapturedVal::Str(
                    String::from_utf8_lossy(bytes).into_owned(),
                ))
            }
        }
        ColumnData::Dictionary { keys, values } => {
            if row >= keys.len() {
                return Some(CapturedVal::Null);
            }
            let dict_idx = keys.get(row);
            decode_cell(values.as_ref(), dict_idx)
        }
        ColumnData::Constant { value, .. } => scalar_to_captured(value),
        ColumnData::Variant(vc) => {
            if let Some(vr) = vc.value_ref(row) {
                Some(variant_to_captured(vr))
            } else {
                Some(CapturedVal::Null)
            }
        }
        ColumnData::Struct { fields, .. } => {
            let mut entries = Vec::with_capacity(fields.len());
            for (name, child_col) in fields {
                if let Some(cv) = decode_cell(child_col, row) {
                    entries.push((name.as_ref().to_owned(), cv));
                }
            }
            Some(CapturedVal::Object(entries))
        }
        ColumnData::List { offsets, values } => {
            let start = *offsets.get(row)? as usize;
            let end = *offsets.get(row + 1)? as usize;
            let mut items = Vec::with_capacity(end.saturating_sub(start));
            for elem_idx in start..end {
                items.push(decode_cell(values.as_ref(), elem_idx).unwrap_or(CapturedVal::Null));
            }
            Some(CapturedVal::Array(items))
        }
        _ => Some(CapturedVal::Null),
    }
}

/// Validates every active row of an [`OwnedBatch`] into typed Python model instances.
pub fn validate_batch(
    py: Python<'_>,
    compiled: &Bound<'_, _CompiledModel>,
    names: &[String],
    batch: &OwnedBatch,
    tz_table: &TimezoneTable,
    dup_override: Option<DuplicateMode>,
) -> PyResult<Vec<Py<PyAny>>> {
    py.check_signals()?;
    let plan = compiled.get().plan();
    let mut ctx = ValCtx::new(py, compiled, plan);
    ctx.ro_dup_override = dup_override;
    if !tz_table.is_empty() {
        ctx.tz_table = Some(tz_table);
    }

    let active_len = match &batch.sel {
        Some(sel) => sel.len(),
        None => batch.raw_len,
    };
    let mut out = Vec::with_capacity(active_len);

    for logical_idx in 0..active_len {
        if (logical_idx & 63) == 0 {
            py.check_signals()?;
        }
        let phys_row = match &batch.sel {
            Some(sel) => sel[logical_idx] as usize,
            None => logical_idx,
        };

        // Route outlier rows through Path 1 JSON sink; fail closed if raw bytes are absent.
        if let Some(om) = batch.outlier_mask.as_ref()
            && phys_row < om.len()
            && om.is_valid(phys_row)
        {
            if let Some(raw_rows) = batch.outlier_rows.as_ref()
                && let Some(raw_bytes) = raw_rows.raw_bytes(phys_row as u32)
            {
                let obj = validate_json_bytes(py, compiled, raw_bytes, dup_override)?;
                out.push(obj);
                continue;
            }
            return Err(crate::error::SturyError::new_err(format!(
                "outlier row {phys_row} missing raw record bytes for fallback validation"
            )));
        }

        let mut entries = Vec::with_capacity(names.len());
        for (ci, col) in batch.columns.iter().enumerate() {
            if let Some(cv) = decode_cell(col, phys_row) {
                let name = names.get(ci).map(String::as_str).unwrap_or("");
                entries.push((name.to_owned(), cv));
            }
        }
        let row_val = CapturedVal::Object(entries);
        let mut ec = ErrorCollector::new();
        let res = validate_captured(&mut ctx, plan.root, &row_val, plan.config.strict, &mut ec)?;
        if !ec.is_empty() {
            return Err(ec.into_py_err(py, &plan.config.name));
        }
        out.push(res.map(Bound::unbind).unwrap_or_else(|| py.None()));
    }
    Ok(out)
}
