package jq_tests

import "base:intrinsics"
import "core:math"
import "core:testing"
import "stury:lang/jq"
import "stury:testkit"

// The libm functions the engine computes itself: exact where the operation is,
// within a few ulps against known values where it is an approximation.

@(private = "file")
near :: proc(t: ^testing.T, got, want: f64, ulps := 4.0, loc := #caller_location) {
	if math.is_nan(want) {
		testing.expectf(t, math.is_nan(got), "got %v, want NaN", got, loc = loc)
		return
	}
	tolerance := ulps * abs(want) * 2.220446049250313e-16
	testing.expectf(t, abs(got - want) <= tolerance, "got %v, want %v", got, want, loc = loc)
}

@(test)
fma_rounds_once :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, intrinsics.fused_mul_add(f64(2), 3, 4), 10)
	testing.expect_value(t, intrinsics.fused_mul_add(f64(0.1), 10, -1), 5.551115123125783e-17)
	testing.expect_value(t, intrinsics.fused_mul_add(f64(0.1), 0.1, -0.01), 9.020562075079397e-19)
	testing.expect_value(t, intrinsics.fused_mul_add(f64(1e154), 1e154, -1e308), 6.2916027746676e+291)
	testing.expect_value(t, intrinsics.fused_mul_add(f64(1e-320), 1e-320, 1e-320), 1e-320)
	testing.expect_value(t, intrinsics.fused_mul_add(f64(3), 5, -15), 0)
	testing.expect(t, math.is_nan(intrinsics.fused_mul_add(math.inf_f64(1), 0, 1)))
	testing.expect(t, math.is_nan(intrinsics.fused_mul_add(f64(1), 1, math.nan_f64())))
	testing.expect_value(t, intrinsics.fused_mul_add(f64(1e308), 10, -1e308), math.inf_f64(1))
}

@(test)
exponentials_follow_the_reference_algorithms :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, jq.math_exp2(10), 1024)
	testing.expect_value(t, jq.math_exp2(-1), 0.5)
	testing.expect_value(t, jq.math_exp2(1023), 8.98846567431158e+307)
	testing.expect_value(t, jq.math_exp2(0.5), 1.4142135623730951)
	testing.expect_value(t, jq.math_exp2(-1074), 5e-324)
	testing.expect_value(t, jq.math_exp2(-1075), 0)
	testing.expect_value(t, jq.math_exp2(1024), math.inf_f64(1))
	testing.expect_value(t, jq.math_exp2(math.inf_f64(-1)), 0)
	testing.expect_value(t, jq.math_expm1(0), 0)
	testing.expect_value(t, jq.math_expm1(1e-10), 1.00000000005e-10)
	testing.expect_value(t, jq.math_expm1(-1e-300), -1e-300)
	testing.expect_value(t, jq.math_expm1(-50), -1)
	testing.expect_value(t, jq.math_expm1(710), math.inf_f64(1))
	near(t, jq.math_expm1(1), 1.718281828459045, 2)
	near(t, jq.math_expm1(0.5), 0.6487212707001282, 2)
	near(t, jq.math_expm1(-0.5), -0.3934693402873666, 2)
	near(t, jq.math_expm1(709), 8.218407461554972e+307, 2)
}

@(test)
bessel_functions_match_their_known_values :: proc(t: ^testing.T) {
	testkit.deadline(t)
	near(t, jq.bessel_j0(1), 0.7651976865579666)
	near(t, jq.bessel_j0(10), -0.2459357644513483)
	testing.expect(t, abs(jq.bessel_j0(2.4048255576957727)) < 1e-15)
	near(t, jq.bessel_j1(1), 0.4400505857449335)
	near(t, jq.bessel_j1(-10), -0.043472746168861445)
	near(t, jq.bessel_y0(1), 0.08825696421567697)
	near(t, jq.bessel_y0(10), 0.055671167283599395)
	near(t, jq.bessel_y1(1), -0.7812128213002887)
	near(t, jq.bessel_y1(10), 0.2490154242069538)
	near(t, jq.bessel_jn(2, 1.5), 0.23208767214421472)
	near(t, jq.bessel_jn(-3, 4), -jq.bessel_jn(3, 4))
	near(t, jq.bessel_jn(3, -4), -jq.bessel_jn(3, 4))
	near(t, jq.bessel_jn(10, 5), 0.0014678026473104741, 8)
	near(t, jq.bessel_yn(2, 1.5), -0.9321937597629739, 8)
	near(t, jq.bessel_yn(5, 0.5), -7946.301478807475, 8)
	testing.expect_value(t, jq.bessel_j0(0), 1)
	testing.expect_value(t, jq.bessel_j0(math.inf_f64(1)), 0)
	testing.expect_value(t, jq.bessel_j1(0), 0)
	testing.expect_value(t, jq.bessel_y0(0), math.inf_f64(-1))
	testing.expect_value(t, jq.bessel_y1(0), math.inf_f64(-1))
	testing.expect_value(t, jq.bessel_yn(3, 0), math.inf_f64(-1))
	for n in -5 ..= 5 {
		testing.expect_value(t, jq.bessel_yn(n, 0), math.inf_f64(-1))
		testing.expect_value(t, jq.bessel_yn(n, math.copy_sign(f64(0), -1)), math.inf_f64(-1))
	}
	testing.expect_value(t, jq.bessel_jn(3, 0), 0)
	testing.expect_value(t, jq.bessel_y0(math.inf_f64(1)), 0)
	testing.expect(t, math.is_nan(jq.bessel_y0(-1)))
	testing.expect(t, math.is_nan(jq.bessel_yn(2, -1)))
	testing.expect(t, math.is_nan(jq.bessel_jn(2, math.nan_f64())))
}

// `log10` and `log2` are exact on exact powers of 10 and 2 (catching older `core:math` builds where `log10(1000)`
// gave 2.9999999999999996).
// The five `core:math` math builtins (`sin`, `cos`, `tan`, `exp`, `pow`) and `fma` stay exact at exact inputs.
@(test)
fma_keeps_the_sign_of_zero_and_rounds_subnormals_once :: proc(t: ^testing.T) {
	testkit.deadline(t)
	neg_zero := math.copy_sign(f64(0), -1)
	testing.expect(t, math.sign_bit(intrinsics.fused_mul_add(f64(-1), 0, neg_zero)))
	testing.expect(t, math.sign_bit(intrinsics.fused_mul_add(neg_zero, 1, neg_zero)))
	testing.expect(t, !math.sign_bit(intrinsics.fused_mul_add(f64(-1), 0, 0)))
	testing.expect(t, !math.sign_bit(intrinsics.fused_mul_add(f64(1), 0, neg_zero)))
	testing.expect(t, !math.sign_bit(intrinsics.fused_mul_add(f64(3), 5, -15)))
	testing.expect_value(t, intrinsics.fused_mul_add(f64(5e-324), 0.5, 5e-324), 1e-323)
	testing.expect_value(t, intrinsics.fused_mul_add(f64(1e-200), 1e-200, 5e-324), 5e-324)
}

@(test)
bessel_yn_agrees_with_its_fixed_orders :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for x in ([]f64{0.5, 1, 2.5, 10, 100}) {
		testing.expect_value(t, jq.bessel_yn(0, x), jq.bessel_y0(x))
		testing.expect_value(t, jq.bessel_yn(1, x), jq.bessel_y1(x))
		testing.expect_value(t, jq.bessel_yn(-1, x), -jq.bessel_y1(x))
		testing.expect_value(t, jq.bessel_yn(-2, x), jq.bessel_yn(2, x))
		testing.expect_value(t, jq.bessel_yn(-3, x), -jq.bessel_yn(3, x))
	}
	testing.expect_value(t, jq.bessel_yn(2, 0), math.inf_f64(-1))
	testing.expect(t, math.is_nan(jq.bessel_yn(2, -1)))
	testing.expect_value(t, jq.bessel_yn(2, math.inf_f64(1)), 0)
}
