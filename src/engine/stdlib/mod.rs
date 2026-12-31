//! Single shared `no_std + alloc` scalar standard library serving SQL, `jq`, and `sq`
//! via zero-allocation [`ValueView`] leaf kernels and vectorized columnar fast paths.

mod datetime;
mod encoding;
mod math;
/// Shared `no_std + alloc` URL, query-string, logfmt, IP, and CIDR kernels (`std/net`).
pub(crate) mod net;
/// Shared `no_std + alloc` statistical and time-series kernels (`std/stats`).
pub(crate) mod stats;
mod string;

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt::Write as _;

use crate::ir::{
    BuiltinId, ErrorMode, EvalDialect, ExprArena, ExprId, FrameInterval, LogicMode, SortKey,
};
use crate::model::columnar::{
    BufferBackingList, ColumnData, ColumnVector, DecodedSlice, LogicalType, ScalarValue,
    StringView, ValidityBitmap, VariantRef, decode_variant_framed,
};
use crate::model::value_view::ValueView;

use super::EngineError;
#[cfg(test)]
use super::eval_ops::rescale_decimal128_checked;
use super::eval_ops::{cmp_value_views, decimal_to_f64, format_decimal128_str};
use super::filter::{ErrorMask, ErrorPolicy, EvalErrorCode};
use super::row_store::{append_arena_view, flush_arena_chunk};

pub(crate) use datetime::{
    CivilTm, civil_from_days, day_of_year, days_from_civil_i64, days_in_month, epoch_secs_to_tm,
    extract_date_part, extract_date_part_from_parts, format_strftime_tm, parse_iso_date32,
    parse_iso_timestamp_us, parse_strptime_tm, ticks_to_us,
};
pub(crate) use encoding::{
    base32_decode_str, base32_encode_bytes, base58_decode_str, base58_encode_bytes, bytes_to_hex,
    crc32_ieee, format_uuid_bytes, hmac_sha512_bytes, html_escape_str, sha1_bytes, sha512_bytes,
    url_decode_bytes, url_encode_bytes, uuid_v7_string,
};

/// Transient evaluation context passed to every batch built-in kernel.
#[derive(Debug)]
pub(crate) struct EvalContext<'a> {
    /// Active evaluation dialect (`Sql3vl`, `Jq2vl`, `Sq`).
    pub dialect: EvalDialect,
    /// Number of logical rows in the current batch.
    pub row_count: usize,
    /// Per-argument transient error masks captured under [`ErrorPolicy::Capture`].
    pub arg_errors: &'a [ErrorMask],
    /// Optional per-argument [`FrameInterval`] literals for temporal interval arithmetic.
    pub intervals: &'a [Option<FrameInterval>],
}

/// Per-row evaluation error distinguishing capturable [`EvalErrorCode`] from hard OOM.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ViewErr {
    Code(EvalErrorCode),
    Oom,
}

impl From<EvalErrorCode> for ViewErr {
    #[inline(always)]
    fn from(c: EvalErrorCode) -> Self {
        Self::Code(c)
    }
}

impl ViewErr {
    #[inline]
    pub(super) const fn into_engine_error(self) -> EngineError {
        match self {
            Self::Code(c) => c.into_engine_error(),
            Self::Oom => EngineError::OutOfMemory,
        }
    }
}

/// `(min_args, max_args)` arity bounds indexed by `BuiltinId as usize`.
#[rustfmt::skip]
const BUILTIN_ARITY: [(u8, u8); BuiltinId::COUNT] = [
    (1, 1), (1, 1), (1, 1), (1, 1), (1, 255), (1, 1), (1, 2), (1, 2), (1, 2), (2, 3),
    (3, 3), (3, 3), (2, 2), (0, 255), (1, 255), (2, 2), (2, 2), (2, 2), (2, 2), (2, 2),
    (2, 2), (2, 3), (2, 3), (1, 1), (2, 2), (2, 3), (2, 3), (2, 3), (1, 1), (1, 1),
    (1, 2), (1, 2), (1, 1), (1, 1), (2, 2), (1, 1), (1, 1), (1, 1), (1, 1), (1, 1),
    (1, 1), (1, 1), (1, 1), (1, 1), (1, 1), (1, 1), (2, 2), (1, 1), (1, 1), (1, 1),
    (2, 2), (1, 1), (2, 2), (0, 0), (1, 1), (1, 1), (1, 1), (1, 1), (1, 1), (1, 1),
    (1, 1), (2, 2), (1, 1), (1, 1), (2, 2), (1, 1), (1, 1), (2, 2), (2, 2), (2, 2),
    (2, 2), (2, 3), (3, 3), (1, 1), (3, 3), (6, 6), (2, 2), (2, 2), (1, 1), (1, 1),
    (1, 1), (1, 1), (1, 1), (1, 1), (1, 1), (1, 1), (1, 1), (1, 1), (1, 1), (1, 1),
    (2, 2), (2, 2), (1, 1), (1, 255), (1, 255), (0, 255), (2, 2),
    (2, 3), (3, 4), (2, 4), (2, 3), (2, 3), (4, 4),
];

#[inline]
fn check_arity(builtin: BuiltinId, argc: usize) -> Result<(), EngineError> {
    let (min, max) = BUILTIN_ARITY[builtin as usize];
    if argc < min as usize || argc > max as usize {
        Err(EngineError::InvalidPlan("invalid builtin argument count"))
    } else {
        Ok(())
    }
}

#[inline]
fn has_interval_arg(builtin: BuiltinId, argc: usize, intervals: &[Option<FrameInterval>]) -> bool {
    (matches!(builtin, BuiltinId::IntervalAdd | BuiltinId::IntervalSub)
        || (builtin == BuiltinId::DateAdd && argc == 2))
        && intervals.get(1).copied().flatten().is_some()
}

#[inline]
fn eval_strict_view(
    builtin: BuiltinId,
    args: &[ValueView<'_>],
    dialect: EvalDialect,
    intervals: &[Option<FrameInterval>],
) -> Result<ScalarValue, ViewErr> {
    if let Some(v) = string::try_eval_view(builtin, args, dialect)? {
        return Ok(v);
    }
    if let Some(v) = datetime::try_eval_view(builtin, args, intervals)? {
        return Ok(v);
    }
    if let Some(v) = encoding::try_eval_view(builtin, args)? {
        return Ok(v);
    }
    if builtin == BuiltinId::Under {
        return eval_under_view(args);
    }
    Ok(math::eval_view(builtin, args, dialect)?)
}

fn view_req_int_bound(v: ValueView<'_>) -> Result<i128, ViewErr> {
    match unbox_view(v) {
        ValueView::Int32(x) => Ok(i128::from(x)),
        ValueView::Int64(x) => Ok(i128::from(x)),
        ValueView::UInt64(x) => Ok(i128::from(x)),
        ValueView::Int128(x) => Ok(x.get()),
        _ => Err(ViewErr::Code(EvalErrorCode::TypeMismatch)),
    }
}

fn eval_under_view(args: &[ValueView<'_>]) -> Result<ScalarValue, ViewErr> {
    let pre = view_req_int_bound(args[0])?;
    let post = view_req_int_bound(args[1])?;
    let anc_pre = view_req_int_bound(args[2])?;
    let anc_post = view_req_int_bound(args[3])?;
    Ok(ScalarValue::Bool(anc_pre < pre && post < anc_post))
}

/// Evaluates a single-row built-in call directly over borrowed [`ValueView`] arguments with zero
/// [`ColumnVector`] allocation, preserving exact `Sql3vl`/`Jq2vl`/`Sq` null, absent, and error
/// semantics.
pub(crate) fn eval_scalar_builtin_view(
    builtin: BuiltinId,
    args: &[ValueView<'_>],
    dialect: EvalDialect,
    intervals: &[Option<FrameInterval>],
) -> Result<ScalarValue, EngineError> {
    use BuiltinId as B;
    check_arity(builtin, args.len())?;
    match builtin {
        B::Coalesce | B::IfNull => return Ok(fold_views(args, dialect, true, false)),
        B::Greatest | B::Least => {
            return Ok(fold_views(args, dialect, false, builtin == B::Greatest));
        }
        B::NullIf => return Ok(eval_nullif_view(args[0], args[1], dialect)),
        B::TypeOf => return Ok(ScalarValue::Utf8(String::from(typeof_view(args[0])))),
        B::Concat | B::ConcatWs => return string::eval_concat_view(builtin, args),
        _ => {}
    }
    let check_args = if has_interval_arg(builtin, args.len(), intervals) {
        &args[..1]
    } else if builtin == B::TimeBucket && intervals.first().copied().flatten().is_some() {
        &args[1..]
    } else {
        args
    };
    if let Some(early) = check_views_valid(check_args, dialect)? {
        return Ok(early);
    }
    eval_strict_view(builtin, args, dialect, intervals).map_err(ViewErr::into_engine_error)
}

/// Dispatches `builtin` over evaluated `args` using vectorized fast paths for hot string/math
/// kernels and a unified [`ValueView`] batch loop for all remaining builtins.
pub(crate) fn dispatch_builtin(
    builtin: BuiltinId,
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    use BuiltinId as B;
    check_arity(builtin, args.len())?;
    if let Some(f) = math::unary_f64_op(builtin) {
        return math::eval_unary_f64(args, ctx, policy, f);
    }
    if let Some(f) = math::binary_f64_op(builtin) {
        return math::eval_binary_f64(args, ctx, policy, f);
    }
    match builtin {
        B::Coalesce | B::IfNull => eval_variadic_fold(args, ctx, policy, true, false),
        B::Greatest => eval_variadic_fold(args, ctx, policy, false, true),
        B::Least => eval_variadic_fold(args, ctx, policy, false, false),
        B::NullIf => eval_nullif(args, ctx, policy),
        B::TypeOf => eval_typeof(args, ctx, policy),
        B::Pi => Ok(ColumnVector::new(
            LogicalType::Float64,
            ColumnData::Constant {
                value: ScalarValue::Float64(core::f64::consts::PI),
                len: ctx.row_count,
            },
        )),
        B::Round if args.len() == 1 => math::eval_unary_f64(args, ctx, policy, libm::round),
        B::Trunc if args.len() == 1 => math::eval_unary_f64(args, ctx, policy, libm::trunc),
        B::Abs if *args[0].logical_type.unwrap_dict() == LogicalType::Float64 => {
            math::eval_unary_f64(args, ctx, policy, libm::fabs)
        }
        B::StrLen => string::eval_len_mode(args, ctx, policy, false),
        B::OctetLen => string::eval_len_mode(args, ctx, policy, true),
        B::StartsWith => string::eval_str_binary_pred(args, ctx, policy, |s, t| s.starts_with(t)),
        B::EndsWith => string::eval_str_binary_pred(args, ctx, policy, |s, t| s.ends_with(t)),
        B::Contains => string::eval_str_binary_pred(args, ctx, policy, |s, t| s.contains(t)),
        B::StringSplit => string::eval_string_split(args, ctx, policy),
        B::Concat => string::eval_concat_inner(args, ctx, policy, 0),
        B::ConcatWs => string::eval_concat_inner(args, ctx, policy, 1),
        B::ConcatStrict => string::eval_concat_inner(args, ctx, policy, 2),
        B::SimilarTo => string::eval_similar_to(args, ctx, policy),
        B::Search => string::eval_search(args, ctx, policy),
        B::RegexpMatches => string::eval_regexp_matches(args, ctx, policy),
        B::RegexpReplace => string::eval_regexp_replace(args, ctx, policy),
        B::RegexpExtract => string::eval_regexp_extract(args, ctx, policy),
        B::RegexpSplitToArray => string::eval_regexp_split_to_array(args, ctx, policy),
        B::Extract => datetime::eval_extract(args, ctx, policy),
        B::TimeBucket => datetime::eval_time_bucket(args, ctx, policy),
        _ => eval_columnar_from_view(builtin, args, ctx, policy),
    }
}

fn eval_columnar_from_view(
    builtin: BuiltinId,
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    use BuiltinId as B;
    use LogicalType as T;
    let iv_arg = has_interval_arg(builtin, args.len(), ctx.intervals);
    let valid_args = if iv_arg { &args[..1] } else { args };
    let at = |i: usize| args[i].logical_type.unwrap_dict();
    let out_ty = builtin
        .fixed_return_type()
        .unwrap_or_else(|| match builtin {
            B::Abs if matches!(at(0), T::Int32 | T::Int64 | T::UInt64 | T::Decimal { .. }) => {
                at(0).clone()
            }
            B::Sign if is_num_int(at(0)) => T::Int64,
            B::Mod if is_signed_int(at(0)) && is_signed_int(at(1)) => T::Int64,
            B::DateTrunc | B::DateAdd | B::IntervalAdd | B::IntervalSub => {
                let idx = if builtin == B::DateTrunc {
                    1
                } else if builtin == B::DateAdd && args.len() == 3 {
                    2
                } else {
                    0
                };
                if *at(idx) == T::Date32
                    && !(iv_arg && ctx.intervals[1].is_some_and(|iv| iv.nanos != 0))
                {
                    T::Date32
                } else {
                    datetime::TS_US
                }
            }
            _ => T::Float64,
        });
    let eval_row = |v: &[ValueView<'_>]| eval_strict_view(builtin, v, ctx.dialect, ctx.intervals);
    macro_rules! flat_out {
        ($ty:expr, $var:ident, $($pat:pat => $val:expr),+ $(,)?) => {
            eval_view_flat_opt_rows(valid_args, ctx, policy, $ty, ColumnData::$var, |v| {
                #[allow(unreachable_patterns)]
                match eval_row(v)? {
                    ScalarValue::Null => Ok(None),
                    $($pat => Ok(Some($val)),)+
                    _ => Err(ViewErr::Code(EvalErrorCode::TypeMismatch)),
                }
            })
        };
    }
    match out_ty {
        T::Bool => flat_out!(T::Bool, FlatBool, ScalarValue::Bool(b) => u8::from(b)),
        T::Int32 | T::Date32 => flat_out!(
            out_ty, FlatI32,
            ScalarValue::Int32(x) | ScalarValue::Date32(x) => x,
            ScalarValue::Timestamp64 { ticks, unit, .. } => datetime::ticks_to_us(ticks, unit).div_euclid(datetime::MICROS_PER_DAY) as i32,
        ),
        T::Int64 | T::Timestamp64 { .. } => flat_out!(
            out_ty, FlatI64,
            ScalarValue::Int64(x) | ScalarValue::Timestamp64 { ticks: x, .. } => x,
            ScalarValue::Date32(d) => i64::from(d).checked_mul(datetime::MICROS_PER_DAY).ok_or(ViewErr::Code(EvalErrorCode::Overflow))?,
        ),
        T::UInt64 => flat_out!(T::UInt64, FlatU64, ScalarValue::UInt64(x) => x),
        T::Decimal { .. } => flat_out!(
            out_ty, FlatI128,
            ScalarValue::Decimal128 { value, .. } | ScalarValue::Int128(value) => value,
        ),
        T::Float64 => flat_out!(T::Float64, FlatF64, sv => view_req_f64(sv.as_view())?),
        T::Utf8 | T::Binary => {
            eval_view_bytes_rows(valid_args, ctx, policy, out_ty, |v| match eval_row(v)? {
                ScalarValue::Utf8(s) => Ok(Some(s.into_bytes())),
                ScalarValue::Binary(b) => Ok(Some(b)),
                _ => Err(ViewErr::Code(EvalErrorCode::TypeMismatch)),
            })
        }
        _ => Err(EngineError::InvalidPlan("unsupported builtin output type")),
    }
}

#[inline]
const fn is_signed_int(ty: &LogicalType) -> bool {
    matches!(ty, LogicalType::Int32 | LogicalType::Int64)
}

#[inline]
const fn is_num_int(ty: &LogicalType) -> bool {
    matches!(
        ty,
        LogicalType::Int32 | LogicalType::Int64 | LogicalType::UInt64
    )
}

/// Infers the output [`LogicalType`] of a [`BuiltinId`] call from its argument types.
pub(crate) fn infer_builtin_type(
    builtin: BuiltinId,
    arg_types: &[LogicalType],
    arena: &ExprArena,
    arg_ids: &[ExprId],
) -> Result<LogicalType, EngineError> {
    check_arity(builtin, arg_types.len())?;
    Ok(
        if matches!(
            builtin,
            BuiltinId::Coalesce | BuiltinId::IfNull | BuiltinId::Greatest | BuiltinId::Least
        ) {
            common_type(arg_types)
        } else {
            builtin.infer_return_type(arg_types, arena, arg_ids)
        },
    )
}

pub(crate) fn common_type(types: &[LogicalType]) -> LogicalType {
    use LogicalType as T;
    let mut acc: Option<LogicalType> = None;
    for raw in types {
        let ty = raw.unwrap_dict();
        if matches!(ty, T::Null) {
            continue;
        }
        acc = Some(match acc {
            None => ty.clone(),
            Some(prev) if &prev == ty => prev,
            Some(T::Int32) if *ty == T::Int64 => T::Int64,
            Some(T::Int64) if *ty == T::Int32 => T::Int64,
            Some(ref p)
                if (*p == T::Float64 && is_num_int(ty)) || (is_num_int(p) && *ty == T::Float64) =>
            {
                T::Float64
            }
            Some(_) => return T::Variant,
        });
    }
    acc.unwrap_or(T::Null)
}

#[inline]
pub(crate) fn mark_null(bm: &mut Option<ValidityBitmap>, len: usize, row: usize) {
    bm.get_or_insert_with(|| ValidityBitmap::all_valid(len))
        .set_null(row);
}

#[inline]
pub(crate) fn mark_absent(bm: &mut Option<Box<ValidityBitmap>>, len: usize, row: usize) {
    bm.get_or_insert_with(|| Box::new(ValidityBitmap::all_null(len)))
        .set_valid(row);
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum RowState {
    Valid,
    Null,
    Absent,
}

#[inline]
pub(crate) fn row_state(col: &ColumnVector<'_>, row: usize) -> RowState {
    if !col.is_valid(row) {
        return if col.is_absent(row) {
            RowState::Absent
        } else {
            RowState::Null
        };
    }
    match &col.data {
        ColumnData::Dictionary { keys, values } => row_state(values, keys.get(row)),
        _ => RowState::Valid,
    }
}

pub(crate) fn check_args_valid(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    row: usize,
    policy: &mut ErrorPolicy<'_>,
    val_bm: &mut Option<ValidityBitmap>,
    abs_bm: &mut Option<Box<ValidityBitmap>>,
) -> Result<bool, EngineError> {
    let cfg = ctx.dialect.config();
    for (ai, col) in args.iter().enumerate() {
        if let Some(code) = ctx.arg_errors.get(ai).and_then(|m| m.code_at(row)) {
            policy.record(row, code)?;
            mark_null(val_bm, ctx.row_count, row);
            return Ok(false);
        }
        match row_state(col, row) {
            RowState::Valid => {}
            RowState::Null => {
                mark_null(val_bm, ctx.row_count, row);
                return Ok(false);
            }
            RowState::Absent => {
                if cfg.err_mode == ErrorMode::ErrorOnAbsent {
                    policy.record(row, EvalErrorCode::AbsentInStrictOp)?;
                }
                if cfg.logic != LogicMode::Sql3vl {
                    mark_absent(abs_bm, ctx.row_count, row);
                }
                mark_null(val_bm, ctx.row_count, row);
                return Ok(false);
            }
        }
    }
    Ok(true)
}

#[inline]
pub(super) fn col_all_valid(col: &ColumnVector<'_>) -> bool {
    col.is_fast_all_valid()
        && match &col.data {
            ColumnData::Dictionary { values, .. } => col_all_valid(values),
            _ => true,
        }
}

#[inline]
pub(super) fn unbox_view<'a>(v: ValueView<'a>) -> ValueView<'a> {
    match v {
        ValueView::Variant(framed) => decode_variant_framed(framed)
            .and_then(|(m, raw)| VariantRef::decode(m, raw))
            .and_then(VariantRef::as_value_view)
            .unwrap_or(v),
        _ => v,
    }
}

#[inline]
fn check_views_valid(
    args: &[ValueView<'_>],
    dialect: EvalDialect,
) -> Result<Option<ScalarValue>, EngineError> {
    let cfg = dialect.config();
    for &raw in args {
        match unbox_view(raw) {
            ValueView::Null => return Ok(Some(ScalarValue::Null)),
            ValueView::Absent => {
                if cfg.err_mode == ErrorMode::ErrorOnAbsent {
                    return Err(EvalErrorCode::AbsentInStrictOp.into_engine_error());
                }
                return Ok(Some(if cfg.logic != LogicMode::Sql3vl {
                    ScalarValue::Absent
                } else {
                    ScalarValue::Null
                }));
            }
            _ => {}
        }
    }
    Ok(None)
}

#[inline]
pub(crate) fn row_bytes<'a>(col: &'a ColumnVector<'_>, row: usize) -> Option<&'a [u8]> {
    let dec = col.decode();
    dec.row_bytes(row)
        .or_else(|| dec.row_variant_ref(row)?.as_value_view()?.as_bytes())
}

#[inline]
fn f64_to_i64_checked(f: f64) -> Option<i64> {
    // `i64::MAX as f64` rounds up to 2^63 (9_223_372_036_854_775_808.0), so strict `<` excludes it.
    (f.is_finite() && f >= (i64::MIN as f64) && f < 9_223_372_036_854_775_808.0).then_some(f as i64)
}

#[inline]
pub(super) fn view_bytes<'a>(v: ValueView<'a>) -> Option<&'a [u8]> {
    unbox_view(v).as_bytes()
}

#[inline]
pub(super) fn view_str<'a>(v: ValueView<'a>) -> Option<&'a str> {
    core::str::from_utf8(view_bytes(v)?).ok()
}

#[inline]
pub(super) fn view_f64(v: ValueView<'_>) -> Option<f64> {
    match unbox_view(v) {
        ValueView::Float64(f) => Some(f),
        ValueView::Int32(n) => Some(f64::from(n)),
        ValueView::Int64(n) => Some(n as f64),
        ValueView::UInt64(n) => Some(n as f64),
        ValueView::Int128(n) => Some(n.get() as f64),
        ValueView::Decimal128 { value, scale, .. } => Some(decimal_to_f64(value.get(), scale)),
        ValueView::BigInt { neg, limbs } => {
            let mag = limbs.iter().rev().fold(0.0f64, |acc, &w| {
                acc * 18_446_744_073_709_551_616.0 + (w as f64)
            });
            Some(if neg { -mag } else { mag })
        }
        _ => None,
    }
}

#[inline]
pub(super) fn view_i64(v: ValueView<'_>) -> Option<i64> {
    match unbox_view(v) {
        ValueView::Int64(n) | ValueView::Timestamp64 { ticks: n, .. } => Some(n),
        ValueView::Int32(n) | ValueView::Date32(n) => Some(i64::from(n)),
        ValueView::UInt64(u) => i64::try_from(u).ok(),
        ValueView::Int128(n) | ValueView::Decimal128 { value: n, .. } => {
            i64::try_from(n.get()).ok()
        }
        ValueView::Float64(f) => f64_to_i64_checked(f),
        _ => None,
    }
}

#[inline]
pub(super) fn view_req_str<'a>(v: ValueView<'a>) -> Result<&'a str, EvalErrorCode> {
    view_str(v).ok_or(EvalErrorCode::TypeMismatch)
}

#[inline]
pub(super) fn view_req_bytes<'a>(v: ValueView<'a>) -> Result<&'a [u8], EvalErrorCode> {
    view_bytes(v).ok_or(EvalErrorCode::TypeMismatch)
}

#[inline]
pub(super) fn view_req_i64(v: ValueView<'_>) -> Result<i64, EvalErrorCode> {
    view_i64(v).ok_or(EvalErrorCode::TypeMismatch)
}

#[inline]
pub(super) fn view_req_f64(v: ValueView<'_>) -> Result<f64, EvalErrorCode> {
    view_f64(v).ok_or(EvalErrorCode::TypeMismatch)
}

const MAX_STACK_ARGS: usize = 6;
pub(super) const NON_SCALAR_VIEW: ValueView<'static> = ValueView::List(&[]);

pub(super) fn const_utf8_arg<'a>(
    args: &'a [ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    idx: usize,
) -> Option<&'a str> {
    let col = args.get(idx)?;
    if !col.is_fast_all_valid() || ctx.arg_errors.get(idx).is_some_and(|m| m.any_error()) {
        return None;
    }
    match &col.data {
        ColumnData::Constant {
            value: ScalarValue::Utf8(s),
            ..
        } => Some(s.as_str()),
        _ => None,
    }
}

fn drive_view_rows<'a, T>(
    args: &'a [ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    mut on_row: impl FnMut(&[ValueView<'a>]) -> Result<Option<T>, ViewErr>,
    mut on_out: impl FnMut(Option<T>) -> Result<(), EngineError>,
) -> Result<(Option<ValidityBitmap>, Option<Box<ValidityBitmap>>), EngineError> {
    let (len, n) = (ctx.row_count, args.len());
    debug_assert!(n <= MAX_STACK_ARGS);
    let (mut val_bm, mut abs_bm) = (None, None);
    let all_valid = ctx.arg_errors.is_empty() && args.iter().all(col_all_valid);
    let mut decs: [Option<DecodedSlice<'a>>; MAX_STACK_ARGS] = [None; MAX_STACK_ARGS];
    for (slot, col) in decs.iter_mut().zip(args) {
        *slot = Some(col.decode());
    }
    let mut rviews: [ValueView<'a>; MAX_STACK_ARGS] = [ValueView::Null; MAX_STACK_ARGS];
    for row in 0..len {
        if !all_valid && !check_args_valid(args, ctx, row, policy, &mut val_bm, &mut abs_bm)? {
            on_out(None)?;
            continue;
        }
        for i in 0..n {
            rviews[i] = decs[i].unwrap().row_view(row).unwrap_or(NON_SCALAR_VIEW);
        }
        match on_row(&rviews[..n]) {
            Ok(Some(v)) => on_out(Some(v))?,
            Ok(None) => {
                mark_null(&mut val_bm, len, row);
                on_out(None)?;
            }
            Err(ViewErr::Oom) => return Err(EngineError::OutOfMemory),
            Err(ViewErr::Code(code)) => {
                policy.record(row, code)?;
                mark_null(&mut val_bm, len, row);
                on_out(None)?;
            }
        }
    }
    Ok((val_bm, abs_bm))
}

fn eval_view_bytes_rows<'a, B: AsRef<[u8]>>(
    args: &'a [ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    ty: LogicalType,
    f: impl FnMut(&[ValueView<'a>]) -> Result<Option<B>, ViewErr>,
) -> Result<ColumnVector<'static>, EngineError> {
    let (mut views, mut owned, mut buffers) = (
        Vec::with_capacity(ctx.row_count),
        Vec::new(),
        BufferBackingList::Empty,
    );
    let (val_bm, abs_bm) = drive_view_rows(args, ctx, policy, f, |opt| {
        views.push(match opt {
            Some(b) => append_arena_view(b.as_ref(), &mut owned, &mut buffers, None)?,
            None => StringView::EMPTY,
        });
        Ok(())
    })?;
    flush_arena_chunk(&mut owned, &mut buffers, None)?;
    Ok(ColumnVector::with_validity_and_absent(
        ty,
        ColumnData::StringView {
            views,
            buffers: buffers.into_owned(),
        },
        val_bm,
        abs_bm,
    ))
}

pub(super) fn eval_view_utf8_rows<'a, S: AsRef<[u8]>>(
    args: &'a [ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    mut f: impl FnMut(&[ValueView<'a>]) -> Result<S, ViewErr>,
) -> Result<ColumnVector<'static>, EngineError> {
    eval_view_bytes_rows(args, ctx, policy, LogicalType::Utf8, |v| Ok(Some(f(v)?)))
}

pub(super) fn eval_view_flat_opt_rows<'a, T: Default>(
    args: &'a [ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    ty: LogicalType,
    wrap: fn(Vec<T>) -> ColumnData<'static>,
    f: impl FnMut(&[ValueView<'a>]) -> Result<Option<T>, ViewErr>,
) -> Result<ColumnVector<'static>, EngineError> {
    let mut out = Vec::with_capacity(ctx.row_count);
    let (val_bm, abs_bm) = drive_view_rows(args, ctx, policy, f, |opt| {
        out.push(opt.unwrap_or_default());
        Ok(())
    })?;
    Ok(ColumnVector::with_validity_and_absent(
        ty,
        wrap(out),
        val_bm,
        abs_bm,
    ))
}

pub(super) fn eval_view_flat_rows<'a, T: Default>(
    args: &'a [ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    ty: LogicalType,
    wrap: fn(Vec<T>) -> ColumnData<'static>,
    mut f: impl FnMut(&[ValueView<'a>]) -> Result<T, EvalErrorCode>,
) -> Result<ColumnVector<'static>, EngineError> {
    eval_view_flat_opt_rows(args, ctx, policy, ty, wrap, |v| Ok(Some(f(v)?)))
}

pub(super) fn eval_view_bool_rows<'a>(
    args: &'a [ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    mut f: impl FnMut(&[ValueView<'a>]) -> Result<bool, EvalErrorCode>,
) -> Result<ColumnVector<'static>, EngineError> {
    eval_view_flat_rows(
        args,
        ctx,
        policy,
        LogicalType::Bool,
        ColumnData::FlatBool,
        |v| f(v).map(u8::from),
    )
}

/// Converts a slice of owned [`ScalarValue`]s into a dense typed [`ColumnVector<'static>`].
pub(crate) fn scalars_to_column(
    target_ty: LogicalType,
    scalars: &[ScalarValue],
) -> Result<ColumnVector<'static>, EngineError> {
    ColumnVector::try_from_scalars(target_ty, scalars).ok_or(EngineError::OutOfMemory)
}

fn fold_views(
    args: &[ValueView<'_>],
    dialect: EvalDialect,
    short_circuit: bool,
    want_max: bool,
) -> ScalarValue {
    let (key, cmp_mode) = (SortKey::asc(0), dialect.cmp_mode());
    let target = if want_max {
        core::cmp::Ordering::Greater
    } else {
        core::cmp::Ordering::Less
    };
    let mut best: Option<ValueView<'_>> = None;
    for &raw in args {
        let v = unbox_view(raw);
        if v.is_null_or_absent() {
            continue;
        }
        if short_circuit {
            return v.to_owned_scalar();
        }
        best = Some(match best {
            None => v,
            Some(cur) if cmp_value_views(v, cur, &key, cmp_mode) == target => v,
            Some(cur) => cur,
        });
    }
    best.map_or(ScalarValue::Null, ValueView::to_owned_scalar)
}

#[inline]
fn nullif_equal(a: ValueView<'_>, b: ValueView<'_>, dialect: EvalDialect) -> bool {
    let is_nan = |v: ValueView<'_>| matches!(v, ValueView::Float64(f) if f.is_nan());
    !(dialect == EvalDialect::Sql3vl && (is_nan(a) || is_nan(b)))
        && !a.is_null_or_absent()
        && !b.is_null_or_absent()
        && cmp_value_views(a, b, &SortKey::asc(0), dialect.cmp_mode()) == core::cmp::Ordering::Equal
}

#[inline]
fn eval_nullif_view(a: ValueView<'_>, b: ValueView<'_>, dialect: EvalDialect) -> ScalarValue {
    let (a, b) = (unbox_view(a), unbox_view(b));
    if a.is_null_or_absent() || nullif_equal(a, b, dialect) {
        ScalarValue::Null
    } else {
        a.to_owned_scalar()
    }
}

#[inline]
fn typeof_view(v: ValueView<'_>) -> &'static str {
    use ValueView as V;
    match unbox_view(v) {
        V::Null => "NULL",
        V::Absent => "ABSENT",
        V::Bool(_) => "BOOLEAN",
        V::Int32(_) => "INTEGER",
        V::Int64(_) => "BIGINT",
        V::UInt64(_) => "UBIGINT",
        V::Int128(_) => "HUGEINT",
        V::Decimal128 { .. } => "DECIMAL",
        V::Float64(_) => "DOUBLE",
        V::Date32(_) => "DATE",
        V::Timestamp64 { .. } => "TIMESTAMP",
        V::Utf8(_) => "VARCHAR",
        V::Binary(_) => "BLOB",
        V::Variant(_) => "VARIANT",
        V::List(_) => "LIST",
        V::Struct(_) => "STRUCT",
        V::BigInt { .. } => typeof_view(v.to_owned_scalar().as_view()),
    }
}

fn eval_variadic_fold(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    short_circuit: bool,
    want_max: bool,
) -> Result<ColumnVector<'static>, EngineError> {
    let types: Vec<LogicalType> = args.iter().map(|c| c.logical_type.clone()).collect();
    let decs: Vec<DecodedSlice<'_>> = args.iter().map(ColumnVector::decode).collect();
    let (mut out, mut rviews, mut owned) = (
        Vec::with_capacity(ctx.row_count),
        Vec::with_capacity(args.len()),
        Vec::new(),
    );
    for row in 0..ctx.row_count {
        rviews.clear();
        let (mut nested, mut errored) = (false, false);
        for (ai, col) in args.iter().enumerate() {
            if let Some(code) = ctx.arg_errors.get(ai).and_then(|m| m.code_at(row)) {
                policy.record(row, code)?;
                errored = true;
                break;
            }
            if row_state(col, row) != RowState::Valid {
                continue;
            }
            match decs[ai].row_view(row) {
                Some(v) => rviews.push(v),
                None => nested = true,
            }
            if short_circuit {
                break;
            }
        }
        out.push(if errored {
            ScalarValue::Null
        } else if !nested {
            fold_views(&rviews, ctx.dialect, short_circuit, want_max)
        } else {
            owned.clear();
            owned.extend(
                args.iter()
                    .filter(|c| row_state(c, row) == RowState::Valid)
                    .map(|c| c.slice_row_typed_scalar(row)),
            );
            let vs: Vec<_> = owned.iter().map(ScalarValue::as_view).collect();
            fold_views(&vs, ctx.dialect, short_circuit, want_max)
        });
    }
    scalars_to_column(common_type(&types), &out)
}

fn eval_nullif(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let (da, db, mut out) = (
        args[0].decode(),
        args[1].decode(),
        Vec::with_capacity(ctx.row_count),
    );
    for row in 0..ctx.row_count {
        if let Some(code) = (0..2).find_map(|i| ctx.arg_errors.get(i)?.code_at(row)) {
            policy.record(row, code)?;
            out.push(ScalarValue::Null);
            continue;
        }
        if row_state(&args[0], row) != RowState::Valid {
            out.push(ScalarValue::Null);
            continue;
        }
        let vb = if row_state(&args[1], row) == RowState::Valid {
            db.row_view(row)
        } else {
            Some(ValueView::Null)
        };
        out.push(match (da.row_view(row), vb) {
            (Some(va), Some(vb)) => eval_nullif_view(va, vb, ctx.dialect),
            _ => {
                let (a, b) = (
                    args[0].slice_row_typed_scalar(row),
                    args[1].slice_row_typed_scalar(row),
                );
                if nullif_equal(a.as_view(), b.as_view(), ctx.dialect) {
                    ScalarValue::Null
                } else {
                    a
                }
            }
        });
    }
    scalars_to_column(args[0].logical_type.unwrap_dict().clone(), &out)
}

fn eval_typeof(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let (len, dec, mut views, mut val_bm) = (
        ctx.row_count,
        args[0].decode(),
        Vec::with_capacity(ctx.row_count),
        None,
    );
    let nested_label = match args[0].logical_type.unwrap_dict() {
        LogicalType::List(_) => "LIST",
        LogicalType::Struct(_) => "STRUCT",
        _ => "VARIANT",
    };
    for row in 0..len {
        if let Some(code) = ctx.arg_errors.first().and_then(|m| m.code_at(row)) {
            policy.record(row, code)?;
            mark_null(&mut val_bm, len, row);
            views.push(StringView::EMPTY);
            continue;
        }
        let label = match row_state(&args[0], row) {
            RowState::Null => "NULL",
            RowState::Absent => "ABSENT",
            RowState::Valid => dec.row_view(row).map_or(nested_label, typeof_view),
        };
        views.push(StringView::new_inline(label.as_bytes()));
    }
    Ok(ColumnVector::with_validity(
        LogicalType::Utf8,
        ColumnData::StringView {
            views,
            buffers: BufferBackingList::Empty,
        },
        val_bm,
    ))
}

/// Evaluates a single constant-argument built-in call for compile-time constant folding.
#[must_use]
pub(crate) fn fold_const_builtin(
    builtin: BuiltinId,
    args: &[ScalarValue],
    dialect: EvalDialect,
) -> Option<ScalarValue> {
    let mut stack = [ValueView::Null; MAX_STACK_ARGS];
    let val = if args.len() <= MAX_STACK_ARGS {
        for (dst, s) in stack.iter_mut().zip(args.iter()) {
            *dst = s.as_view();
        }
        eval_scalar_builtin_view(builtin, &stack[..args.len()], dialect, &[]).ok()?
    } else {
        let views: Vec<ValueView<'_>> = args.iter().map(ScalarValue::as_view).collect();
        eval_scalar_builtin_view(builtin, &views, dialect, &[]).ok()?
    };
    (!matches!(val, ScalarValue::Float64(f) if f.is_nan())).then_some(val)
}

pub(super) fn push_view_str(out: &mut String, v: ValueView<'_>) {
    use ValueView as V;
    match unbox_view(v) {
        V::Null | V::Absent => {}
        V::Bool(b) => out.push_str(if b { "true" } else { "false" }),
        V::Int32(x) => _ = write!(out, "{x}"),
        V::Int64(x) => _ = write!(out, "{x}"),
        V::UInt64(x) => _ = write!(out, "{x}"),
        V::Int128(x) => _ = write!(out, "{}", x.get()),
        V::Float64(x) => _ = write!(out, "{x}"),
        V::Decimal128 { value, scale, .. } => {
            out.push_str(&format_decimal128_str(value.get(), scale))
        }
        V::BigInt { .. } => push_view_str(out, v.to_owned_scalar().as_view()),
        V::Date32(d) => crate::model::write::format_date32(d, out),
        V::Timestamp64 { ticks, unit, .. } => {
            out.push_str(&datetime::format_iso_timestamp_us(datetime::ticks_to_us(
                ticks, unit,
            )));
        }
        V::Utf8(b) => out.push_str(&String::from_utf8_lossy(b)),
        V::Binary(b) => out.push_str(&encoding::bytes_to_hex(b)),
        V::Variant(b) => _ = write!(out, "<variant:{}B>", b.len()),
        V::List(xs) => {
            out.push('[');
            for (i, x) in xs.iter().enumerate() {
                if i > 0 {
                    out.push_str(", ");
                }
                push_view_str(out, x.as_view());
            }
            out.push(']');
        }
        V::Struct(fs) => {
            out.push('{');
            for (i, (k, fv)) in fs.iter().enumerate() {
                if i > 0 {
                    out.push_str(", ");
                }
                out.push_str(k);
                out.push_str(": ");
                push_view_str(out, fv.as_view());
            }
            out.push('}');
        }
    }
}

pub(crate) fn scalar_to_string(v: &ScalarValue) -> String {
    let mut out = String::new();
    push_view_str(&mut out, v.as_view());
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::columnar::DictKeys;

    fn row_i64(col: &ColumnVector<'_>, row: usize) -> Option<i64> {
        view_i64(col.row_view(row)?)
    }

    #[test]
    fn row_i64_rejects_non_finite_and_handles_dict_f64_u64() {
        let f64_col = ColumnVector::new(
            LogicalType::Float64,
            ColumnData::FlatF64(alloc::vec![
                f64::NAN,
                f64::INFINITY,
                f64::NEG_INFINITY,
                1e30,
                42.0
            ]),
        );
        assert_eq!(row_i64(&f64_col, 0), None);
        assert_eq!(row_i64(&f64_col, 1), None);
        assert_eq!(row_i64(&f64_col, 2), None);
        assert_eq!(row_i64(&f64_col, 3), None);
        assert_eq!(row_i64(&f64_col, 4), Some(42));

        let const_nan = ColumnVector::new(
            LogicalType::Float64,
            ColumnData::Constant {
                value: ScalarValue::Float64(f64::NAN),
                len: 1,
            },
        );
        assert_eq!(row_i64(&const_nan, 0), None);

        let dict_f64 = ColumnVector::new(
            LogicalType::Dict {
                key_bits: 8,
                value_type: Box::new(LogicalType::Float64),
            },
            ColumnData::Dictionary {
                keys: DictKeys::from_u32_vec(alloc::vec![0, 1], 2),
                values: alloc::sync::Arc::new(ColumnVector::new(
                    LogicalType::Float64,
                    ColumnData::FlatF64(alloc::vec![7.0, f64::NAN]),
                )),
            },
        );
        assert_eq!(row_i64(&dict_f64, 0), Some(7));
        assert_eq!(row_i64(&dict_f64, 1), None);

        let dict_u64 = ColumnVector::new(
            LogicalType::Dict {
                key_bits: 8,
                value_type: Box::new(LogicalType::UInt64),
            },
            ColumnData::Dictionary {
                keys: DictKeys::from_u32_vec(alloc::vec![0, 1], 2),
                values: alloc::sync::Arc::new(ColumnVector::new(
                    LogicalType::UInt64,
                    ColumnData::FlatU64(alloc::vec![99, u64::MAX]),
                )),
            },
        );
        assert_eq!(row_i64(&dict_u64, 0), Some(99));
        assert_eq!(row_i64(&dict_u64, 1), None);
    }

    #[test]
    fn rescale_decimal_and_scalar_to_string_edge_cases() {
        assert_eq!(rescale_decimal128_checked(-5, 0, 50), None);
        assert_eq!(rescale_decimal128_checked(0, 0, 50), Some(0));
        assert_eq!(rescale_decimal128_checked(5, 0, 50), None);
        assert_eq!(rescale_decimal128_checked(123, 40, -10), Some(0));
        assert_eq!(format_decimal128_str(0, -2), "0");

        assert_eq!(
            scalar_to_string(&ScalarValue::Decimal128 {
                value: 5,
                precision: 10,
                scale: -2,
            }),
            "500"
        );
        assert_eq!(
            scalar_to_string(&ScalarValue::Decimal128 {
                value: -5,
                precision: 10,
                scale: -2,
            }),
            "-500"
        );
        assert_eq!(
            scalar_to_string(&ScalarValue::Decimal128 {
                value: 123,
                precision: 38,
                scale: 40,
            }),
            "0.0000000000000000000000000000000000000123"
        );
    }

    fn assert_scalar_matches_col(
        builtin: BuiltinId,
        args: &[ScalarValue],
        dialect: EvalDialect,
        intervals: &[Option<FrameInterval>],
    ) {
        let views: Vec<ValueView<'_>> = args.iter().map(ScalarValue::as_view).collect();
        let scalar_res = eval_scalar_builtin_view(builtin, &views, dialect, intervals);

        let cols: Vec<ColumnVector<'static>> = args
            .iter()
            .map(|s| crate::engine::filter::const_col_for_scalar(s.clone(), 1))
            .collect();
        let ctx = EvalContext {
            dialect,
            row_count: 1,
            arg_errors: &[],
            intervals,
        };
        let mut pol = ErrorPolicy::FailFast;
        let col_res = dispatch_builtin(builtin, &cols, &ctx, &mut pol).map(|c| {
            if c.is_absent(0) {
                ScalarValue::Absent
            } else if !c.is_valid(0) {
                ScalarValue::Null
            } else {
                c.slice_row_typed_scalar(0)
            }
        });
        match (scalar_res, col_res) {
            (Ok(ScalarValue::Float64(a)), Ok(ScalarValue::Float64(b)))
                if a.is_nan() && b.is_nan() => {}
            (Ok(a), Ok(b)) => assert_eq!(
                a, b,
                "mismatch for {builtin:?} ({dialect:?}) on {args:?}: scalar={a:?} col={b:?}"
            ),
            (Err(a), Err(b)) => assert_eq!(
                alloc::format!("{a}"),
                alloc::format!("{b}"),
                "error mismatch for {builtin:?} ({dialect:?}) on {args:?}"
            ),
            (s, c) => panic!(
                "result mismatch for {builtin:?} ({dialect:?}) on {args:?}: scalar={s:?} col={c:?}"
            ),
        }
    }

    #[test]
    fn eval_scalar_builtin_view_matches_columnar_string_and_math() {
        use BuiltinId as B;
        use ScalarValue as S;
        let s = |x: &str| S::Utf8(String::from(x));

        let string_cases: &[(BuiltinId, &[ScalarValue])] = &[
            (B::StrLen, &[s("héllo🦀")]),
            (B::StrLen, &[S::Binary(alloc::vec![0xff, 0x00, 0x01])]),
            (B::OctetLen, &[s("héllo🦀")]),
            (B::Lower, &[s("ÜBER Rust")]),
            (B::Upper, &[s("über rust")]),
            (B::Reverse, &[s("a🦀b")]),
            (B::Trim, &[s("  hi  ")]),
            (B::Trim, &[s("xxhixx"), s("x")]),
            (B::LTrim, &[s("xxhi"), s("x")]),
            (B::RTrim, &[s("hixx"), s("x")]),
            (B::Substr, &[s("abcdef"), S::Int64(2), S::Int64(3)]),
            (B::Substr, &[s("abcdef"), S::Int64(-3)]),
            (B::Replace, &[s("foo-bar-foo"), s("foo"), s("baz")]),
            (B::SplitPart, &[s("a,b,c"), s(","), S::Int64(2)]),
            (B::SplitPart, &[s("a,b,c"), s(","), S::Int64(-1)]),
            (B::StringSplit, &[s("a,b,c"), s(",")]),
            (B::StringSplit, &[s("aé"), s("")]),
            (B::Concat, &[s("a"), S::Null, S::Int64(42), S::Absent]),
            (B::ConcatWs, &[s("-"), s("a"), S::Null, S::Int64(7)]),
            (B::ConcatWs, &[S::Null, s("a"), s("b")]),
            (B::ConcatStrict, &[s("a"), S::Int64(1)]),
            (B::Instr, &[s("héllo world"), s("world")]),
            (B::StartsWith, &[s("https://stury.dev"), s("https://")]),
            (B::EndsWith, &[s("report.parquet"), s(".parquet")]),
            (B::Contains, &[s("vectorized"), s("tor")]),
            (B::Left, &[s("abcdef"), S::Int64(3)]),
            (B::Right, &[s("abcdef"), S::Int64(-2)]),
            (B::LPad, &[s("42"), S::Int64(5), s("0")]),
            (B::RPad, &[s("hi"), S::Int64(5)]),
            (B::Repeat, &[s("ab"), S::Int64(3)]),
            (B::Like, &[s("foo_bar"), s("foo\\_b%"), s("\\")]),
            (B::ILike, &[s("Hello"), s("h%O")]),
            (B::SimilarTo, &[s("abbb"), s("ab+")]),
            (B::Search, &[s("Rust 2026 fast"), s("FAST rust")]),
        ];
        for &(b, args) in string_cases {
            for d in [EvalDialect::Sql3vl, EvalDialect::Jq2vl, EvalDialect::Sq] {
                assert_scalar_matches_col(b, args, d, &[]);
            }
        }

        let math_cases: &[(BuiltinId, &[ScalarValue])] = &[
            (B::Abs, &[S::Int32(-7)]),
            (B::Abs, &[S::Int64(-99)]),
            (B::Abs, &[S::Int64(i64::MIN)]),
            (B::Abs, &[S::UInt64(42)]),
            (
                B::Abs,
                &[S::Decimal128 {
                    value: -125,
                    precision: 10,
                    scale: 2,
                }],
            ),
            (B::Abs, &[S::Float64(-3.5)]),
            (B::Ceil, &[S::Float64(1.2)]),
            (B::Floor, &[S::Float64(1.8)]),
            (B::Round, &[S::Float64(core::f64::consts::PI)]),
            (B::Round, &[S::Float64(core::f64::consts::PI), S::Int64(2)]),
            (B::Trunc, &[S::Float64(-3.987), S::Int64(1)]),
            (B::Sqrt, &[S::Int64(16)]),
            (B::Cbrt, &[S::Float64(27.0)]),
            (B::Pow, &[S::Int64(2), S::Int64(10)]),
            (B::Exp, &[S::Float64(1.0)]),
            (B::Exp2, &[S::Float64(3.0)]),
            (B::Ln, &[S::Float64(core::f64::consts::E)]),
            (B::Log10, &[S::Float64(1000.0)]),
            (B::Log2, &[S::Float64(8.0)]),
            (B::Sin, &[S::Float64(0.5)]),
            (B::Cos, &[S::Float64(0.5)]),
            (B::Tan, &[S::Float64(0.5)]),
            (B::Asin, &[S::Float64(0.5)]),
            (B::Acos, &[S::Float64(0.5)]),
            (B::Atan, &[S::Float64(1.0)]),
            (B::Atan2, &[S::Float64(1.0), S::Float64(1.0)]),
            (B::Sinh, &[S::Float64(0.5)]),
            (B::Cosh, &[S::Float64(0.5)]),
            (B::Tanh, &[S::Float64(0.5)]),
            (B::Hypot, &[S::Float64(3.0), S::Float64(4.0)]),
            (B::Sign, &[S::Int64(-5)]),
            (B::Sign, &[S::UInt64(5)]),
            (B::Sign, &[S::Float64(-0.0)]),
            (B::Mod, &[S::Int64(17), S::Int64(5)]),
            (B::Mod, &[S::Int64(17), S::Int64(0)]),
            (B::Mod, &[S::Float64(5.5), S::Float64(2.0)]),
            (B::Mod, &[S::Float64(5.5), S::Float64(0.0)]),
            (B::Pi, &[]),
            (B::IsNan, &[S::Float64(f64::NAN)]),
            (B::IsInfinite, &[S::Float64(f64::INFINITY)]),
            (B::Erf, &[S::Float64(0.5)]),
            (B::Erfc, &[S::Float64(0.5)]),
            (B::Lgamma, &[S::Float64(5.0)]),
            (B::J0, &[S::Float64(1.0)]),
            (B::J1, &[S::Float64(1.0)]),
            (B::Jn, &[S::Int64(2), S::Float64(1.5)]),
            (B::Y0, &[S::Float64(1.0)]),
            (B::Y1, &[S::Float64(1.0)]),
            (B::Yn, &[S::Int64(2), S::Float64(1.5)]),
        ];
        for &(b, args) in math_cases {
            for d in [EvalDialect::Sql3vl, EvalDialect::Jq2vl, EvalDialect::Sq] {
                assert_scalar_matches_col(b, args, d, &[]);
            }
        }
    }

    #[test]
    fn eval_scalar_builtin_view_matches_columnar_datetime_encoding_general_and_net() {
        use BuiltinId as B;
        use ScalarValue as S;
        let s = |x: &str| S::Utf8(String::from(x));
        let d0 = S::Date32(19_723); // 2024-01-01
        let ts0 = S::Timestamp64 {
            ticks: 1_704_110_400_000_000, // 2024-01-01 12:00:00 UTC
            tz_id: 0,
            unit: crate::model::columnar::TimeUnit::Microsecond,
        };

        type BuiltinTestCase<'a> = (BuiltinId, &'a [ScalarValue], &'a [Option<FrameInterval>]);
        let cases: &[BuiltinTestCase<'_>] = &[
            // Date / time
            (B::ParseDate, &[s("2024-02-29")], &[]),
            (B::ParseTimestamp, &[s("2024-02-29T12:34:56.125Z")], &[]),
            (B::Strftime, &[ts0.clone(), s("%Y-%m-%d %H:%M:%S")], &[]),
            (
                B::Strptime,
                &[s("2024/03/15 08:30"), s("%Y/%m/%d %H:%M")],
                &[],
            ),
            (B::Extract, &[s("year"), ts0.clone()], &[]),
            (B::Extract, &[s("epoch"), ts0.clone()], &[]),
            (B::DateTrunc, &[s("month"), d0.clone()], &[]),
            (B::DateTrunc, &[s("hour"), ts0.clone()], &[]),
            (B::DateAdd, &[s("day"), S::Int64(10), d0.clone()], &[]),
            (B::DateAdd, &[s("hour"), S::Int64(3), ts0.clone()], &[]),
            (B::DateDiff, &[s("day"), d0.clone(), S::Date32(19_733)], &[]),
            (B::ToTimestamp, &[S::Float64(1_704_110_400.5)], &[]),
            (
                B::MakeDate,
                &[S::Int64(2024), S::Int64(2), S::Int64(29)],
                &[],
            ),
            (
                B::MakeTimestamp,
                &[
                    S::Int64(2024),
                    S::Int64(1),
                    S::Int64(2),
                    S::Int64(3),
                    S::Int64(4),
                    S::Float64(5.25),
                ],
                &[],
            ),
            (
                B::IntervalAdd,
                &[d0.clone(), S::Null],
                &[None, Some(FrameInterval::new(1, 2, 0))],
            ),
            (
                B::IntervalSub,
                &[d0.clone(), S::Null],
                &[None, Some(FrameInterval::new(0, 1, 1_000_000_000))],
            ),
            (
                B::TimeBucket,
                &[S::Null, ts0.clone()],
                &[Some(FrameInterval::from_nanos(300_000_000_000)), None],
            ),
            (B::TimeBucket, &[s("1 h"), d0.clone()], &[]),
            (B::TimeBucket, &[s("0 hours 1 day"), d0.clone()], &[]),
            (B::TimeBucket, &[s("1 day"), d0.clone(), ts0.clone()], &[]),
            // Encoding & crypto
            (B::ToHex, &[s("stury")], &[]),
            (B::ToHex, &[S::Int64(255)], &[]),
            (B::FromHex, &[s("7374757279")], &[]),
            (B::FromHex, &[s("zz")], &[]),
            (B::Base64Encode, &[s("hello world")], &[]),
            (B::Base64Decode, &[s("aGVsbG8gd29ybGQ=")], &[]),
            (
                B::Base64UrlEncode,
                &[S::Binary(alloc::vec![0xfb, 0xff, 0xfe])],
                &[],
            ),
            (B::Base64UrlDecode, &[s("-__-")], &[]),
            (B::UrlEncode, &[s("a b+c/d?e=1")], &[]),
            (B::UrlDecode, &[s("a%20b%2Bc")], &[]),
            (B::HtmlEscape, &[s("<a href='x'>&\"")], &[]),
            (B::Sha256, &[s("abc")], &[]),
            (B::Md5, &[s("abc")], &[]),
            (B::Fnv1a64, &[s("abc")], &[]),
            // General / semi-structured / JSON-like Variant & containers
            (B::Coalesce, &[S::Null, S::Absent, s("ok"), s("later")], &[]),
            (B::IfNull, &[S::Null, S::Int64(9)], &[]),
            (B::NullIf, &[S::Int64(5), S::Int64(5)], &[]),
            (B::NullIf, &[S::Int64(5), S::Int64(6)], &[]),
            (
                B::NullIf,
                &[S::Float64(f64::NAN), S::Float64(f64::NAN)],
                &[],
            ),
            (B::TypeOf, &[S::Null], &[]),
            (B::TypeOf, &[S::Absent], &[]),
            (B::TypeOf, &[s("hi")], &[]),
            (B::TypeOf, &[S::List(alloc::vec![S::Int64(1)])], &[]),
            (
                B::Greatest,
                &[S::Int64(3), S::Null, S::Int64(9), S::Int64(1)],
                &[],
            ),
            (
                B::Least,
                &[S::Int64(3), S::Null, S::Int64(9), S::Int64(1)],
                &[],
            ),
            // Strict null/absent propagation across all dialects
            (B::Lower, &[S::Null], &[]),
            (B::Lower, &[S::Absent], &[]),
            (B::Sha256, &[S::Absent], &[]),
            (B::ParseDate, &[S::Absent], &[]),
        ];
        for &(b, args, ivs) in cases {
            for d in [EvalDialect::Sql3vl, EvalDialect::Jq2vl, EvalDialect::Sq] {
                assert_scalar_matches_col(b, args, d, ivs);
            }
        }

        // Verify pure net & stats leaf kernels remain intact.
        let url = net::parse_url("https://user@example.com:8443/v1?a=1#frag").unwrap();
        assert_eq!(url.host.as_deref(), Some("example.com"));
        assert_eq!(url.port, Some(8443));
        assert_eq!(net::ip_in_cidr("10.1.2.3", "10.0.0.0/8"), Ok(true));
        assert_eq!(stats::median(&[1.0, 5.0, 3.0]), Some(3.0));
    }

    #[test]
    fn under_unboxes_variant_integers() {
        let vc = crate::model::columnar::variant_column_from_scalars(&[
            ScalarValue::Int64(5),
            ScalarValue::Int64(6),
            ScalarValue::Int64(1),
            ScalarValue::Int64(8),
        ]);
        let framed: Vec<Vec<u8>> = (0..4)
            .map(|i| {
                let meta = vc.meta_for_row(i);
                let raw = vc.raw_value(i);
                let mut buf = Vec::with_capacity(4 + meta.len() + raw.len());
                buf.extend_from_slice(&(meta.len() as u32).to_le_bytes());
                buf.extend_from_slice(meta);
                buf.extend_from_slice(raw);
                buf
            })
            .collect();
        let args = [
            ValueView::Variant(&framed[0]),
            ValueView::Variant(&framed[1]),
            ValueView::Variant(&framed[2]),
            ValueView::Variant(&framed[3]),
        ];
        let res =
            eval_scalar_builtin_view(BuiltinId::Under, &args, EvalDialect::Sql3vl, &[]).unwrap();
        assert_eq!(res, ScalarValue::Bool(true));

        let bad_args = [
            ValueView::Variant(&framed[2]),
            ValueView::Variant(&framed[3]),
            ValueView::Variant(&framed[0]),
            ValueView::Variant(&framed[1]),
        ];
        let res_false =
            eval_scalar_builtin_view(BuiltinId::Under, &bad_args, EvalDialect::Sql3vl, &[])
                .unwrap();
        assert_eq!(res_false, ScalarValue::Bool(false));
    }
}
