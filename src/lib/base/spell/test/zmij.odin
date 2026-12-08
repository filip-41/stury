package spell_tests

import "core:math"
import "core:strconv"
import "core:testing"
import "stury:lib/base/spell"
import testkit "stury:testkit/util"

// `put_u64`, `put_i64`, `put_f64`, and `put_f32` stay strictly within their documented 24/32-byte write rooms.
@(test)
zmij_write_room_canaries :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [64]u8

	u_vals := []u64{0, 1, 9, 10, 99_999_999, 100_000_000, 9_999_999_999_999_999, 10_000_000_000_000_000, max(u64)}
	for u in u_vals {
		for &b in buf {
			b = 0xCC
		}
		n := spell.put_u64(&buf[0], u)
		testing.expect(t, n >= 1 && n <= 20)
		for i in 24 ..< len(buf) {
			testing.expect_value(t, buf[i], u8(0xCC))
		}
		parsed, ok := strconv.parse_u64(string(buf[:n]))
		testing.expect(t, ok && parsed == u)
	}

	i_vals := []i64{min(i64), min(i64) + 1, -100_000_000, -1, 0, 1, max(i64)}
	for v in i_vals {
		for &b in buf {
			b = 0xCC
		}
		n := spell.put_i64(&buf[0], v)
		testing.expect(t, n >= 1 && n <= 20)
		for i in 24 ..< len(buf) {
			testing.expect_value(t, buf[i], u8(0xCC))
		}
		parsed, ok := strconv.parse_i64(string(buf[:n]))
		testing.expect(t, ok && parsed == v)
	}

	f64_vals := []f64{
		0.0, transmute(f64)(u64(1) << 63),
		transmute(f64)u64(1), transmute(f64)(u64(1) << 63 | 1),
		transmute(f64)u64(0x000F_FFFF_FFFF_FFFF),
		transmute(f64)u64(0x0010_0000_0000_0000),
		transmute(f64)u64(0x7FEF_FFFF_FFFF_FFFF),
		transmute(f64)u64(0xFFEF_FFFF_FFFF_FFFF),
		-0.00012345678901234567,
		-1.7976931348623157e+308,
		-2.2250738585072014e-308,
	}
	for f in f64_vals {
		for &b in buf {
			b = 0xDD
		}
		n, ok := spell.put_f64(&buf[0], f)
		testing.expect(t, ok && n >= 3 && n <= 25)
		for i in 32 ..< len(buf) {
			testing.expect_value(t, buf[i], u8(0xDD))
		}
		rt, rt_ok := strconv.parse_f64(string(buf[:n]))
		testing.expectf(t, rt_ok && transmute(u64)rt == transmute(u64)f, "put_f64(%v) -> %q -> %v", f, string(buf[:n]), rt)
	}

	f32_vals := []f32{
		0.0, transmute(f32)(u32(1) << 31),
		transmute(f32)u32(1), transmute(f32)(u32(1) << 31 | 1),
		transmute(f32)u32(0x007F_FFFF),
		transmute(f32)u32(0x0080_0000),
		transmute(f32)u32(0x7F7F_FFFF),
		transmute(f32)u32(0xFF7F_FFFF),
		-0.00012345679,
	}
	for f in f32_vals {
		for &b in buf {
			b = 0xEE
		}
		n, ok := spell.put_f32(&buf[0], f)
		testing.expect(t, ok && n >= 3 && n <= 20)
		for i in 32 ..< len(buf) {
			testing.expect_value(t, buf[i], u8(0xEE))
		}
		rt, rt_ok := strconv.parse_f32(string(buf[:n]))
		testing.expectf(t, rt_ok && transmute(u32)rt == transmute(u32)f, "put_f32(%v) -> %q -> %v", f, string(buf[:n]), rt)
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
