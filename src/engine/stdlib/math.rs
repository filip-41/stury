//! Cross-platform deterministic `no_std` mathematical kernels powered by `libm`.

use crate::ir::{BuiltinId, EvalDialect, NumMode};
use crate::model::columnar::{ColumnData, ColumnVector, LogicalType, ScalarValue};
use crate::model::value_view::ValueView;

use super::{EvalContext, eval_view_flat_rows, unbox_view, view_req_f64, view_req_i64};
use crate::engine::EngineError;
use crate::engine::filter::{ErrorPolicy, EvalErrorCode};

const MAX_BESSEL_ORDER: f64 = 10_000.0;

#[inline]
fn bounded_bessel(n: f64, x: f64, f: fn(i32, f64) -> f64) -> f64 {
    if !n.is_finite() || n.abs() > MAX_BESSEL_ORDER {
        f64::NAN
    } else {
        f(n as i32, x)
    }
}

#[inline]
fn scaled_f64(x: f64, d: f64, op: fn(f64) -> f64) -> f64 {
    if x.is_nan() || d.is_nan() {
        return f64::NAN;
    }
    if !x.is_finite() {
        return x;
    }
    let f = libm::pow(10.0, libm::trunc(d).clamp(-300.0, 300.0));
    let scaled = x * f;
    if f == 0.0 || !f.is_finite() || !scaled.is_finite() {
        x
    } else {
        op(scaled) / f
    }
}

#[inline]
fn f64_sign(x: f64) -> f64 {
    if x.is_nan() {
        f64::NAN
    } else if x > 0.0 {
        1.0
    } else if x < 0.0 {
        -1.0
    } else {
        0.0
    }
}

#[inline]
fn div_zero<T>(safe: bool) -> Result<Option<T>, EvalErrorCode> {
    if safe {
        Ok(None)
    } else {
        Err(EvalErrorCode::DivisionByZero)
    }
}

#[inline]
pub(super) const fn unary_f64_op(b: BuiltinId) -> Option<fn(f64) -> f64> {
    use BuiltinId as B;
    Some(match b {
        B::Ceil => libm::ceil,
        B::Floor => libm::floor,
        B::Sqrt => libm::sqrt,
        B::Cbrt => libm::cbrt,
        B::Exp => libm::exp,
        B::Exp2 => libm::exp2,
        B::Ln => libm::log,
        B::Log10 => libm::log10,
        B::Log2 => libm::log2,
        B::Sin => libm::sin,
        B::Cos => libm::cos,
        B::Tan => libm::tan,
        B::Asin => libm::asin,
        B::Acos => libm::acos,
        B::Atan => libm::atan,
        B::Sinh => libm::sinh,
        B::Cosh => libm::cosh,
        B::Tanh => libm::tanh,
        B::Erf => libm::erf,
        B::Erfc => libm::erfc,
        B::Lgamma => |x| libm::lgamma_r(x).0,
        B::J0 => libm::j0,
        B::J1 => libm::j1,
        B::Y0 => libm::y0,
        B::Y1 => libm::y1,
        _ => return None,
    })
}

#[inline]
pub(super) const fn binary_f64_op(b: BuiltinId) -> Option<fn(f64, f64) -> f64> {
    use BuiltinId as B;
    Some(match b {
        B::Pow => libm::pow,
        B::Atan2 => libm::atan2,
        B::Hypot => libm::hypot,
        B::Jn => |n, x| bounded_bessel(n, x, libm::jn),
        B::Yn => |n, x| bounded_bessel(n, x, libm::yn),
        _ => return None,
    })
}

pub(super) fn eval_view(
    b: BuiltinId,
    args: &[ValueView<'_>],
    dialect: EvalDialect,
) -> Result<ScalarValue, EvalErrorCode> {
    use BuiltinId as B;
    if let Some(f) = unary_f64_op(b) {
        return Ok(ScalarValue::Float64(f(view_req_f64(args[0])?)));
    }
    if let Some(f) = binary_f64_op(b) {
        return Ok(ScalarValue::Float64(f(
            view_req_f64(args[0])?,
            view_req_f64(args[1])?,
        )));
    }
    Ok(match b {
        B::Pi => ScalarValue::Float64(core::f64::consts::PI),
        B::Abs => match unbox_view(args[0]) {
            ValueView::Int32(n) => {
                ScalarValue::Int32(n.checked_abs().ok_or(EvalErrorCode::Overflow)?)
            }
            ValueView::Int64(n) => {
                ScalarValue::Int64(n.checked_abs().ok_or(EvalErrorCode::Overflow)?)
            }
            ValueView::UInt64(u) => ScalarValue::UInt64(u),
            ValueView::Int128(n) => {
                ScalarValue::Int128(n.get().checked_abs().ok_or(EvalErrorCode::Overflow)?)
            }
            ValueView::Decimal128 {
                value,
                precision,
                scale,
            } => ScalarValue::Decimal128 {
                value: value.get().checked_abs().ok_or(EvalErrorCode::Overflow)?,
                precision,
                scale,
            },
            ValueView::BigInt { limbs, .. } => {
                ValueView::BigInt { neg: false, limbs }.to_owned_scalar()
            }
            v => ScalarValue::Float64(libm::fabs(view_req_f64(v)?)),
        },
        B::Round | B::Trunc => {
            let op: fn(f64) -> f64 = if b == B::Round {
                libm::round
            } else {
                libm::trunc
            };
            let x = view_req_f64(args[0])?;
            ScalarValue::Float64(if args.len() == 2 {
                scaled_f64(x, view_req_f64(args[1])?, op)
            } else {
                op(x)
            })
        }
        B::Sign => match unbox_view(args[0]) {
            ValueView::Int32(n) => ScalarValue::Int64(i64::from(n).signum()),
            ValueView::Int64(n) => ScalarValue::Int64(n.signum()),
            ValueView::UInt64(u) => ScalarValue::Int64(i64::from(u > 0)),
            v => ScalarValue::Float64(f64_sign(view_req_f64(v)?)),
        },
        B::Mod => {
            let safe = dialect.config().num_mode == NumMode::SqSafeDiv;
            let (a, bv) = (unbox_view(args[0]), unbox_view(args[1]));
            if matches!(a, ValueView::Int32(_) | ValueView::Int64(_))
                && matches!(bv, ValueView::Int32(_) | ValueView::Int64(_))
            {
                let (x, y) = (view_req_i64(a)?, view_req_i64(bv)?);
                if y == 0 {
                    div_zero::<i64>(safe)?.map_or(ScalarValue::Null, ScalarValue::Int64)
                } else {
                    ScalarValue::Int64(if x == i64::MIN && y == -1 { 0 } else { x % y })
                }
            } else {
                let (x, y) = (view_req_f64(a)?, view_req_f64(bv)?);
                if y == 0.0 {
                    div_zero::<f64>(safe)?.map_or(ScalarValue::Null, ScalarValue::Float64)
                } else {
                    ScalarValue::Float64(libm::fmod(x, y))
                }
            }
        }
        B::IsNan => ScalarValue::Bool(view_req_f64(args[0])?.is_nan()),
        B::IsInfinite => ScalarValue::Bool(view_req_f64(args[0])?.is_infinite()),
        _ => return Err(EvalErrorCode::TypeMismatch),
    })
}

pub(super) fn eval_unary_f64(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    f: fn(f64) -> f64,
) -> Result<ColumnVector<'static>, EngineError> {
    if ctx.arg_errors.is_empty()
        && args[0].is_fast_all_valid()
        && let ColumnData::FlatF64(xs) = &args[0].data
    {
        return Ok(ColumnVector::new(
            LogicalType::Float64,
            ColumnData::FlatF64(xs.iter().map(|&x| f(x)).collect()),
        ));
    }
    eval_view_flat_rows(
        args,
        ctx,
        policy,
        LogicalType::Float64,
        ColumnData::FlatF64,
        |v| view_req_f64(v[0]).map(f),
    )
}

pub(super) fn eval_binary_f64(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
    f: fn(f64, f64) -> f64,
) -> Result<ColumnVector<'static>, EngineError> {
    if ctx.arg_errors.is_empty()
        && args[0].is_fast_all_valid()
        && args[1].is_fast_all_valid()
        && let (ColumnData::FlatF64(xs), ColumnData::FlatF64(ys)) = (&args[0].data, &args[1].data)
    {
        return Ok(ColumnVector::new(
            LogicalType::Float64,
            ColumnData::FlatF64(xs.iter().zip(ys).map(|(&x, &y)| f(x, y)).collect()),
        ));
    }
    eval_view_flat_rows(
        args,
        ctx,
        policy,
        LogicalType::Float64,
        ColumnData::FlatF64,
        |v| Ok(f(view_req_f64(v[0])?, view_req_f64(v[1])?)),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::stdlib::dispatch_builtin;
    use crate::ir::EvalDialect;

    fn f64_col(vals: &[f64]) -> ColumnVector<'static> {
        ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(vals.to_vec()))
    }

    #[test]
    fn bessel_nan_and_large_order_return_nan() {
        let ctx = EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count: 4,
            arg_errors: &[],
            intervals: &[],
        };
        let n_col = f64_col(&[f64::NAN, f64::INFINITY, 1e9, -20_000.0]);
        let x_col = f64_col(&[1.0, 1e9, 1e9, 1.0]);
        let mut pol = ErrorPolicy::FailFast;
        for b in [BuiltinId::Jn, BuiltinId::Yn] {
            let out = dispatch_builtin(b, &[n_col.clone(), x_col.clone()], &ctx, &mut pol).unwrap();
            let ColumnData::FlatF64(vals) = out.data else {
                panic!("expected FlatF64");
            };
            assert!(
                vals.iter().all(|v| v.is_nan()),
                "expected all NaN: {vals:?}"
            );
        }
    }

    #[test]
    fn round_and_trunc_preserve_large_finite_values() {
        let ctx = EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count: 2,
            arg_errors: &[],
            intervals: &[],
        };
        let x_col = f64_col(&[1e200, -1e200]);
        let d_col = f64_col(&[200.0, 200.0]);
        let mut pol = ErrorPolicy::FailFast;
        for b in [BuiltinId::Round, BuiltinId::Trunc] {
            let out = dispatch_builtin(b, &[x_col.clone(), d_col.clone()], &ctx, &mut pol).unwrap();
            let ColumnData::FlatF64(vals) = out.data else {
                panic!("expected FlatF64");
            };
            assert_eq!(vals, [1e200, -1e200]);
        }
    }
}
