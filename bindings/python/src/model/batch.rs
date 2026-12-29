//! VectorBatch/Arrow path: `VectorBatch` batch decoder for `model_validate_many` / `iter_validate`.
//!
//! Delegates row decoding across every `ColumnData` variant (including `is_absent`, `validity`,
//! `Date32`, `Timestamp64`, `Decimal`, `Dictionary`, `Variant`, `Struct`, and `List`) directly to
//! core's `ColumnVector::slice_row_typed_scalar`, moving owned `String`/`Vec` buffers with zero
//! extra clones.

use pyo3::prelude::*;
use stury::model::columnar::{ColumnVector, OwnedBatch, ScalarValue, TimezoneTable, VariantRef};

use super::errors::ErrorCollector;
use super::hooks::_CompiledModel;
use super::sink::validate_json_bytes;
use super::spec::DuplicateMode;
use super::validators::{CapturedVal, MAX_MODEL_DEPTH, ValCtx, validate_captured};
use crate::convert::format_decimal;

fn variant_to_captured(vr: VariantRef<'_>, depth: usize) -> PyResult<CapturedVal> {
    if depth > MAX_MODEL_DEPTH {
        return Err(crate::error::SturyLimitError::new_err(
            "maximum variant nesting depth exceeded",
        ));
    }
    Ok(match vr {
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
            let mut items = Vec::with_capacity(arr.len());
            for i in 0..arr.len() {
                if let Some(el) = arr.get(i) {
                    items.push(variant_to_captured(el, depth + 1)?);
                } else {
                    items.push(CapturedVal::Null);
                }
            }
            CapturedVal::Array(items)
        }
        VariantRef::Object(obj) => {
            let mut entries = Vec::with_capacity(obj.len());
            for i in 0..obj.len() {
                if let Some((k, v)) = obj.get_at(i) {
                    entries.push((
                        String::from_utf8_lossy(k).into_owned(),
                        variant_to_captured(v, depth + 1)?,
                    ));
                }
            }
            CapturedVal::Object(entries)
        }
    })
}

fn scalar_to_captured(sv: ScalarValue, depth: usize) -> PyResult<Option<CapturedVal>> {
    if depth > MAX_MODEL_DEPTH {
        return Err(crate::error::SturyLimitError::new_err(
            "maximum nesting depth exceeded",
        ));
    }
    Ok(match sv {
        ScalarValue::Absent => None,
        ScalarValue::Null => Some(CapturedVal::Null),
        ScalarValue::Bool(b) => Some(CapturedVal::Bool(b)),
        ScalarValue::Int32(n) => Some(CapturedVal::Int(i64::from(n))),
        ScalarValue::Int64(n) => Some(CapturedVal::Int(n)),
        ScalarValue::UInt64(n) => Some(CapturedVal::Uint(n)),
        ScalarValue::Int128(n) => Some(CapturedVal::NumText(n.to_string())),
        ScalarValue::Float64(f) => Some(CapturedVal::Float(f)),
        ScalarValue::Decimal128 { value, scale, .. } => {
            Some(CapturedVal::NumText(format_decimal(value, scale)))
        }
        ScalarValue::Date32(d) => Some(CapturedVal::Date32(d)),
        ScalarValue::Timestamp64 { ticks, tz_id, unit } => Some(CapturedVal::Timestamp64 {
            ticks,
            tz_id,
            unit: unit as u8,
        }),
        ScalarValue::Utf8(s) => Some(CapturedVal::Str(s)),
        ScalarValue::Binary(b) => Some(CapturedVal::Bytes(b)),
        sv @ ScalarValue::Variant(_) => {
            if let Some((meta, val)) = sv.variant_parts()
                && let Some(vr) = VariantRef::decode(meta, val)
            {
                Some(variant_to_captured(vr, depth)?)
            } else if let ScalarValue::Variant(raw) = sv {
                Some(CapturedVal::Bytes(raw))
            } else {
                unreachable!()
            }
        }
        ScalarValue::List(items) => {
            let mut out = Vec::with_capacity(items.len());
            for it in items {
                out.push(scalar_to_captured(it, depth + 1)?.unwrap_or(CapturedVal::Null));
            }
            Some(CapturedVal::Array(out))
        }
        ScalarValue::Struct(fields) => {
            let mut out = Vec::with_capacity(fields.len());
            for (k, v) in fields {
                if let Some(cv) = scalar_to_captured(v, depth + 1)? {
                    out.push((k.into_string(), cv));
                }
            }
            Some(CapturedVal::Object(out))
        }
        _ => Some(CapturedVal::Null),
    })
}

/// Decodes physical row `row` of `col` across every `ColumnData` variant via core's
/// `slice_row_typed_scalar`.
///
/// Returns `None` when the cell is explicitly **absent** (so defaults/factories trigger),
/// and `Some(CapturedVal::Null)` when explicitly `null`.
#[inline]
pub fn decode_cell(col: &ColumnVector<'_>, row: usize) -> PyResult<Option<CapturedVal>> {
    if col.is_absent(row) {
        return Ok(None);
    }
    scalar_to_captured(col.slice_row_typed_scalar(row), 1)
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

        // Route outlier rows through the DemandSink JSON path; fail closed if raw bytes are absent.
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
            if let Some(cv) = decode_cell(col, phys_row)? {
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

#[cfg(test)]
mod tests {
    use super::*;

    fn nested_list_struct(levels: usize) -> ScalarValue {
        let mut cur = ScalarValue::List(Vec::new());
        for i in 1..levels {
            cur = if i % 2 == 1 {
                ScalarValue::Struct(vec![("inner".into(), cur)])
            } else {
                ScalarValue::List(vec![cur])
            };
        }
        cur
    }

    #[test]
    fn scalar_to_captured_enforces_max_model_depth() {
        Python::initialize();
        // `levels = MAX_MODEL_DEPTH` starting at depth=1 places the innermost empty `List`
        // at depth == MAX_MODEL_DEPTH (512), matching row-object nesting depth.
        let at_limit = nested_list_struct(MAX_MODEL_DEPTH);
        assert!(scalar_to_captured(at_limit, 1).is_ok());

        // `levels = MAX_MODEL_DEPTH + 1` reaches depth 513 > MAX_MODEL_DEPTH -> SturyLimitError.
        let over_limit = nested_list_struct(MAX_MODEL_DEPTH + 1);
        let err = scalar_to_captured(over_limit, 1).expect_err("must reject depth 513");
        Python::attach(|py| {
            assert!(err.is_instance_of::<crate::error::SturyLimitError>(py));
        });
    }
}
