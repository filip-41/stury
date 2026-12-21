package spell_tests

import "core:math"
import "core:strconv"
import "core:testing"
import "stury:lib/base/spell"
import testkit "stury:testkit/util"

// `put_u64`, `put_i64`, `put_f64`, and `put_f32` stay strictly within their documented 24/32-byte write rooms.
@(private = "file")
fill_canary :: proc(buf: []u8, mark: u8) {
	for &b in buf { b = mark }
}

@(test)
zmij_write_room_canaries :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [64]u8

	u_cases := []struct{v: u64, want: string}{
		{0, "0"}, {1, "1"}, {9, "9"}, {10, "10"}, {99_999_999, "99999999"}, {100_000_000, "100000000"},
		{9_999_999_999_999_999, "9999999999999999"}, {10_000_000_000_000_000, "10000000000000000"}, {max(u64), "18446744073709551615"},
	}
	for c in u_cases {
		fill_canary(buf[:], 0xCC)
		n := spell.put_u64(&buf[0], c.v)
		testing.expect_value(t, string(buf[:n]), c.want)
		for i in 24 ..< len(buf) { testing.expect_value(t, buf[i], u8(0xCC)) }
	}

	i_cases := []struct{v: i64, want: string}{
		{min(i64), "-9223372036854775808"}, {min(i64) + 1, "-9223372036854775807"},
		{-100_000_000, "-100000000"}, {-1, "-1"}, {0, "0"}, {1, "1"}, {max(i64), "9223372036854775807"},
	}
	for c in i_cases {
		fill_canary(buf[:], 0xCC)
		n := spell.put_i64(&buf[0], c.v)
		testing.expect_value(t, string(buf[:n]), c.want)
		for i in 24 ..< len(buf) { testing.expect_value(t, buf[i], u8(0xCC)) }
	}

	f64_cases := []struct{v: f64, want: string}{
		{0.0, "0.0"}, {transmute(f64)(u64(1) << 63), "-0.0"},
		{transmute(f64)u64(1), "5e-324"}, {transmute(f64)(u64(1) << 63 | 1), "-5e-324"},
		{transmute(f64)u64(0x000F_FFFF_FFFF_FFFF), ""},
		{transmute(f64)u64(0x0010_0000_0000_0000), ""},
		{transmute(f64)u64(0x7FEF_FFFF_FFFF_FFFF), "1.7976931348623157e+308"},
		{transmute(f64)u64(0xFFEF_FFFF_FFFF_FFFF), "-1.7976931348623157e+308"},
		{-0.00012345678901234567, ""},
		{-1.7976931348623157e+308, "-1.7976931348623157e+308"},
		{-2.2250738585072014e-308, ""},
		{1.5, "1.5"}, {-1.0, "-1.0"}, {1e-4, "0.0001"},
		{9.999999999999999e-5, "9.999999999999999e-05"}, {999999.0, "999999.0"}, {1e6, "1e+06"},
	}
	for c in f64_cases {
		fill_canary(buf[:], 0xDD)
		n, ok := spell.put_f64(&buf[0], c.v)
		testing.expect(t, ok && n >= 3 && n <= 25)
		if c.want != "" { testing.expect_value(t, string(buf[:n]), c.want) }
		for i in 32 ..< len(buf) { testing.expect_value(t, buf[i], u8(0xDD)) }
		rt, rt_ok := strconv.parse_f64(string(buf[:n]))
		testing.expectf(t, rt_ok && transmute(u64)rt == transmute(u64)c.v, "put_f64(%v) -> %q -> %v", c.v, string(buf[:n]), rt)
	}

	f32_cases := []struct{v: f32, want: string}{
		{0.0, "0.0"}, {transmute(f32)(u32(1) << 31), "-0.0"},
		{transmute(f32)u32(1), "1e-45"}, {transmute(f32)(u32(1) << 31 | 1), "-1e-45"},
		{transmute(f32)u32(0x007F_FFFF), ""},
		{transmute(f32)u32(0x0080_0000), ""},
		{transmute(f32)u32(0x7F7F_FFFF), "3.4028235e+38"},
		{transmute(f32)u32(0xFF7F_FFFF), "-3.4028235e+38"},
		{-0.00012345679, ""}, {1.5, "1.5"}, {1e-4, "0.0001"}, {1e6, "1e+06"},
	}
	for c in f32_cases {
		fill_canary(buf[:], 0xEE)
		n, ok := spell.put_f32(&buf[0], c.v)
		testing.expect(t, ok && n >= 3 && n <= 20)
		if c.want != "" { testing.expect_value(t, string(buf[:n]), c.want) }
		for i in 32 ..< len(buf) { testing.expect_value(t, buf[i], u8(0xEE)) }
		rt, rt_ok := strconv.parse_f32(string(buf[:n]))
		testing.expectf(t, rt_ok && transmute(u32)rt == transmute(u32)c.v, "put_f32(%v) -> %q -> %v", c.v, string(buf[:n]), rt)
	}
}

// `put_f64` and `put_f32` refuse NaN and ±Inf, and round-trip every normal power of 2 and subnormal boundary.
@(test)
zmij_non_finite_powers_and_subnormals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [48]u8

	for bad64 in ([]f64{math.nan_f64(), math.inf_f64(1), math.inf_f64(-1)}) {
		n, ok := spell.put_f64(&buf[0], bad64)
		testing.expect(t, !ok && n == 0)
	}
	for bad32 in ([]f32{math.nan_f32(), math.inf_f32(1), math.inf_f32(-1)}) {
		n, ok := spell.put_f32(&buf[0], bad32)
		testing.expect(t, !ok && n == 0)
	}

	// All 254 normal `f32` powers of 2 (irregular spacing path) and their ±1 ULP neighbors.
	for exp in u32(1) ..= 254 {
		base := exp << 23
		for bits in ([]u32{base, base | (u32(1) << 31), base + 1, base - 1}) {
			f := transmute(f32)bits
			n, ok := spell.put_f32(&buf[0], f)
			testing.expect(t, ok)
			rt, rt_ok := strconv.parse_f32(string(buf[:n]))
			testing.expectf(t, rt_ok && transmute(u32)rt == bits, "f32 bits=0x%08x -> %q", bits, string(buf[:n]))
		}
	}

	// Sampled normal `f64` powers of 2 (irregular path) and subnormal boundaries.
	for exp in ([]u64{1, 2, 10, 52, 53, 512, 1022, 1023, 1024, 1500, 2045, 2046}) {
		base := exp << 52
		for bits in ([]u64{base, base | (u64(1) << 63), base + 1, base - 1}) {
			f := transmute(f64)bits
			n, ok := spell.put_f64(&buf[0], f)
			testing.expect(t, ok)
			rt, rt_ok := strconv.parse_f64(string(buf[:n]))
			testing.expectf(t, rt_ok && transmute(u64)rt == bits, "f64 bits=0x%016x -> %q", bits, string(buf[:n]))
		}
	}
	for bits in ([]u64{1, 2, 3, 7, 10, 100, 0x0000_0000_0000_FFFF, 0x000F_FFFF_FFFF_FFFE, 0x000F_FFFF_FFFF_FFFF}) {
		f := transmute(f64)bits
		n, ok := spell.put_f64(&buf[0], f)
		testing.expect(t, ok)
		rt, rt_ok := strconv.parse_f64(string(buf[:n]))
		testing.expectf(t, rt_ok && transmute(u64)rt == bits, "f64 subnormal 0x%016x -> %q", bits, string(buf[:n]))
	}
}

@(test)
put_f64_matches_strconv_sweep :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state := u64(0x9E3779B97F4A7C15)
	for i in 0 ..< 200_000 {
		state = state * 6364136223846793005 + 1442695040888963407
		f := transmute(f64)(state ~ state >> 29)
		if i % 4 == 0 {
			f = f64(i64(state >> 20)) / 1000.0
		}
		if math.is_nan(f) || math.is_inf(f) {
			continue
		}
		buf: [32]u8
		n, ok := spell.put_f64(&buf[0], f)
		if !ok {
			testing.expectf(t, false, "put_f64(%v) failed", f)
			return
		}
		got := string(buf[:n])
		want_buf: [32]u8
		want := strconv.write_float(want_buf[:], f, 'g', -1, 64, {})
		// `put_f64` appends `.0` to whole floats without `.` or `e`.
		has_dot_or_e := false
		for c in transmute([]u8)want {
			if c == '.' || c == 'e' {
				has_dot_or_e = true
				break
			}
		}
		if !has_dot_or_e {
			wn := len(want)
			want_buf[wn], want_buf[wn + 1] = '.', '0'
			want = string(want_buf[:wn + 2])
		}
		if got != want {
			testing.expectf(t, false, "%v (0x%016x): got %q, want %q", f, transmute(u64)f, got, want)
			return
		}
	}
}

@(test)
zmij_float_layouts_and_jcs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [64]u8
	jq_cases := []struct{v: f64, want: string}{
		{0.0, "0.0"}, {transmute(f64)(u64(1) << 63), "-0.0"}, {1e6, "1000000.0"}, {1e15, "1000000000000000.0"},
		{1e16, "1e+16"}, {1e-4, "0.0001"}, {1e-5, "1e-05"}, {-1.2345678901234567e+31, "-12345678901234567000000000000000.0"},
	}
	for c in jq_cases {
		fill_canary(buf[:], 0xAA)
		s, ok := spell.float64_text(c.v, buf[:35])
		testing.expectf(t, ok && s == c.want, "float64_text(%v): got %q, want %q", c.v, s, c.want)
		testing.expect_value(t, buf[35], u8(0xAA))
	}
	for bad in ([]f64{math.nan_f64(), math.inf_f64(-1), math.inf_f64(1)}) {
		s, ok := spell.float64_text(bad, buf[:35])
		testing.expect(t, !ok && s == "")
		s2, ok2 := spell.format_f64_jcs(bad, buf[:])
		testing.expect(t, !ok2 && s2 == "")
	}
	fill_canary(buf[:], 0x55)
	ss, sok := spell.float64_text(-1.2345678901234567e+31, buf[:34])
	testing.expect(t, !sok && ss == "" && buf[34] == 0x55)
	s_neg0, ok_neg0 := spell.format_f64_layout(transmute(f64)(u64(1) << 63), buf[:], {min_plain_point = -4, max_plain_point = 17, min_exp_digits = 1})
	testing.expect(t, ok_neg0 && s_neg0 == "0")
	s_exp1, ok_exp1 := spell.format_f64_layout(1e-6, buf[:], {min_plain_point = -4, max_plain_point = 17, min_exp_digits = 1})
	testing.expect(t, ok_exp1 && s_exp1 == "1e-6")
	s_plain, ok_plain := spell.format_f64_layout(1e16, buf[:], {min_plain_point = -4, max_plain_point = 17, min_exp_digits = 1})
	testing.expect(t, ok_plain && s_plain == "10000000000000000")
	_, ok_tiny := spell.format_f64_layout(1.25, buf[:3], {min_plain_point = -4, max_plain_point = 17, min_exp_digits = 1})
	testing.expect(t, !ok_tiny)

	jcs_cases := []struct{bits: u64, want: string}{
		{0, "0"}, {0x8000_0000_0000_0000, "0"}, {transmute(u64)f64(1.0), "1"}, {transmute(u64)f64(-1.0), "-1"},
		{transmute(u64)f64(4.5), "4.5"}, {transmute(u64)f64(0.002), "0.002"}, {transmute(u64)f64(333333333.3333333), "333333333.3333333"},
		{0x3eb0_c6f7_a0b5_ed8d, "0.000001"}, {0x3ea0_c6f7_a0b5_ed8d, "5e-7"}, {transmute(u64)f64(9e-7), "9e-7"},
		{transmute(u64)f64(1e20), "100000000000000000000"}, {0x444b_1ae4_d6e2_ef50, "1e+21"}, {transmute(u64)f64(-1e21), "-1e+21"},
		{0x44b5_2d02_c7e1_4af6, "1e+23"}, {0x44b5_2d02_c7e1_4af7, "1.0000000000000001e+23"},
		{0x4340_0000_0000_0000, "9007199254740992"}, {0x43e1_58e4_6091_3d00, "10000000000000000000"},
		{0xc3d3_f751_0114_6b31, "-5754830684190197000"}, {0x0000_0000_0000_0001, "5e-324"},
		{0x7fef_ffff_ffff_ffff, "1.7976931348623157e+308"}, {0xffef_ffff_ffff_ffff, "-1.7976931348623157e+308"},
	}
	for c in jcs_cases {
		fill_canary(buf[:], 0xAA)
		s, ok := spell.format_f64_jcs(transmute(f64)c.bits, buf[:26])
		testing.expectf(t, ok && s == c.want && buf[26] == 0xAA, "format_f64_jcs(0x%016x): got %q (ok=%v), want %q", c.bits, s, ok, c.want)
	}
	sj, okj := spell.format_f64_jcs(1.0, buf[:25])
	testing.expect(t, !okj && sj == "")
}
