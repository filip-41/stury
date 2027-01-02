//! Canonical decimal scaling and `f64` conversion primitives (`no_std`).

#![forbid(unsafe_code)]
#![deny(missing_docs)]

/// Exact integer powers of 10 from `10^0` through `10^38` (the ceiling of `i128::MAX`).
pub(crate) const POW10_I128: [i128; 39] = {
    let mut table = [1i128; 39];
    let mut i = 1;
    while i < 39 {
        table[i] = table[i - 1] * 10;
        i += 1;
    }
    table
};

/// Exact IEEE-754 `f64` powers of 10 from `10^0` through `10^22` (`5^22 < 2^53 < 5^23`).
pub(crate) static POW10_F64_EXACT: [f64; 23] = [
    1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16,
    1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
];

/// Returns `10^exp` if `exp <= 38`, or `None` if it overflows signed `i128`.
#[inline]
#[must_use]
pub(crate) const fn pow10_i128(exp: u32) -> Option<i128> {
    if exp < POW10_I128.len() as u32 {
        Some(POW10_I128[exp as usize])
    } else {
        None
    }
}

/// Returns `true` iff `val` fits strictly within a signed decimal of `prec` (`1..=38`) digits.
#[allow(dead_code)]
#[inline]
#[must_use]
pub(crate) const fn fits_decimal_precision(val: i128, prec: u8) -> bool {
    let limit = POW10_I128[if prec < 38 { prec as usize } else { 38 }];
    val > -limit && val < limit
}

/// Rescales `val * 10^(-src_scale)` to `dst_scale`, truncating toward zero when reducing scale.
///
/// Upscaling past `10^38` returns `None` (unless `val == 0`); downscaling past `10^38` returns
/// `Some(0)`.
#[inline]
#[must_use]
pub(crate) fn rescale_decimal128_checked(val: i128, src_scale: i8, dst_scale: i8) -> Option<i128> {
    let diff = i32::from(dst_scale) - i32::from(src_scale);
    if diff == 0 || val == 0 {
        Some(val)
    } else if diff > 0 {
        pow10_i128(diff as u32).and_then(|f| val.checked_mul(f))
    } else {
        Some(pow10_i128((-diff) as u32).map_or(0, |f| val / f))
    }
}

/// Rescales `val * 10^(-src_scale)` to `dst_scale`, rounding half away from zero when reducing
/// scale. Returns `None` on signed `i128` overflow.
#[inline]
#[must_use]
pub(crate) fn rescale_decimal128_round_half_away(
    val: i128,
    src_scale: i8,
    dst_scale: i8,
) -> Option<i128> {
    let diff = i32::from(dst_scale) - i32::from(src_scale);
    if diff == 0 || val == 0 {
        Some(val)
    } else if diff > 0 {
        pow10_i128(diff as u32).and_then(|f| val.checked_mul(f))
    } else if let Some(factor) = pow10_i128((-diff) as u32) {
        let (q, r) = (val / factor, val % factor);
        if r.unsigned_abs().saturating_mul(2) >= factor as u128 {
            q.checked_add(if val >= 0 { 1 } else { -1 })
        } else {
            Some(q)
        }
    } else {
        Some(0)
    }
}

/// Rescales `val * 10^(-src_scale)` to `dst_scale`, saturating to `i128::MIN` / `i128::MAX` on
/// upscale overflow and truncating toward zero on downscale.
#[inline]
#[must_use]
pub(crate) fn rescale_decimal128_sat(val: i128, src_scale: i8, dst_scale: i8) -> i128 {
    let sat = if val < 0 { i128::MIN } else { i128::MAX };
    rescale_decimal128_checked(val, src_scale, dst_scale).unwrap_or(sat)
}

/// Converts a scaled 128-bit decimal (`unscaled * 10^-scale`) to `f64`.
#[inline]
#[must_use]
pub(crate) fn decimal_to_f64(unscaled: i128, scale: i8) -> f64 {
    decimal_to_f64_wide(unscaled, i32::from(scale))
}

/// Converts a scaled 128-bit decimal with arbitrary `i32` scale to `f64`.
///
/// Uses a single exact hardware multiply/divide when `|scale| <= 22`,
/// and steps exponents in chunks of `<= 300` on the slow path so `|scale| > 308` avoids premature
/// `10^scale` overflow/underflow to `NaN`/`0.0`.
#[inline]
#[must_use]
pub(crate) fn decimal_to_f64_wide(unscaled: i128, scale: i32) -> f64 {
    if unscaled == 0 {
        return 0.0;
    }
    if scale == 0 {
        return unscaled as f64;
    }
    let abs_scale = scale.unsigned_abs();
    if abs_scale <= 22 {
        let p = POW10_F64_EXACT[abs_scale as usize];
        return if scale > 0 {
            (unscaled as f64) / p
        } else {
            (unscaled as f64) * p
        };
    }
    scale_f64_pow10_slow(unscaled as f64, scale > 0, abs_scale)
}

/// Scales an IEEE-754 `f64` value by `10^exp`, using exact `10^0..=10^22` table entries on the
/// fast path and chunking exponents by `<= 300` on the slow path.
#[inline]
#[must_use]
pub(crate) fn scale_f64_pow10(v: f64, exp: i32) -> f64 {
    if v == 0.0 || exp == 0 || !v.is_finite() {
        return v;
    }
    let abs_exp = exp.unsigned_abs();
    if abs_exp <= 22 {
        let p = POW10_F64_EXACT[abs_exp as usize];
        return if exp > 0 { v * p } else { v / p };
    }
    scale_f64_pow10_slow(v, exp < 0, abs_exp)
}

#[cold]
#[inline(never)]
fn scale_f64_pow10_slow(mut val: f64, neg_exp: bool, mut rem: u32) -> f64 {
    while rem > 0 {
        let mut step = rem.min(300);
        let (mut factor, mut base) = (1.0f64, 10.0f64);
        while step > 0 {
            if (step & 1) != 0 {
                factor *= base;
            }
            base *= base;
            step >>= 1;
        }
        if neg_exp {
            val /= factor;
            if val == 0.0 {
                return val;
            }
        } else {
            val *= factor;
            if !val.is_finite() {
                return val;
            }
        }
        rem -= rem.min(300);
    }
    val
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pow10_table_and_bounds() {
        assert_eq!(pow10_i128(0), Some(1));
        assert_eq!(pow10_i128(38), Some(10i128.pow(38)));
        assert_eq!(pow10_i128(39), None);
        assert_eq!(pow10_i128(u32::MAX), None);
        for e in 0..=38 {
            assert_eq!(pow10_i128(e), Some(10i128.pow(e)));
        }
    }

    #[test]
    fn wide_fast_path_matches_slow_path_above_2p53() {
        let samples = [
            (1i128 << 53) + 1,
            -((1i128 << 53) + 1),
            (1i128 << 60) + 123_456_789,
            -((1i128 << 60) + 123_456_789),
            i128::MAX,
            i128::MIN,
        ];
        for u in samples {
            for scale in -22..=22 {
                if scale == 0 {
                    continue;
                }
                let fast = decimal_to_f64_wide(u, scale);
                let slow = scale_f64_pow10_slow(u as f64, scale > 0, scale.unsigned_abs());
                assert_eq!(
                    fast.to_bits(),
                    slow.to_bits(),
                    "bit mismatch for unscaled={u}, scale={scale}: fast={fast} slow={slow}"
                );
            }
        }
    }

    #[test]
    fn rescale_edge_cases_and_overflow() {
        assert_eq!(rescale_decimal128_checked(0, 0, 50), Some(0));
        assert_eq!(rescale_decimal128_checked(5, 0, 50), None);
        assert_eq!(rescale_decimal128_checked(-5, 0, 50), None);
        assert_eq!(rescale_decimal128_checked(123, 40, -10), Some(0));
        assert_eq!(rescale_decimal128_checked(12345, 3, 1), Some(123));
        assert_eq!(rescale_decimal128_checked(-12345, 3, 1), Some(-123));
        assert_eq!(rescale_decimal128_round_half_away(125, 2, 1), Some(13));
        assert_eq!(rescale_decimal128_round_half_away(-125, 2, 1), Some(-13));
        assert_eq!(rescale_decimal128_round_half_away(124, 2, 1), Some(12));
        assert_eq!(rescale_decimal128_sat(5, 0, 50), i128::MAX);
        assert_eq!(rescale_decimal128_sat(-5, 0, 50), i128::MIN);
        assert_eq!(rescale_decimal128_checked(i128::MAX, 0, 1), None);
        assert_eq!(rescale_decimal128_checked(i128::MIN, 0, 1), None);
        assert_eq!(rescale_decimal128_round_half_away(i128::MAX, 0, 1), None);
        assert_eq!(rescale_decimal128_round_half_away(i128::MIN, 0, 1), None);
    }

    #[test]
    fn decimal_to_f64_exact_and_wide_scales() {
        const TWO_53: i128 = 1i128 << 53;
        assert_eq!(decimal_to_f64_wide(0, 400), 0.0);
        assert_eq!(decimal_to_f64_wide(0, -400), 0.0);
        assert_eq!(decimal_to_f64(TWO_53, 0), TWO_53 as f64);
        assert_eq!(decimal_to_f64(-TWO_53, 0), (-TWO_53) as f64);
        assert_eq!(decimal_to_f64(TWO_53, 22), (TWO_53 as f64) / 1e22);
        assert_eq!(decimal_to_f64(TWO_53 + 1, 0), (TWO_53 + 1) as f64);
        assert_eq!(decimal_to_f64(i128::MAX, 0), i128::MAX as f64);
        assert_eq!(decimal_to_f64(i128::MIN, 0), i128::MIN as f64);
        assert_eq!(decimal_to_f64(12345, 2), 123.45);
        assert_eq!(decimal_to_f64(-12345, -2), -1_234_500.0);

        let tiny = decimal_to_f64_wide(1_000_000_000_000_000_000_000_000_000_000i128, 320);
        assert!(tiny > 0.0 && tiny < 1e-280);
        assert_eq!(decimal_to_f64_wide(1, 400), 0.0);
        assert_eq!(decimal_to_f64_wide(1, -400), f64::INFINITY);
        assert_eq!(decimal_to_f64_wide(-1, -400), f64::NEG_INFINITY);

        for scale in -10..=45 {
            let v = decimal_to_f64(123456, scale);
            assert!(v.is_finite(), "scale {scale} produced non-finite {v}");
        }
    }

    #[test]
    fn scale_f64_extreme_exponents_non_finite_and_signed_zero() {
        assert_eq!(scale_f64_pow10(f64::INFINITY, i32::MAX), f64::INFINITY);
        assert_eq!(scale_f64_pow10(f64::INFINITY, i32::MIN), f64::INFINITY);
        assert_eq!(
            scale_f64_pow10(f64::NEG_INFINITY, i32::MAX),
            f64::NEG_INFINITY
        );
        assert!(scale_f64_pow10(f64::NAN, 10_000).is_nan());
        assert!(scale_f64_pow10(f64::NAN, i32::MIN).is_nan());

        assert_eq!(decimal_to_f64_wide(1, i32::MIN), f64::INFINITY);
        assert_eq!(decimal_to_f64_wide(-1, i32::MIN), f64::NEG_INFINITY);
        assert_eq!(decimal_to_f64_wide(1, i32::MAX), 0.0);
        assert!(decimal_to_f64_wide(1, i32::MAX).is_sign_positive());
        let neg_under_dec = decimal_to_f64_wide(-1, i32::MAX);
        assert_eq!(neg_under_dec, 0.0);
        assert!(neg_under_dec.is_sign_negative());

        let neg_zero = scale_f64_pow10(-0.0, 500);
        assert_eq!(neg_zero, 0.0);
        assert!(neg_zero.is_sign_negative());

        let neg_under = scale_f64_pow10(-1e-305, -300);
        assert_eq!(neg_under, 0.0);
        assert!(neg_under.is_sign_negative());
    }
}
