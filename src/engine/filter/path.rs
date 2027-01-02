//! Struct and VARIANT path extraction (`ExprNode::PathGet`).

use alloc::boxed::Box;
use alloc::sync::Arc;
use alloc::vec::Vec;

use crate::ir::EvalDialect;
use crate::model::columnar::{
    BufferBackingList, ColumnData, ColumnVector, LogicalType, ScalarValue, ValidityBitmap,
    VariantColumn, VariantRef, decode_variant_framed,
};

use super::super::EngineError;
use super::super::row_store::{append_arena_view, flush_arena_chunk};
use super::super::stdlib::{mark_absent, mark_null};
use super::{
    ErrorMask, ErrorPolicy, EvalErrorCode, RowKind, col_row_kind, const_col_for_scalar,
    materialize_flat_if_needed, null_const_col,
};

fn eval_variant_raw_path<'a>(meta: &'a [u8], raw: &'a [u8], names: &[&str]) -> Option<&'a [u8]> {
    names
        .iter()
        .try_fold(raw, |bytes, &name| match VariantRef::decode(meta, bytes) {
            Some(VariantRef::Object(o)) => o.get_raw_by_key(name.as_bytes()),
            _ => None,
        })
        .filter(|r| !r.is_empty())
}

fn eval_scalar_path(mut cur: &ScalarValue, names: &[&str], missing: &ScalarValue) -> ScalarValue {
    for (step, &name) in names.iter().enumerate() {
        match cur {
            ScalarValue::Struct(fields) => {
                let Some((_, next)) = fields.iter().find(|(k, _)| k.as_ref() == name) else {
                    return missing.clone();
                };
                cur = next;
            }
            ScalarValue::Variant(framed) => {
                let Some((meta, raw)) = decode_variant_framed(framed) else {
                    return missing.clone();
                };
                let Some(found) = eval_variant_raw_path(meta, raw, &names[step..]) else {
                    return missing.clone();
                };
                return ScalarValue::variant(meta, found);
            }
            _ => return missing.clone(),
        }
    }
    cur.clone()
}

pub(super) fn eval_path_get_names<'src>(
    base: &ColumnVector<'src>,
    base_err: &ErrorMask,
    names: &[&str],
    len: usize,
    dialect: EvalDialect,
    mut policy: ErrorPolicy<'_>,
) -> Result<ColumnVector<'src>, EngineError> {
    let missing = if dialect == EvalDialect::Sq {
        ScalarValue::Absent
    } else {
        ScalarValue::Null
    };
    let finish = |mut out: ColumnVector<'src>, outer: &[ValidityBitmap]| {
        if !outer.is_empty() || base_err.any_error() {
            let (mut vbm, mut abm) = (out.validity().cloned(), out.absent().cloned().map(Box::new));
            for bm in outer {
                for i in 0..len {
                    if !bm.is_valid(i) {
                        mark_null(&mut vbm, len, i);
                        if dialect == EvalDialect::Sq && !base_err.is_error(i) {
                            mark_absent(&mut abm, len, i);
                        }
                    }
                }
            }
            for &(r, _) in base_err.entries() {
                mark_null(&mut vbm, len, r as usize);
                if let Some(ab) = abm.as_mut() {
                    ab.set_null(r as usize);
                }
            }
            out.set_validity_and_absent(vbm, abm);
        }
        Ok(out)
    };
    if names.is_empty() {
        return finish(base.clone(), &[]);
    }
    if let ColumnData::Dictionary { keys, values } = &base.data
        && matches!(
            values.data,
            ColumnData::Struct { .. } | ColumnData::Variant(_)
        )
    {
        let sub = eval_path_get_names(
            values,
            &ErrorMask::new(values.len()),
            names,
            values.len(),
            dialect,
            ErrorPolicy::FailFast,
        )?;
        let key_bits = keys.key_bits();
        let out = ColumnVector::new(
            LogicalType::Dict {
                key_bits,
                value_type: Box::new(sub.logical_type.clone()),
            },
            ColumnData::Dictionary {
                keys: keys.clone(),
                values: Arc::new(sub),
            },
        );
        return finish(out, base.validity().map_or(&[], core::slice::from_ref));
    }
    let flat = materialize_flat_if_needed(base, len);
    match &flat.data {
        ColumnData::Constant { value, .. }
            if matches!(value, ScalarValue::Struct(_) | ScalarValue::Variant(_)) =>
        {
            finish(
                const_col_for_scalar(eval_scalar_path(value, names, &missing), len),
                flat.validity().map_or(&[], core::slice::from_ref),
            )
        }
        ColumnData::Constant { value, .. } if value.is_null_or_absent() => {
            finish(const_col_for_scalar(missing, len), &[])
        }
        _ if flat.logical_type == LogicalType::Null => {
            finish(const_col_for_scalar(missing, len), &[])
        }
        ColumnData::Struct { .. } => {
            let (mut cur, mut outer, mut tail) = (&flat, Vec::new(), None);
            for (step, &name) in names.iter().enumerate() {
                outer.extend(cur.validity().cloned());
                match &cur.data {
                    ColumnData::Struct { fields, .. } => {
                        match fields.iter().find(|(k, _)| k.as_ref() == name) {
                            Some((_, next)) => cur = next,
                            None => return finish(const_col_for_scalar(missing, len), &[]),
                        }
                    }
                    ColumnData::Variant(_)
                    | ColumnData::Dictionary { .. }
                    | ColumnData::Constant {
                        value: ScalarValue::Variant(_) | ScalarValue::Struct(_),
                        ..
                    } => {
                        tail = Some(step);
                        break;
                    }
                    _ => return finish(const_col_for_scalar(missing, len), &[]),
                }
            }
            let out = match tail {
                Some(s) => eval_path_get_names(
                    cur,
                    &ErrorMask::new(len),
                    &names[s..],
                    len,
                    dialect,
                    policy,
                )?,
                None => cur.clone(),
            };
            finish(out, &outer)
        }
        ColumnData::Variant(vc) => {
            let (mut out_vc, mut owned, mut buffers, mut val_bm, mut abs_bm) = (
                VariantColumn::with_capacity(len),
                Vec::new(),
                BufferBackingList::Empty,
                None,
                None,
            );
            for i in 0..len {
                let found = (!base_err.is_error(i) && col_row_kind(&flat, i) == RowKind::Valid)
                    .then(|| {
                        eval_variant_raw_path(vc.meta_for_row(i), vc.raw_value(i), names)
                            .map(|r| (vc.meta_for_row(i), r))
                    })
                    .flatten();
                if let Some((meta, raw)) = found {
                    out_vc.metadata.push_row_meta(i, meta);
                    out_vc
                        .values
                        .push(append_arena_view(raw, &mut owned, &mut buffers, None)?);
                } else {
                    out_vc.push_null_row();
                    mark_null(&mut val_bm, len, i);
                    if dialect == EvalDialect::Sq && !base_err.is_error(i) {
                        mark_absent(&mut abs_bm, len, i);
                    }
                }
            }
            flush_arena_chunk(&mut owned, &mut buffers, None)?;
            out_vc.buffers = buffers.into_owned(None).unwrap();
            Ok(ColumnVector::with_validity_and_absent(
                LogicalType::Variant,
                ColumnData::Variant(Box::new(out_vc)),
                val_bm,
                abs_bm,
            ))
        }
        _ => {
            policy.record_all(len, EvalErrorCode::TypeMismatch)?;
            Ok(null_const_col(len))
        }
    }
}
