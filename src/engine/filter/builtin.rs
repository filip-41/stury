//! `TRY ... CATCH` splicing, short-circuit `COALESCE`/`IFNULL`, and dict-peeled builtin dispatch.

use alloc::boxed::Box;
use alloc::vec;
use alloc::vec::Vec;

use crate::ir::{BuiltinId, EvalDialect, ExprId, ExprNode};
use crate::model::columnar::{
    BufferBackingList, ColumnData, ColumnVector, LogicalType, ScalarValue, StringView,
    VariantColumn,
};

use super::super::EngineError;
use super::super::row_store::flush_arena_chunk;
use super::dict::{builtin_propagates_null, is_uniform_const, peelable_dict, resize_const_col};
use super::{
    ErrorMask, ErrorPolicy, EvalEnv, EvalErrorCode, RowKind, col_row_kind,
    materialize_flat_if_needed, null_const_col, push_col_row_as_variant, record_row_validity,
};

#[inline(never)]
#[allow(clippy::too_many_arguments)]
fn splice_flat_slice<'src, T: Copy>(
    b_flat: &ColumnVector<'src>,
    f_flat: &ColumnVector<'src>,
    ba: &[T],
    fa: &[T],
    body_err: &ErrorMask,
    fb_err: &ErrorMask,
    len: usize,
    zero: T,
    wrap: impl FnOnce(Vec<T>) -> ColumnData<'src>,
) -> ColumnVector<'src> {
    let (mut val_bm, mut abs_bm) = (None, None);
    let out = (0..len)
        .map(|i| {
            let (src, err, val) = if body_err.is_error(i) {
                (f_flat, fb_err.is_error(i), fa[i])
            } else {
                (b_flat, false, ba[i])
            };
            if record_row_validity(src, i, err, len, &mut val_bm, &mut abs_bm) {
                val
            } else {
                zero
            }
        })
        .collect();
    ColumnVector::with_validity_and_absent(b_flat.logical_type.clone(), wrap(out), val_bm, abs_bm)
}

pub(super) fn splice_try_catch<'src>(
    body: &ColumnVector<'src>,
    fallback: &ColumnVector<'src>,
    body_err: &ErrorMask,
    fb_err: &ErrorMask,
    len: usize,
) -> ColumnVector<'src> {
    let (b_flat, f_flat) = (
        materialize_flat_if_needed(body, len),
        materialize_flat_if_needed(fallback, len),
    );
    if b_flat.logical_type == f_flat.logical_type {
        macro_rules! for_flat_data {
            ($($var:ident => $zero:expr),+ $(,)?) => {
                match (&b_flat.data, &f_flat.data) {
                    $((ColumnData::$var(ba), ColumnData::$var(fa)) => {
                        return splice_flat_slice(
                            &b_flat, &f_flat, ba, fa, body_err, fb_err, len, $zero, ColumnData::$var,
                        );
                    })+
                    (
                        ColumnData::StringView { views: ba, buffers: b_bufs },
                        ColumnData::StringView { views: fa, buffers: f_bufs },
                    ) => {
                        let mut buffers = b_bufs.clone();
                        let f_base = StringView::merge_buffer_lists(&mut buffers, f_bufs);
                        let sfa: Vec<StringView> =
                            fa.iter().map(|&sv| sv.shift_buf_idx(f_base)).collect();
                        return splice_flat_slice(
                            &b_flat,
                            &f_flat,
                            ba,
                            &sfa,
                            body_err,
                            fb_err,
                            len,
                            StringView::EMPTY,
                            |views| ColumnData::StringView { views, buffers },
                        );
                    }
                    _ => {}
                }
            };
        }
        for_flat_data!(
            FlatI32 => 0, FlatI64 => 0, FlatU64 => 0, FlatI128 => 0, FlatF64 => 0.0, FlatBool => 0,
        );
    }

    if body_err.entries().len() == len {
        let mut out = f_flat;
        for &(r, _) in fb_err.entries() {
            out.set_null(r as usize);
        }
        return out;
    }

    let (mut vc, mut owned, mut extra_bufs, mut scratch, mut val_bm, mut abs_bm) = (
        VariantColumn::with_capacity(len),
        Vec::new(),
        BufferBackingList::Empty,
        Vec::with_capacity(32),
        None,
        None,
    );
    for i in 0..len {
        let (src, err) = if body_err.is_error(i) {
            (&f_flat, fb_err.is_error(i))
        } else {
            (&b_flat, false)
        };
        if !record_row_validity(src, i, err, len, &mut val_bm, &mut abs_bm)
            || push_col_row_as_variant(&mut vc, src, i, &mut owned, &mut extra_bufs, &mut scratch)
                .is_err()
        {
            vc.push_null_row();
        }
    }
    let _ = flush_arena_chunk(&mut owned, &mut extra_bufs, None);
    vc.buffers = extra_bufs.into_owned();
    ColumnVector::with_validity_and_absent(
        LogicalType::Variant,
        ColumnData::Variant(Box::new(vc)),
        val_bm,
        abs_bm,
    )
}

pub(super) fn eval_builtin<'src>(
    env: &EvalEnv<'_, 'src>,
    builtin: BuiltinId,
    args: &[ExprId],
    mut policy: ErrorPolicy<'_>,
) -> Result<ColumnVector<'src>, EngineError> {
    let (len, cap) = (env.len, matches!(policy, ErrorPolicy::Capture(_)));
    if matches!(builtin, BuiltinId::Coalesce | BuiltinId::IfNull) {
        if args.is_empty() || (builtin == BuiltinId::IfNull && args.len() != 2) {
            return Err(EngineError::InvalidPlan("invalid coalesce argument count"));
        }
        let (mut acc, mut acc_err) = env.child(args[0], cap)?;
        for &(r, code) in acc_err.entries() {
            policy.record(r as usize, code)?;
        }
        for &id in &args[1..] {
            let mut missing = ErrorMask::new(len);
            for i in 0..len {
                if !acc_err.is_error(i) && col_row_kind(&acc, i) != RowKind::Valid {
                    missing.set_error(i, EvalErrorCode::TypeMismatch);
                }
            }
            if !missing.any_error() {
                break;
            }
            let (next, next_err) = env.child(id, true)?;
            let mut masked_next_err = ErrorMask::new(len);
            for &(r, _) in missing.entries() {
                if let Some(code) = next_err.code_at(r as usize) {
                    policy.record(r as usize, code)?;
                    acc_err.set_error(r as usize, code);
                    masked_next_err.set_error(r as usize, code);
                }
            }
            acc = splice_try_catch(&acc, &next, &missing, &masked_next_err, len);
        }
        return Ok(acc);
    }

    let (mut eval_cols, mut arg_errs, mut intervals) = (
        Vec::with_capacity(args.len()),
        Vec::with_capacity(args.len()),
        Vec::with_capacity(args.len()),
    );
    for &arg_id in args {
        let iv = match env.arena.node(arg_id) {
            Some(ExprNode::Interval(idx)) => env.arena.interval(idx),
            _ => None,
        };
        intervals.push(iv);
        let (col, err) = if iv.is_some() {
            (null_const_col(len), ErrorMask::new(len))
        } else {
            env.child(arg_id, cap)?
        };
        eval_cols.push(col);
        arg_errs.push(err);
    }
    if !eval_cols.is_empty() && arg_errs.iter().all(|e| !e.any_error()) {
        let (mut dict_idx, mut ok, mut other_has_absent) = (None, true, false);
        for (i, col) in eval_cols
            .iter()
            .enumerate()
            .filter(|&(i, _)| intervals[i].is_none())
        {
            if peelable_dict(col, &arg_errs[i], len).is_some() {
                if dict_idx.replace(i).is_some() {
                    ok = false;
                    break;
                }
            } else if is_uniform_const(col) {
                other_has_absent |= matches!(
                    &col.data,
                    ColumnData::Constant {
                        value: ScalarValue::Absent,
                        ..
                    }
                );
            } else {
                ok = false;
                break;
            }
        }
        if ok
            && let Some(di) = dict_idx
            && let Some(out) = env.try_peel(
                &eval_cols[di],
                &arg_errs[di],
                eval_cols[di].is_fast_all_valid()
                    || (!eval_cols[di].has_absent()
                        && builtin_propagates_null(builtin)
                        && (env.dialect != EvalDialect::Sq || !other_has_absent)),
                env.dialect != EvalDialect::Sql3vl,
                &mut policy,
                &mut |vals, dlen, _, de| {
                    let peeled_errs = vec![ErrorMask::new(dlen); eval_cols.len()];
                    let peeled_cols: Vec<_> = eval_cols
                        .iter()
                        .enumerate()
                        .map(|(i, c)| {
                            if i == di {
                                vals.clone()
                            } else if intervals[i].is_some() {
                                null_const_col(dlen)
                            } else {
                                resize_const_col(c, dlen)
                            }
                        })
                        .collect();
                    super::super::stdlib::dispatch_builtin(
                        builtin,
                        &peeled_cols,
                        &super::super::stdlib::EvalContext {
                            dialect: env.dialect,
                            row_count: dlen,
                            arg_errors: &peeled_errs,
                            intervals: &intervals,
                        },
                        &mut ErrorPolicy::Capture(de),
                    )
                },
            )?
        {
            return Ok(out);
        }
    }

    let ctx = super::super::stdlib::EvalContext {
        dialect: env.dialect,
        row_count: len,
        arg_errors: &arg_errs,
        intervals: &intervals,
    };
    super::super::stdlib::dispatch_builtin(builtin, &eval_cols, &ctx, &mut policy)
}
