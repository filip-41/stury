package spell_tests

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/base/spell"
import testkit "stury:testkit/util"

@(test)
decimal_valid_and_normalize :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for s in ([]string{"0", "-0", "+123", "1.5", ".5", "5.", "-.5e+2", "1e0", "1E-100"}) {
		testing.expectf(t, spell.valid_decimal_text(s), "valid_decimal_text(%q) = false", s)
	}
	for s in ([]string{"", "+", "-", ".", "+.", "-.", "1e", "1e+", "1.2.3", "1e2.", "1e2.5", "1_0", "1a"}) {
		testing.expectf(t, !spell.valid_decimal_text(s), "valid_decimal_text(%q) = true", s)
	}

	// Normalization of +, leading/trailing ., underscores, and heap fallback.
	Norm_Case :: struct {
		src, want: string,
	}
	buf: [16]u8
	for tc in ([]Norm_Case{
		{"+42", "42"},
		{".5", "0.5"},
		{"-.5", "-0.5"},
		{"+.5", "0.5"},
		{"5.", "5"},
		{"-5.", "-5"},
		{"+5.", "5"},
		{"1_000_000.25_0e+1_0", "1000000.250e+10"},
		{"1.e2", "1.e2"},
	}) {
		out, owned, st := spell.normalize_decimal_text(tc.src, buf[:], context.allocator)
		defer if owned { delete(out) }
		testing.expectf(t, st == .Ok && out == tc.want, "normalize(%q) = (%q, %v), want %q", tc.src, out, st, tc.want)
	}

	// Heap fallback + OOM handling.
	long_num := "1_234_567_890_123_456_789_012"
	out_h, owned_h, st_h := spell.normalize_decimal_text(long_num, buf[:4], context.allocator)
	testing.expect(t, st_h == .Ok && owned_h && out_h == "1234567890123456789012")
	delete(out_h)

	for bad_alloc in ([2]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, owned_oom, st_oom := spell.normalize_decimal_text(long_num, buf[:4], bad_alloc)
		testing.expect(t, st_oom == .Out_Of_Memory && !owned_oom)
		// Long invalid input must fail validation before allocating, never returning .Out_Of_Memory.
		_, owned_inv, st_inv := spell.normalize_decimal_text("1_234_567_890_not_a_number_12345", buf[:4], bad_alloc)
		testing.expect(t, st_inv == .Invalid && !owned_inv)
	}

	// Regression: trailing dot after exponent MUST be rejected (never stripped).
	for bad in ([]string{
		"", "+", "-", ".", "+.", "-.", ".e1",
		"1e2.", "1e+2.", "1e-2.", "1E0.", "1e2_3.",
		"_1", "1_", "1__2", "1_.2", "1._2", "1e_2", "1e+_2", "1..2",
	}) {
		_, owned, st := spell.normalize_decimal_text(bad, buf[:], context.allocator)
		testing.expectf(t, st == .Invalid && !owned, "normalize(%q) = %v, want .Invalid", bad, st)
	}
}

@(test)
decimal_parse_compare_and_conversions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Canonical zero across spellings.
	z0 := spell.decimal_parse("0")
	z1 := spell.decimal_parse("-0.000e+999999999999999999999999999999999999")
	testing.expect_value(t, spell.decimal_compare(z0, z1), 0)
	testing.expect(t, spell.decimal_integral(z0) && spell.decimal_integral(z1))
	testing.expect_value(t, spell.hash_decimal(z0), spell.hash_decimal(z1))

	// Invalid parse rejected.
	_, bad_ok := spell.decimal_parse("1.2.3")
	testing.expect(t, !bad_ok)

	// Ordering across regular and arbitrary-length wide exponents (including LOW_SCALE boundary carries).
	ordered := []string{
		"-1e100000000000000000000000000000000000000",
		"-1e37",
		"-100",
		"-1.5",
		"-1e-100000000000000000000000000000000000000",
		"0",
		"1e-100000000000000000000000000000000000000",
		"0.005",
		"1.5",
		"1.500000000000000000001",
		"1e37",
		"1e999999999999999999999999999999999999",
		"1e1000000000000000000000000000000000000",
	}
	for i in 0 ..< len(ordered) {
		di := spell.decimal_parse(ordered[i])
		testing.expect_value(t, spell.decimal_compare(di, di), 0)
		for j in i + 1 ..< len(ordered) {
			dj := spell.decimal_parse(ordered[j])
			testing.expectf(t, spell.decimal_compare(di, dj) == -1, "%s vs %s", ordered[i], ordered[j])
			testing.expectf(t, spell.decimal_compare(dj, di) == 1, "%s vs %s", ordered[j], ordered[i])
		}
	}

	// i64 and u64 conversions.
	v_i, ok_i := spell.decimal_i64(spell.decimal_parse("-9223372036854775808"))
	testing.expect(t, ok_i && v_i == min(i64))
	v_i, ok_i = spell.decimal_i64(spell.decimal_parse("9223372036854775807.0"))
	testing.expect(t, ok_i && v_i == max(i64))
	_, ok_i = spell.decimal_i64(spell.decimal_parse("9223372036854775808"))
	testing.expect(t, !ok_i)
	_, ok_i = spell.decimal_i64(spell.decimal_parse("-9223372036854775809"))
	testing.expect(t, !ok_i)
	_, ok_i = spell.decimal_i64(spell.decimal_parse("1.5"))
	testing.expect(t, !ok_i)

	v_u, ok_u := spell.decimal_u64(spell.decimal_parse("18446744073709551615"))
	testing.expect(t, ok_u && v_u == max(u64))
	_, ok_u = spell.decimal_u64(spell.decimal_parse("18446744073709551616"))
	testing.expect(t, !ok_u)
	_, ok_u = spell.decimal_u64(spell.decimal_parse("-1"))
	testing.expect(t, !ok_u)

	// Integral check with wide positive vs negative exponents.
	testing.expect(t, spell.decimal_integral(spell.decimal_parse("1.23e100000000000000000000000000000000")))
	testing.expect(t, !spell.decimal_integral(spell.decimal_parse("123e-100000000000000000000000000000000")))
}

@(test)
decimal_multiple_of_and_hash_canonical :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Divisibility: zero, u64, u128, long divisor (>19 digits), shift >= 700, unjudged.
	Mul_Case :: struct {
		x, y:            string,
		multiple, exact: bool,
	}
	for tc in ([]Mul_Case{
		{"0", "0", true, true},
		{"1", "0", false, true},
		{"0", "0.3", true, true},
		{"0.3", "0.1", true, true},
		{"0.35", "0.1", false, true},
		{"1e1000", "2", true, true},
		{"1e1000", "3", false, true},
		{"123456789012345678901234567890", "3", true, true},
		// u128 path (10..19 divisor digits).
		{"2469135780246913578", "1234567890123456789", true, true},
		{"2469135780246913579", "1234567890123456789", false, true},
		// Long path (>19 divisor digits).
		{"24691357802469135780246913578", "12345678901234567890123456789", true, true},
		{"24691357802469135780246913579", "12345678901234567890123456789", false, true},
		// Unjudged wide divisor.
		{"1", "1e100000000000000000000000000000000", false, false},
	}) {
		m, ex := spell.decimal_multiple_of(spell.decimal_parse(tc.x), spell.decimal_parse(tc.y))
		testing.expectf(t, m == tc.multiple && ex == tc.exact, "multiple_of(%s, %s) = (%v, %v), want (%v, %v)", tc.x, tc.y, m, ex, tc.multiple, tc.exact)
	}

	// Canonical hash agreement across equivalent spellings, including LOW_SCALE (10^36) and 38-digit carry/borrow.
	eq_pairs := [][2]string{
		{"100", "1e2"},
		{"100.00", "0.01e4"},
		// Effective exponent = 10^30 (EXPONENT_DIGITS boundary).
		{"1e1000000000000000000000000000000", "10e999999999999999999999999999999"},
		// Effective exponent = 10^36 - 1 (i128 path vs wide <= 37 path).
		{"0.1e1000000000000000000000000000000000000", "1e999999999999999999999999999999999999"},
		// Effective exponent = 10^36 (exact boundary).
		{"10e999999999999999999999999999999999998", "1e999999999999999999999999999999999999"},
		// 38-digit wide exponent carry (+1 rollover on 99...9 -> 100...0) and borrow (-1 on 10...0 -> 9...9).
		{"10e9999999999999999999999999999999999999", "1e10000000000000000000000000000000000000"},
		{"0.1e10000000000000000000000000000000000000", "1e9999999999999999999999999999999999999"},
		// Normal carry and borrow on 38-digit wide exponent (12999...999 + 1 = 13000...000).
		{"10e12999999999999999999999999999999999999", "1e13000000000000000000000000000000000000"},
		{"0.1e13000000000000000000000000000000000000", "1e12999999999999999999999999999999999999"},
		// Negative wide exponent borrow/carry.
		{"10e-10000000000000000000000000000000000000", "1e-9999999999999999999999999999999999999"},
	}
	for p in eq_pairs {
		da := spell.decimal_parse(p[0])
		db := spell.decimal_parse(p[1])
		testing.expectf(t, spell.decimal_compare(da, db) == 0, "compare(%s, %s) != 0", p[0], p[1])
		testing.expectf(t, spell.hash_decimal(da) == spell.hash_decimal(db), "hash(%s) != hash(%s)", p[0], p[1])
	}
	Buf :: struct { data: [32]u8, n: int }
	emit :: proc "contextless" (s: rawptr, b: u8) -> bool { x := (^Buf)(s); x.data[x.n] = b; x.n += 1; return true }
	for tc in ([]struct{limbs: []u32, want: string}{
		{{}, "0"}, {{0}, "0"}, {{5, 0}, "5"}, {{5, 1}, "1000000005"},
	}) {
		out: Buf
		testing.expect(t, spell.dec_limbs_emit(tc.limbs, &out, emit))
		testing.expect_value(t, string(out.data[:out.n]), tc.want)
	}
	// 30/31-digit negative-exponent multiple_of and >200-digit divisor.
	big_buf: [205]u8
	for &ch in big_buf { ch = '1' }
	E30_8 :: "999999999999999999999999999998"
	E30_9 :: "999999999999999999999999999999"
	E31_8 :: "9999999999999999999999999999998"
	E31_9 :: "9999999999999999999999999999999"
	for mc in ([]struct{ a, b: string, want_m, want_ex: bool }{
		{"21e-" + E30_9, "2e-" + E30_8, false, true},
		{"20e-" + E30_9, "2e-" + E30_8, true, true},
		{"21e-" + E31_9, "2e-" + E30_8, false, true},
		{"21e-" + E31_9, "2e-" + E31_8, false, false},
		{"1", string(big_buf[:]), false, false},
	}) {
		got_m, got_ex := spell.decimal_multiple_of(spell.decimal_parse(mc.a), spell.decimal_parse(mc.b))
		testing.expect(t, got_ex == mc.want_ex && (!mc.want_ex || got_m == mc.want_m))
	}
}
