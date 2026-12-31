//! Dictionary-encoded column peeling helpers for vectorized expression evaluation.
//!
//! When a low-cardinality dictionary column (`values.len() < len / 2`) is evaluated under a unary
//! op, cast, constant-operand binary op, `BETWEEN`/`IN` with literals, or null-propagating
//! builtin, we evaluate over the distinct dictionary entries once and remap the result back via
//! the original keys while checking errors strictly on referenced valid rows.

use alloc::boxed::Box;
use alloc::sync::Arc;
use alloc::vec::Vec;

use crate::ir::BuiltinId;
use crate::model::columnar::{ColumnData, ColumnVector, DictKeys, LogicalType, ValidityBitmap};

use super::super::EngineError;
use super::super::stdlib::{mark_absent, mark_null};
use super::{ErrorMask, ErrorPolicy, EvalEnv, const_col_for_scalar, materialize_flat_if_needed};

#[inline]
pub(super) fn peelable_dict<'a, 'src>(
    col: &'a ColumnVector<'src>,
    err: &ErrorMask,
    len: usize,
) -> Option<(&'a DictKeys, &'a Arc<ColumnVector<'src>>)> {
    if err.any_error() {
        return None;
    }
    if let ColumnData::Dictionary { keys, values } = &col.data {
        let dlen = values.len();
        if dlen > 0 && dlen < len / 2 && keys.len() == len {
            return Some((keys, values));
        }
    }
    None
}

#[inline]
pub(super) fn is_uniform_const(col: &ColumnVector<'_>) -> bool {
    match &col.data {
        ColumnData::Constant { value, .. } => col.validity().is_none() || value.is_null_or_absent(),
        _ => false,
    }
}

#[inline]
pub(super) fn resize_const_col<'src>(
    col: &ColumnVector<'src>,
    new_len: usize,
) -> ColumnVector<'src> {
    let ColumnData::Constant { value, .. } = &col.data else {
        unreachable!("resize_const_col called on non-Constant column");
    };
    let mut out = const_col_for_scalar(value.clone(), new_len);
    out.logical_type = col.logical_type.clone();
    out
}

#[inline]
pub(super) const fn builtin_propagates_null(builtin: BuiltinId) -> bool {
    !matches!(
        builtin,
        BuiltinId::Coalesce
            | BuiltinId::IfNull
            | BuiltinId::Concat
            | BuiltinId::ConcatWs
            | BuiltinId::ConcatStrict
            | BuiltinId::NullIf
            | BuiltinId::TypeOf
            | BuiltinId::Greatest
            | BuiltinId::Least
    )
}

/// Remaps a peeled dictionary evaluation result (`dict_out` / `dict_err` of length `values.len()`)
/// back onto `len` rows via `keys`, preserving exact outer NULL/absent semantics and checking
/// errors strictly on referenced valid rows so unreferenced dictionary entries never fail.
pub(super) fn finish_peeled_dict<'src>(
    dict_col: &ColumnVector<'src>,
    keys: &DictKeys,
    mut dict_out: ColumnVector<'src>,
    dict_err: &ErrorMask,
    len: usize,
    preserve_absent: bool,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'src>, EngineError> {
    let outer_valid = dict_col.validity();
    let has_err = dict_err.any_error();

    if let ColumnData::FlatBool(ref bools) = dict_out.data {
        let (inner_valid, outer_abs, inner_abs) = (
            dict_out.validity(),
            preserve_absent.then(|| dict_col.absent()).flatten(),
            preserve_absent.then(|| dict_out.absent()).flatten(),
        );
        if dict_out.is_fast_all_valid() && !has_err {
            let out: Vec<u8> = (0..len)
                .map(|i| {
                    if outer_valid.is_some_and(|bm| !bm.is_valid(i)) {
                        0
                    } else {
                        bools[keys.get(i)]
                    }
                })
                .collect();
            return Ok(ColumnVector::with_validity_and_absent(
                LogicalType::Bool,
                ColumnData::FlatBool(out),
                outer_valid.cloned(),
                outer_abs.cloned().map(Box::new),
            ));
        }
        let (mut out, mut val_bm, mut abs_bm) = (Vec::with_capacity(len), None, None);
        let bit_at = |bm: Option<&ValidityBitmap>, i: usize| {
            bm.is_some_and(|b| i < b.len() && b.is_valid(i))
        };
        for i in 0..len {
            let (is_null, is_abs, val) = if outer_valid.is_some_and(|bm| !bm.is_valid(i)) {
                (true, bit_at(outer_abs, i), 0)
            } else {
                let k = keys.get(i);
                if has_err && let Some(code) = dict_err.code_at(k) {
                    policy.record(i, code)?;
                    (true, false, 0)
                } else if inner_valid.is_some_and(|bm| !bm.is_valid(k)) {
                    (true, bit_at(inner_abs, k), 0)
                } else {
                    (false, false, bools[k])
                }
            };
            out.push(val);
            if is_null {
                mark_null(&mut val_bm, len, i);
                if is_abs {
                    mark_absent(&mut abs_bm, len, i);
                }
            }
        }
        return Ok(ColumnVector::with_validity_and_absent(
            LogicalType::Bool,
            ColumnData::FlatBool(out),
            val_bm,
            abs_bm,
        ));
    }

    let mut out_val_bm = outer_valid.cloned();
    let mut out_abs_bm = if preserve_absent {
        dict_col.absent().cloned().map(Box::new)
    } else {
        None
    };

    if has_err {
        for i in 0..len {
            if outer_valid.is_some_and(|bm| !bm.is_valid(i)) {
                continue;
            }
            let k = keys.get(i);
            if let Some(code) = dict_err.code_at(k) {
                policy.record(i, code)?;
                mark_null(&mut out_val_bm, len, i);
                if let Some(ab) = out_abs_bm.as_mut()
                    && i < ab.len()
                {
                    ab.set_null(i);
                }
            }
        }
    }

    if let ColumnData::Constant { value, .. } = &dict_out.data {
        let (vbm, abm) = if value.is_null_or_absent() {
            if value.is_absent()
                && (preserve_absent || (out_val_bm.is_none() && out_abs_bm.is_none()))
                && len > 0
            {
                out_abs_bm = Some(Box::new(ValidityBitmap::all_valid(len)));
            }
            ((len > 0).then(|| ValidityBitmap::all_null(len)), out_abs_bm)
        } else {
            (out_val_bm, out_abs_bm)
        };
        return Ok(ColumnVector::with_validity_and_absent(
            dict_out.logical_type.clone(),
            ColumnData::Constant {
                value: value.clone(),
                len,
            },
            vbm,
            abm,
        ));
    }

    if matches!(dict_out.data, ColumnData::Dictionary { .. }) {
        let dlen = dict_out.len();
        dict_out = materialize_flat_if_needed(&dict_out, dlen);
    }

    let lt = LogicalType::Dict {
        key_bits: keys.key_bits(),
        value_type: Box::new(dict_out.logical_type.clone()),
    };
    dict_out.refresh_dict_identity();
    Ok(ColumnVector::with_validity_and_absent(
        lt,
        ColumnData::Dictionary {
            keys: keys.clone(),
            values: Arc::new(dict_out),
        },
        out_val_bm,
        out_abs_bm,
    ))
}

impl<'src> EvalEnv<'_, 'src> {
    #[inline(never)]
    #[allow(clippy::type_complexity, clippy::too_many_arguments)]
    pub(super) fn try_peel(
        &self,
        col: &ColumnVector<'src>,
        err: &ErrorMask,
        valid_ok: bool,
        preserve_absent: bool,
        policy: &mut ErrorPolicy<'_>,
        eval_dict: &mut dyn FnMut(
            &ColumnVector<'src>,
            usize,
            &ErrorMask,
            &mut ErrorMask,
        ) -> Result<ColumnVector<'src>, EngineError>,
    ) -> Result<Option<ColumnVector<'src>>, EngineError> {
        let Some((keys, values)) = peelable_dict(col, err, self.len) else {
            return Ok(None);
        };
        if !valid_ok {
            return Ok(None);
        }
        let dlen = values.len();
        let empty = ErrorMask::new(dlen);
        let mut de = ErrorMask::new(dlen);
        let Ok(dict_out) = eval_dict(values, dlen, &empty, &mut de) else {
            return Ok(None);
        };
        finish_peeled_dict(col, keys, dict_out, &de, self.len, preserve_absent, policy).map(Some)
    }
}
