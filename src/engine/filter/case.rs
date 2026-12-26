//! Vectorized `CASE WHEN ... THEN ... ELSE ... END` evaluation with specialized 1-arm/2-arm
//! PIVOT fast paths and zero-copy `StringView` arm gathering.

use alloc::boxed::Box;
use alloc::vec;
use alloc::vec::Vec;

use crate::ir::ExprId;
use crate::model::columnar::{
    BATCH_SIZE, BufferBacking, BufferBackingList, ColumnData, ColumnVector, DictKeys, LogicalType,
    ScalarValue, StringView, ValidityBitmap,
};

use super::super::EngineError;
use super::super::stdlib::{mark_absent, mark_null};
use super::logic::col_as_bool;
use super::{ErrorMask, ErrorPolicy, EvalEnv};

const CASE_UNDECIDED: u8 = 254;
const CASE_NULL: u8 = 255;

#[inline]
fn record_case_null_absent(
    col: &ColumnVector<'_>,
    row: usize,
    dst_row: usize,
    len: usize,
    val_bm: &mut Option<ValidityBitmap>,
    abs_bm: &mut Option<Box<ValidityBitmap>>,
) {
    mark_null(val_bm, len, dst_row);
    if col.is_absent(row) {
        mark_absent(abs_bm, len, dst_row);
    }
}

enum CaseNumArm<'a, 'src, T: Copy> {
    Flat {
        vals: &'a [T],
        col: &'a ColumnVector<'src>,
        all_valid: bool,
    },
    FlatI32 {
        vals: &'a [i32],
        col: &'a ColumnVector<'src>,
        all_valid: bool,
    },
    FlatI64 {
        vals: &'a [i64],
        col: &'a ColumnVector<'src>,
        all_valid: bool,
    },
    FlatU64 {
        vals: &'a [u64],
        col: &'a ColumnVector<'src>,
        all_valid: bool,
    },
    Dict {
        keys: &'a DictKeys,
        values: &'a ColumnVector<'src>,
        col: &'a ColumnVector<'src>,
    },
    ConstValid(T),
    ConstNull,
    ConstAbsent,
}

#[inline(always)]
fn read_num_arm<T: Copy>(
    arm: &CaseNumArm<'_, '_, T>,
    row: usize,
    from_i32: fn(i32) -> T,
    from_i64: fn(i64) -> T,
    from_u64: fn(u64) -> T,
    read_leaf: fn(&ColumnVector<'_>, usize) -> Option<T>,
) -> (Option<T>, bool) {
    macro_rules! read_flat {
        ($vals:expr, $col:expr, $all_valid:expr, $conv:expr) => {
            if *$all_valid || $col.is_valid(row) {
                (Some($conv($vals[row])), false)
            } else {
                (None, $col.is_absent(row))
            }
        };
    }
    match arm {
        CaseNumArm::Flat {
            vals,
            col,
            all_valid,
        } => read_flat!(vals, col, all_valid, |x| x),
        CaseNumArm::FlatI32 {
            vals,
            col,
            all_valid,
        } => read_flat!(vals, col, all_valid, from_i32),
        CaseNumArm::FlatI64 {
            vals,
            col,
            all_valid,
        } => read_flat!(vals, col, all_valid, from_i64),
        CaseNumArm::FlatU64 {
            vals,
            col,
            all_valid,
        } => read_flat!(vals, col, all_valid, from_u64),
        CaseNumArm::Dict { keys, values, col } => {
            if !col.is_valid(row) {
                return (None, col.is_absent(row));
            }
            let k = keys.get(row);
            if !values.is_valid(k) {
                return (None, values.is_absent(k));
            }
            (read_leaf(values, k), false)
        }
        CaseNumArm::ConstValid(v) => (Some(*v), false),
        CaseNumArm::ConstNull => (None, false),
        CaseNumArm::ConstAbsent => (None, true),
    }
}

#[inline(never)]
#[allow(clippy::too_many_arguments)]
fn gather_case_num<'src, T: Copy + Default>(
    out_ty: LogicalType,
    arms: &[CaseNumArm<'_, 'src, T>],
    branch_idx: &[u8],
    allow_two_arm_fast: bool,
    wrap: fn(Vec<T>) -> ColumnData<'src>,
    from_i32: fn(i32) -> T,
    from_i64: fn(i64) -> T,
    from_u64: fn(u64) -> T,
    read_leaf: fn(&ColumnVector<'_>, usize) -> Option<T>,
) -> ColumnVector<'src> {
    let len = branch_idx.len();
    // Ultra-fast 1-arm PIVOT / CASE WHEN c THEN a END (implicit NULL else) path.
    if arms.len() == 1 && !allow_two_arm_fast {
        #[inline(always)]
        fn build_one<'src, T: Copy + Default>(
            out_ty: LogicalType,
            branch_idx: &[u8],
            wrap: fn(Vec<T>) -> ColumnData<'src>,
            mut get: impl FnMut(usize) -> T,
        ) -> ColumnVector<'src> {
            let len = branch_idx.len();
            let (mut out, mut bm, mut valid) = (
                Vec::with_capacity(len),
                ValidityBitmap::all_null(len),
                0usize,
            );
            for (row, &tag) in branch_idx.iter().enumerate() {
                if tag == 0 {
                    out.push(get(row));
                    bm.set_valid(row);
                    valid += 1;
                } else {
                    out.push(T::default());
                }
            }
            ColumnVector::with_validity(out_ty, wrap(out), (valid < len).then_some(bm))
        }
        match &arms[0] {
            CaseNumArm::Flat {
                vals: a,
                all_valid: true,
                ..
            } => return build_one(out_ty, branch_idx, wrap, |r| a[r]),
            CaseNumArm::ConstValid(a) => {
                let a = *a;
                return build_one(out_ty, branch_idx, wrap, |_| a);
            }
            _ => {}
        }
    }
    // Ultra-fast branchless 2-arm PIVOT / CASE WHEN c THEN a ELSE b END path.
    if allow_two_arm_fast && arms.len() == 2 {
        #[inline(always)]
        fn build_two<'src, T: Copy>(
            out_ty: LogicalType,
            branch_idx: &[u8],
            wrap: fn(Vec<T>) -> ColumnData<'src>,
            mut pick: impl FnMut(usize, u8) -> T,
        ) -> ColumnVector<'src> {
            let mut out = Vec::with_capacity(branch_idx.len());
            for (row, &tag) in branch_idx.iter().enumerate() {
                out.push(pick(row, tag));
            }
            ColumnVector::new(out_ty, wrap(out))
        }
        match (&arms[0], &arms[1]) {
            (
                CaseNumArm::Flat {
                    vals: a,
                    all_valid: true,
                    ..
                },
                CaseNumArm::ConstValid(b),
            ) => {
                let b = *b;
                return build_two(
                    out_ty,
                    branch_idx,
                    wrap,
                    |r, t| if t == 0 { a[r] } else { b },
                );
            }
            (
                CaseNumArm::ConstValid(a),
                CaseNumArm::Flat {
                    vals: b,
                    all_valid: true,
                    ..
                },
            ) => {
                let a = *a;
                return build_two(
                    out_ty,
                    branch_idx,
                    wrap,
                    |r, t| if t == 0 { a } else { b[r] },
                );
            }
            (
                CaseNumArm::Flat {
                    vals: a,
                    all_valid: true,
                    ..
                },
                CaseNumArm::Flat {
                    vals: b,
                    all_valid: true,
                    ..
                },
            ) => {
                return build_two(
                    out_ty,
                    branch_idx,
                    wrap,
                    |r, t| if t == 0 { a[r] } else { b[r] },
                );
            }
            (CaseNumArm::ConstValid(a), CaseNumArm::ConstValid(b)) => {
                let (a, b) = (*a, *b);
                return build_two(out_ty, branch_idx, wrap, |_, t| if t == 0 { a } else { b });
            }
            _ => {}
        }
    }

    let mut out = Vec::with_capacity(len);
    let mut val_bm: Option<ValidityBitmap> = None;
    let mut abs_bm: Option<Box<ValidityBitmap>> = None;
    let arm_count = arms.len();
    for (row, &tag) in branch_idx.iter().enumerate() {
        let idx = tag as usize;
        if idx >= arm_count {
            mark_null(&mut val_bm, len, row);
            out.push(T::default());
            continue;
        }
        let (val, is_abs) = read_num_arm(&arms[idx], row, from_i32, from_i64, from_u64, read_leaf);
        match val {
            Some(v) => out.push(v),
            None => {
                mark_null(&mut val_bm, len, row);
                if is_abs {
                    mark_absent(&mut abs_bm, len, row);
                }
                out.push(T::default());
            }
        }
    }
    ColumnVector::with_validity_and_absent(out_ty, wrap(out), val_bm, abs_bm)
}

enum CaseStrArm<'a, 'src> {
    Flat {
        views: &'a [StringView],
        base: u32,
        col: &'a ColumnVector<'src>,
        all_valid: bool,
    },
    Dict {
        keys: &'a DictKeys,
        views: &'a [StringView],
        base: u32,
        values: &'a ColumnVector<'src>,
        col: &'a ColumnVector<'src>,
    },
    ConstValid(StringView),
    ConstNull,
    ConstAbsent,
}

fn gather_case_strings<'src>(
    out_ty: &LogicalType,
    arms: &[&ColumnVector<'src>],
    branch_idx: &[u8],
) -> Option<ColumnVector<'src>> {
    let len = branch_idx.len();
    let mut buffers: BufferBackingList<'src> = BufferBackingList::Empty;
    let mut parsed = Vec::with_capacity(arms.len());
    for &col in arms {
        let arm = match &col.data {
            ColumnData::StringView {
                views,
                buffers: arm_bufs,
            } => {
                let base = StringView::merge_buffer_lists(&mut buffers, arm_bufs);
                CaseStrArm::Flat {
                    views,
                    base,
                    col,
                    all_valid: col.is_fast_all_valid(),
                }
            }
            ColumnData::Dictionary { keys, values } => {
                let ColumnData::StringView {
                    views,
                    buffers: arm_bufs,
                } = &values.data
                else {
                    return None;
                };
                let base = StringView::merge_buffer_lists(&mut buffers, arm_bufs);
                CaseStrArm::Dict {
                    keys,
                    views,
                    base,
                    values,
                    col,
                }
            }
            ColumnData::Constant { value, .. } => match value {
                ScalarValue::Null => CaseStrArm::ConstNull,
                ScalarValue::Absent => CaseStrArm::ConstAbsent,
                _ => {
                    let bytes = match value {
                        ScalarValue::Utf8(s) if *out_ty == LogicalType::Utf8 => s.as_bytes(),
                        ScalarValue::Binary(b) if *out_ty == LogicalType::Binary => b.as_slice(),
                        _ => return None,
                    };
                    let sv = match StringView::try_new_inline(bytes) {
                        Some(inl) => inl,
                        None => {
                            let idx = u32::try_from(buffers.len()).ok()?;
                            buffers.push(BufferBacking::from_vec(bytes.to_vec()));
                            StringView::new_outline(bytes, idx, 0)
                        }
                    };
                    CaseStrArm::ConstValid(sv)
                }
            },
            _ => return None,
        };
        parsed.push(arm);
    }

    let mut views = Vec::with_capacity(len);
    let mut val_bm: Option<ValidityBitmap> = None;
    let mut abs_bm: Option<Box<ValidityBitmap>> = None;
    let arm_count = parsed.len();
    for (row, &tag) in branch_idx.iter().enumerate() {
        let idx = tag as usize;
        if idx >= arm_count {
            mark_null(&mut val_bm, len, row);
            views.push(StringView::EMPTY);
            continue;
        }
        match &parsed[idx] {
            CaseStrArm::Flat {
                views: svs,
                base,
                col,
                all_valid,
            } => {
                if *all_valid || col.is_valid(row) {
                    views.push(svs[row].shift_buf_idx(*base));
                } else {
                    record_case_null_absent(col, row, row, len, &mut val_bm, &mut abs_bm);
                    views.push(StringView::EMPTY);
                }
            }
            CaseStrArm::Dict {
                keys,
                views: svs,
                base,
                values,
                col,
            } => {
                if !col.is_valid(row) {
                    record_case_null_absent(col, row, row, len, &mut val_bm, &mut abs_bm);
                    views.push(StringView::EMPTY);
                } else {
                    let k = keys.get(row);
                    if values.is_valid(k) {
                        views.push(svs[k].shift_buf_idx(*base));
                    } else {
                        record_case_null_absent(values, k, row, len, &mut val_bm, &mut abs_bm);
                        views.push(StringView::EMPTY);
                    }
                }
            }
            CaseStrArm::ConstValid(sv) => views.push(*sv),
            CaseStrArm::ConstNull => {
                mark_null(&mut val_bm, len, row);
                views.push(StringView::EMPTY);
            }
            CaseStrArm::ConstAbsent => {
                mark_null(&mut val_bm, len, row);
                mark_absent(&mut abs_bm, len, row);
                views.push(StringView::EMPTY);
            }
        }
    }
    Some(ColumnVector::with_validity_and_absent(
        out_ty.clone(),
        ColumnData::StringView { views, buffers },
        val_bm,
        abs_bm,
    ))
}

fn try_gather_case_typed<'src>(
    out_ty: &LogicalType,
    arms: &[&ColumnVector<'src>],
    branch_idx: &[u8],
    allow_two_arm_fast: bool,
) -> Option<ColumnVector<'src>> {
    macro_rules! gather_num {
        (
            exact: $exact:expr, $flat:ident, $fi32:expr, $fi64:expr, $fu64:expr,
            extra: { $( $ep:pat => $ev:ident ($ev_vals:ident) ),* },
            consts: { $( $cp:pat => $ce:expr ),+ },
            dict: $dp:pat,
            leaf: $leaf:expr
        ) => {{
            let mut parsed = Vec::with_capacity(arms.len());
            for &col in arms {
                if $exact
                    && !matches!(col.logical_type.unwrap_dict(), LogicalType::Null)
                    && col.logical_type.unwrap_dict() != out_ty
                {
                    return None;
                }
                parsed.push(match &col.data {
                    ColumnData::$flat(vals) => CaseNumArm::Flat { vals, col, all_valid: col.is_fast_all_valid() },
                    $( $ep => CaseNumArm::$ev { vals: $ev_vals, col, all_valid: col.is_fast_all_valid() }, )*
                    ColumnData::Constant { value, .. } => match value {
                        $( $cp => CaseNumArm::ConstValid($ce), )+
                        ScalarValue::Null => CaseNumArm::ConstNull,
                        ScalarValue::Absent => CaseNumArm::ConstAbsent,
                        _ => return None,
                    },
                    ColumnData::Dictionary { keys, values } if matches!(values.data, $dp) => {
                        CaseNumArm::Dict { keys, values, col }
                    }
                    _ => return None,
                });
            }
            Some(gather_case_num(out_ty.clone(), &parsed, branch_idx, allow_two_arm_fast, ColumnData::$flat, $fi32, $fi64, $fu64, $leaf))
        }};
        ($exact:expr, $flat:ident, $const_pat:pat => $const_val:expr) => {
            gather_num!(
                exact: $exact, $flat, |_| Default::default(), |_| Default::default(), |_| Default::default(),
                extra: {},
                consts: { $const_pat => $const_val },
                dict: ColumnData::$flat(_),
                leaf: |v, r| match &v.data { ColumnData::$flat(s) => Some(s[r]), _ => None }
            )
        };
    }
    match out_ty {
        LogicalType::Int64 => gather_num!(
            exact: false, FlatI64, i64::from, |x| x, |_| 0,
            extra: { ColumnData::FlatI32(v) => FlatI32(v) },
            consts: { ScalarValue::Int64(v) => *v, ScalarValue::Int32(v) => i64::from(*v) },
            dict: ColumnData::FlatI64(_) | ColumnData::FlatI32(_),
            leaf: |v, r| match &v.data {
                ColumnData::FlatI64(s) => Some(s[r]),
                ColumnData::FlatI32(s) => Some(i64::from(s[r])),
                _ => None,
            }
        ),
        LogicalType::UInt64 => gather_num!(false, FlatU64, ScalarValue::UInt64(v) => *v),
        LogicalType::Int32 | LogicalType::Date32 => {
            gather_num!(false, FlatI32, ScalarValue::Int32(v) | ScalarValue::Date32(v) => *v)
        }
        LogicalType::Float64 => gather_num!(
            exact: false, FlatF64, f64::from, |x| x as f64, |x| x as f64,
            extra: {
                ColumnData::FlatI64(v) => FlatI64(v),
                ColumnData::FlatI32(v) => FlatI32(v),
                ColumnData::FlatU64(v) => FlatU64(v)
            },
            consts: {
                ScalarValue::Float64(v) => *v,
                ScalarValue::Int64(v) => *v as f64,
                ScalarValue::Int32(v) => f64::from(*v),
                ScalarValue::UInt64(v) => *v as f64
            },
            dict: ColumnData::FlatF64(_) | ColumnData::FlatI64(_) | ColumnData::FlatI32(_) | ColumnData::FlatU64(_),
            leaf: |v, r| match &v.data {
                ColumnData::FlatF64(s) => Some(s[r]),
                ColumnData::FlatI64(s) => Some(s[r] as f64),
                ColumnData::FlatI32(s) => Some(f64::from(s[r])),
                ColumnData::FlatU64(s) => Some(s[r] as f64),
                _ => None,
            }
        ),
        LogicalType::Bool => gather_num!(false, FlatBool, ScalarValue::Bool(v) => u8::from(*v)),
        LogicalType::Timestamp64 { .. } => {
            gather_num!(true, FlatI64, ScalarValue::Timestamp64 { ticks, .. } => *ticks)
        }
        LogicalType::Decimal { precision, .. } if *precision > 18 => {
            gather_num!(true, FlatI128, ScalarValue::Int128(v) | ScalarValue::Decimal128 { value: v, .. } => *v)
        }
        LogicalType::Utf8 | LogicalType::Binary => gather_case_strings(out_ty, arms, branch_idx),
        _ => None,
    }
}

pub(super) fn eval_case_expr<'src>(
    env: &EvalEnv<'_, 'src>,
    pairs: &[ExprId],
    else_expr: Option<ExprId>,
    mut policy: ErrorPolicy<'_>,
) -> Result<ColumnVector<'src>, EngineError> {
    let mut conds = Vec::with_capacity(pairs.len() / 2);
    let mut vals = Vec::with_capacity(pairs.len() / 2 + 1);
    for ch in pairs.as_chunks::<2>().0 {
        conds.push(env.child(ch[0], true)?);
        vals.push(env.child(ch[1], true)?);
    }
    let else_eval = else_expr.map(|id| env.child(id, true)).transpose()?;
    let val_types: Vec<LogicalType> = vals
        .iter()
        .chain(else_eval.iter())
        .map(|(c, _)| c.logical_type.clone())
        .collect();
    let out_ty = super::super::stdlib::common_type(&val_types);
    let len = env.len;
    if len == 0 {
        return Ok(ColumnVector::new_empty(out_ty, 0));
    }

    if conds.len() <= 253 {
        let mut stack_idx = [CASE_UNDECIDED; BATCH_SIZE];
        let mut heap_idx: Vec<u8>;
        let branch_idx: &mut [u8] = if len <= BATCH_SIZE {
            &mut stack_idx[..len]
        } else {
            heap_idx = vec![CASE_UNDECIDED; len];
            &mut heap_idx
        };

        let any_cond_err = conds.iter().any(|(_, e)| e.any_error());
        let fallback_tag = if else_eval.is_some() {
            conds.len() as u8
        } else {
            CASE_NULL
        };

        if any_cond_err {
            for (row, dst) in branch_idx.iter_mut().enumerate() {
                let mut chosen = fallback_tag;
                for (i, (ccol, cerr)) in conds.iter().enumerate() {
                    if let Some(code) = cerr.code_at(row) {
                        policy.record(row, code)?;
                        chosen = CASE_NULL;
                        break;
                    }
                    if ccol.is_valid(row) && col_as_bool(ccol, row, env.dialect)? {
                        chosen = i as u8;
                        break;
                    }
                }
                *dst = chosen;
            }
        } else {
            let mut remaining = len;
            for (i, (ccol, _)) in conds.iter().enumerate() {
                if remaining == 0 {
                    break;
                }
                let tag = i as u8;
                match &ccol.data {
                    ColumnData::FlatBool(bits) if ccol.is_fast_all_valid() => {
                        if i == 0 {
                            for (dst, &b) in branch_idx.iter_mut().zip(&bits[..len]) {
                                if b != 0 {
                                    *dst = 0;
                                    remaining -= 1;
                                }
                            }
                        } else {
                            for (dst, &b) in branch_idx.iter_mut().zip(&bits[..len]) {
                                if *dst == CASE_UNDECIDED && b != 0 {
                                    *dst = tag;
                                    remaining -= 1;
                                }
                            }
                        }
                    }
                    ColumnData::FlatBool(bits) => {
                        for (row, dst) in branch_idx.iter_mut().enumerate() {
                            if *dst == CASE_UNDECIDED && ccol.is_valid(row) && bits[row] != 0 {
                                *dst = tag;
                                remaining -= 1;
                            }
                        }
                    }
                    ColumnData::Constant { .. } => {
                        if ccol.is_valid(0) && col_as_bool(ccol, 0, env.dialect)? {
                            for dst in branch_idx.iter_mut() {
                                if *dst == CASE_UNDECIDED {
                                    *dst = tag;
                                }
                            }
                            remaining = 0;
                            break;
                        }
                    }
                    _ => {
                        for (row, dst) in branch_idx.iter_mut().enumerate() {
                            if *dst == CASE_UNDECIDED
                                && ccol.is_valid(row)
                                && col_as_bool(ccol, row, env.dialect)?
                            {
                                *dst = tag;
                                remaining -= 1;
                            }
                        }
                    }
                }
            }
            if remaining > 0 {
                for dst in branch_idx.iter_mut() {
                    if *dst == CASE_UNDECIDED {
                        *dst = fallback_tag;
                    }
                }
            }
        }

        let mut arm_cols: Vec<&ColumnVector<'src>> = Vec::with_capacity(vals.len() + 1);
        let mut arm_errs: Vec<&ErrorMask> = Vec::with_capacity(vals.len() + 1);
        for (col, err) in &vals {
            arm_cols.push(col);
            arm_errs.push(err);
        }
        if let Some((col, err)) = else_eval.as_ref() {
            arm_cols.push(col);
            arm_errs.push(err);
        }

        let any_arm_err = arm_errs.iter().any(|e| e.any_error());
        if any_arm_err {
            for (row, dst) in branch_idx.iter_mut().enumerate() {
                let b = *dst as usize;
                if b < arm_errs.len()
                    && let Some(code) = arm_errs[b].code_at(row)
                {
                    policy.record(row, code)?;
                    *dst = CASE_NULL;
                }
            }
        }

        let allow_two_arm_fast = else_eval.is_some() && !any_cond_err && !any_arm_err;
        if let Some(col) = try_gather_case_typed(&out_ty, &arm_cols, branch_idx, allow_two_arm_fast)
        {
            return Ok(col);
        }

        let mut out = Vec::with_capacity(len);
        for (row, &tag) in branch_idx.iter().enumerate() {
            let b = tag as usize;
            out.push(if b < arm_cols.len() {
                arm_cols[b].slice_row_typed_scalar(row)
            } else {
                ScalarValue::Null
            });
        }
        return super::super::stdlib::scalars_to_column(out_ty, &out);
    }

    let mut out = Vec::with_capacity(len);
    for row in 0..len {
        let mut branch: Option<&(ColumnVector<'src>, ErrorMask)> = None;
        let mut cond_errored = false;
        for (i, (ccol, cerr)) in conds.iter().enumerate() {
            if let Some(code) = cerr.code_at(row) {
                policy.record(row, code)?;
                cond_errored = true;
                break;
            }
            if ccol.is_valid(row) && col_as_bool(ccol, row, env.dialect)? {
                branch = Some(&vals[i]);
                break;
            }
        }
        out.push(if cond_errored {
            ScalarValue::Null
        } else if let Some((col, err)) = branch.or(else_eval.as_ref()) {
            if let Some(code) = err.code_at(row) {
                policy.record(row, code)?;
                ScalarValue::Null
            } else {
                col.slice_row_typed_scalar(row)
            }
        } else {
            ScalarValue::Null
        });
    }
    super::super::stdlib::scalars_to_column(out_ty, &out)
}
