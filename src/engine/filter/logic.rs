//! Boolean truthiness, 2VL/3VL/4VL chunked logical operators, unary predicates, and regex matching.

use alloc::string::String;
use alloc::vec::Vec;

use crate::ir::{BinaryOp, EvalDialect, LogicMode, LogicPlanes, UnaryOp};
use crate::model::columnar::{ColumnData, ColumnVector, LogicalType, ScalarValue, VariantRef};

use super::super::EngineError;
use super::super::stdlib::{mark_absent, mark_null};
use super::{ErrorMask, ErrorPolicy, EvalErrorCode, RowKind, arith, col_row_kind};

/// Reusable per-worker regex cache + scratch for [`super::apply_filter_arena_cached`].
#[derive(Default)]
pub(crate) struct FilterRegexCache {
    slot: Option<(
        String,
        crate::engine::auto::regex::CompiledRegex,
        crate::engine::auto::regex::RegexScratch,
    )>,
}

impl FilterRegexCache {
    pub(super) fn get_or_compile(
        &mut self,
        spec: &str,
    ) -> Result<
        (
            &crate::engine::auto::regex::CompiledRegex,
            &mut crate::engine::auto::regex::RegexScratch,
        ),
        EngineError,
    > {
        let hit = self.slot.as_ref().is_some_and(|(s, _, _)| s == spec);
        if !hit {
            let re = compile_regex_spec(spec)?;
            let sc = re.new_scratch();
            self.slot = Some((String::from(spec), re, sc));
        }
        let (_, re, sc) = self.slot.as_mut().unwrap();
        Ok((re, sc))
    }
}

pub(super) fn eval_const_truthy(
    value: &ScalarValue,
    dialect: EvalDialect,
) -> Result<bool, EngineError> {
    match (dialect, value) {
        (EvalDialect::Sql3vl | EvalDialect::Sq, ScalarValue::Bool(true)) => Ok(true),
        (EvalDialect::Sql3vl, _)
        | (_, ScalarValue::Bool(false) | ScalarValue::Null | ScalarValue::Absent) => Ok(false),
        (EvalDialect::Sq, _) => Err(EngineError::TypeMismatch(
            "expected Bool or nullish filter predicate",
        )),
        (EvalDialect::Jq2vl, _) => Ok(true),
    }
}

#[inline(never)]
pub(super) fn col_as_bool(
    col: &ColumnVector<'_>,
    row: usize,
    dialect: EvalDialect,
) -> Result<bool, EngineError> {
    let err = || Err(EngineError::TypeMismatch("expected Bool operand"));
    match &col.data {
        ColumnData::FlatBool(v) => Ok(v[row] != 0),
        ColumnData::Constant { value, .. } => match value {
            ScalarValue::Bool(b) => Ok(*b),
            ScalarValue::Null | ScalarValue::Absent => Ok(false),
            _ if dialect == EvalDialect::Jq2vl => Ok(true),
            _ => err(),
        },
        ColumnData::Dictionary { keys, values } => col_as_bool(values, keys.get(row), dialect),
        ColumnData::Variant(vc) => match vc.value_ref(row) {
            None | Some(VariantRef::Null) => Ok(false),
            Some(VariantRef::Bool(b)) => Ok(b),
            Some(_) if dialect == EvalDialect::Jq2vl => Ok(true),
            Some(_) => err(),
        },
        _ if dialect == EvalDialect::Jq2vl => Ok(true),
        _ => err(),
    }
}

fn decode_logic_chunk(
    col: &ColumnVector<'_>,
    err: &ErrorMask,
    start: usize,
    count: usize,
    active_mask: u64,
    dialect: EvalDialect,
    policy: &mut ErrorPolicy<'_>,
) -> Result<(LogicPlanes, u64), EngineError> {
    let (mut t, mut k, mut p, mut em) = (0u64, 0u64, 0u64, 0u64);
    for lane in 0..count {
        let bit = 1u64 << lane;
        if (active_mask & bit) == 0 {
            continue;
        }
        let i = start + lane;
        if let Some(code) = err.code_at(i) {
            policy.record(i, code)?;
            em |= bit;
            continue;
        }
        match col_row_kind(col, i) {
            RowKind::Absent => {}
            RowKind::Null => p |= bit,
            RowKind::Valid => {
                p |= bit;
                match col_as_bool(col, i, dialect) {
                    Ok(b) => {
                        k |= bit;
                        if b {
                            t |= bit;
                        }
                    }
                    Err(_) => {
                        policy.record(i, EvalErrorCode::TypeMismatch)?;
                        em |= bit;
                    }
                }
            }
        }
    }
    Ok((
        LogicPlanes::from_column_planes(t, k, p, dialect.config().logic),
        em,
    ))
}

#[inline(never)]
fn eval_logic_chunks<'src>(
    len: usize,
    f: &mut dyn FnMut(usize, usize, u64) -> Result<(u64, u64), EngineError>,
) -> Result<ColumnVector<'src>, EngineError> {
    let (mut out, mut val_bm, mut start) = (Vec::with_capacity(len), None, 0);
    while start < len {
        let count = (len - start).min(64);
        let mask = if count == 64 { !0 } else { (1u64 << count) - 1 };
        let (out_t, null_mask) = f(start, count, mask)?;
        for lane in 0..count {
            let bit = 1u64 << lane;
            if (null_mask & bit) != 0 {
                out.push(0);
                mark_null(&mut val_bm, len, start + lane);
            } else {
                out.push(u8::from((out_t & bit) != 0));
            }
        }
        start += count;
    }
    Ok(ColumnVector::with_validity(
        LogicalType::Bool,
        ColumnData::FlatBool(out),
        val_bm,
    ))
}

#[inline(never)]
pub(super) fn eval_bool_rows<'src>(
    len: usize,
    policy: &mut ErrorPolicy<'_>,
    err_at: &mut dyn FnMut(usize) -> Option<EvalErrorCode>,
    f: &mut dyn FnMut(usize) -> bool,
) -> Result<ColumnVector<'src>, EngineError> {
    let (mut out, mut val_bm) = (Vec::with_capacity(len), None);
    for i in 0..len {
        if let Some(code) = err_at(i) {
            policy.record(i, code)?;
            out.push(0);
            mark_null(&mut val_bm, len, i);
        } else {
            out.push(u8::from(f(i)));
        }
    }
    Ok(ColumnVector::with_validity(
        LogicalType::Bool,
        ColumnData::FlatBool(out),
        val_bm,
    ))
}

pub(super) fn eval_unary<'src>(
    op: UnaryOp,
    arg: &ColumnVector<'src>,
    arg_err: &ErrorMask,
    len: usize,
    dialect: EvalDialect,
    mut policy: ErrorPolicy<'_>,
) -> Result<ColumnVector<'src>, EngineError> {
    if op == UnaryOp::Neg {
        return arith::eval_unary_neg(arg, arg_err, len, dialect, policy);
    }
    let logic = dialect.config().logic;
    if op == UnaryOp::Not {
        return eval_logic_chunks(len, &mut |start, count, mask| {
            let (lp, em) =
                decode_logic_chunk(arg, arg_err, start, count, mask, dialect, &mut policy)?;
            let r = lp.not_for(logic);
            Ok((
                r.to_truthy_mask(),
                if logic == LogicMode::Sql3vl {
                    (!r.k & mask) | em
                } else {
                    em
                },
            ))
        });
    }
    eval_bool_rows(len, &mut policy, &mut |i| arg_err.code_at(i), &mut |i| {
        let rk = col_row_kind(arg, i);
        match op {
            UnaryOp::IsPresent => rk != RowKind::Absent,
            UnaryOp::IsNull => {
                rk == RowKind::Null || (logic != LogicMode::Sq4vl && rk == RowKind::Absent)
            }
            UnaryOp::IsNotNull => rk == RowKind::Valid,
            UnaryOp::Neg | UnaryOp::Not => unreachable!(),
        }
    })
}

#[allow(clippy::too_many_arguments)]
pub(super) fn eval_logic_cols<'src>(
    op: BinaryOp,
    lhs: &ColumnVector<'src>,
    l_err: &ErrorMask,
    rhs: &ColumnVector<'src>,
    r_err: &ErrorMask,
    dialect: EvalDialect,
    len: usize,
    mut policy: ErrorPolicy<'_>,
) -> Result<ColumnVector<'src>, EngineError> {
    let logic = dialect.config().logic;
    let is_and = op == BinaryOp::And;
    eval_logic_chunks(len, &mut |start, count, mask| {
        let (lp, l_em) = decode_logic_chunk(lhs, l_err, start, count, mask, dialect, &mut policy)?;
        let dom_mask = if is_and {
            match logic {
                LogicMode::Sql3vl => !lp.t & lp.k,
                LogicMode::Jq2vl | LogicMode::Sq4vl => !lp.to_truthy_mask(),
            }
        } else {
            lp.to_truthy_mask()
        };
        let need_rhs = mask & !dom_mask & !l_em;
        let (rp, r_em) = if need_rhs != 0 {
            decode_logic_chunk(rhs, r_err, start, count, need_rhs, dialect, &mut policy)?
        } else {
            (LogicPlanes::default(), 0)
        };
        let res = if is_and { lp.and(rp) } else { lp.or(rp) };
        let err_mask = l_em | r_em;
        Ok((
            res.to_truthy_mask(),
            if logic == LogicMode::Sql3vl {
                (!res.k & mask) | err_mask
            } else {
                err_mask
            },
        ))
    })
}

pub(super) fn compile_regex_spec(
    spec: &str,
) -> Result<crate::engine::auto::regex::CompiledRegex, EngineError> {
    let (flags, pat) = BinaryOp::decode_regex_spec(spec)
        .ok_or(EngineError::InvalidPlan("invalid regex match spec"))?;
    let opts = crate::engine::auto::regex::RegexOptions {
        unicode: (flags & BinaryOp::REGEX_FLAG_UNICODE) != 0,
        case_insensitive: (flags & BinaryOp::REGEX_FLAG_CI) != 0,
        multi_line: false,
        dot_matches_new_line: (flags & BinaryOp::REGEX_FLAG_DOT_ALL) != 0,
        ..crate::engine::auto::regex::RegexOptions::default()
    };
    crate::engine::auto::regex::CompiledRegex::compile(pat, &opts)
        .map_err(|_| EngineError::InvalidPlan("regex compile error"))
}

fn col_row_utf8_bytes<'a>(col: &'a ColumnVector<'_>, row: usize) -> Option<&'a [u8]> {
    match col.row_view(row) {
        Some(crate::model::value_view::ValueView::Utf8(b)) => Some(b),
        _ => match col.decode().row_variant_ref(row) {
            Some(VariantRef::Str(b)) => Some(b),
            _ => None,
        },
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn eval_regex_match<'src>(
    lhs: &ColumnVector<'_>,
    l_err: &ErrorMask,
    rhs: &ColumnVector<'_>,
    r_err: &ErrorMask,
    len: usize,
    dialect: EvalDialect,
    mut policy: ErrorPolicy<'_>,
) -> Result<ColumnVector<'src>, EngineError> {
    let spec = match &rhs.data {
        ColumnData::Constant {
            value: ScalarValue::Utf8(s),
            ..
        } if !r_err.any_error() => s.as_str(),
        _ => return Err(EngineError::InvalidPlan("regex pattern must be a constant")),
    };
    let compiled = compile_regex_spec(spec)?;
    let mut scratch = compiled.new_scratch();
    let (mut out, mut val_bm, mut abs_bm) = (Vec::with_capacity(len), None, None);
    for i in 0..len {
        let ok_res = if let Some(code) = l_err.code_at(i).or_else(|| r_err.code_at(i)) {
            Err(code)
        } else {
            match col_row_kind(lhs, i) {
                RowKind::Valid => col_row_utf8_bytes(lhs, i)
                    .map(|b| Some(compiled.is_match(b, &mut scratch)))
                    .ok_or(EvalErrorCode::TypeMismatch),
                RowKind::Null | RowKind::Absent if dialect == EvalDialect::Jq2vl => {
                    Err(EvalErrorCode::TypeMismatch)
                }
                RowKind::Absent if dialect == EvalDialect::Sq => {
                    mark_absent(&mut abs_bm, len, i);
                    Err(EvalErrorCode::AbsentInStrictOp)
                }
                _ => Ok(None),
            }
        };
        match ok_res {
            Ok(Some(b)) => out.push(u8::from(b)),
            Ok(None) => {
                mark_null(&mut val_bm, len, i);
                out.push(0);
            }
            Err(code) => {
                policy.record(i, code)?;
                mark_null(&mut val_bm, len, i);
                out.push(0);
            }
        }
    }
    Ok(ColumnVector::with_validity_and_absent(
        LogicalType::Bool,
        ColumnData::FlatBool(out),
        val_bm,
        abs_bm,
    ))
}
