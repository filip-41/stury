package spell_tests

import "core:testing"
import "stury:lib/base/spell"
import testkit "stury:testkit/util"

@(test)
columnar_format_date_days :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		days: i64,
		want: string,
	}
	cases := []Case{
		{-719528, "0000-01-01"},
		{-719469, "0000-02-29"},
		{0, "1970-01-01"},
		{11016, "2000-02-29"},
		{2932896, "9999-12-31"},
		// Outside 0000..=9999 (negative and >4-digit years).
		{-719529, "-0001-12-31"},
		{-719893, "-0001-01-01"},
		{2932897, "10000-01-01"},
		{-4371953, "-10000-01-01"},
	}
	buf: [64]u8
	for c in cases {
		n, ok := spell.format_date_days(c.days, buf[:])
		testing.expectf(t, ok && string(buf[:n]) == c.want, "days=%d: got (%q, %v), want %q", c.days, string(buf[:n]), ok, c.want)
	}
	// Short buffer and out-of-range days rejected cleanly.
	_, ok_short := spell.format_date_days(0, buf[:9])
	testing.expect(t, !ok_short)
	_, ok_short_wide := spell.format_date_days(2932897, buf[:10])
	testing.expect(t, !ok_short_wide)
	_, ok_hi := spell.format_date_days(365_242_500_000_001, buf[:])
	testing.expect(t, !ok_hi)
	_, ok_lo := spell.format_date_days(-365_242_500_000_001, buf[:])
	testing.expect(t, !ok_lo)
	_, ok_min := spell.format_date_days(min(i64), buf[:])
	testing.expect(t, !ok_min)
}

@(test)
columnar_format_time_and_timestamp :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [64]u8

	Time_Case :: struct {
		val:         i64,
		frac_digits: int,
		is_utc:      bool,
		want:        string,
	}
	tcases := []Time_Case{
		{0, 0, false, "00:00:00"},
		{86399, 0, true, "23:59:59Z"},
		{3661_500, 3, false, "01:01:01.5"},
		{3661_005, 3, true, "01:01:01.005Z"},
		{123_456_789, 9, false, "00:00:00.123456789"},
	}
	for c in tcases {
		n, ok := spell.format_time_of_day(c.val, c.frac_digits, c.is_utc, buf[:])
		testing.expectf(t, ok && string(buf[:n]) == c.want, "tod(%d): got (%q, %v), want %q", c.val, string(buf[:n]), ok, c.want)
	}
	// Reject negative, >= 86400s, out-of-range frac_digits, and short buffer.
	for bad in ([][2]i64{{-1, 0}, {86400, 0}, {0, -1}, {0, 10}}) {
		_, ok := spell.format_time_of_day(bad[0], int(bad[1]), false, buf[:])
		testing.expectf(t, !ok, "tod bad %v accepted", bad)
	}
	_, ok_tshort := spell.format_time_of_day(0, 0, true, buf[:8])
	testing.expect(t, !ok_tshort)

	Ts_Case :: struct {
		val:         i64,
		frac_digits: int,
		is_utc:      bool,
		want:        string,
	}
	tscases := []Ts_Case{
		{0, 0, true, "1970-01-01T00:00:00Z"},
		{-1, 3, true, "1969-12-31T23:59:59.999Z"},
		{-1, 9, false, "1969-12-31T23:59:59.999999999"},
		{min(i64), 9, true, "1677-09-21T00:12:43.145224192Z"},
		{max(i64), 9, true, "2262-04-11T23:47:16.854775807Z"},
	}
	for c in tscases {
		n, ok := spell.format_timestamp(c.val, c.frac_digits, c.is_utc, buf[:])
		testing.expectf(t, ok && string(buf[:n]) == c.want, "ts(%d): got (%q, %v), want %q", c.val, string(buf[:n]), ok, c.want)
	}
	_, ok_ts_bad := spell.format_timestamp(0, 10, true, buf[:])
	testing.expect(t, !ok_ts_bad)
	_, ok_ts_short := spell.format_timestamp(0, 0, true, buf[:19])
	testing.expect(t, !ok_ts_short)
}

@(test)
columnar_format_decimals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [256]u8

	// Zero with negative, zero, and positive scale (never "-0" or "000").
	n, ok := spell.format_decimal_i64(0, -3, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "0")
	n, ok = spell.format_decimal_i64(0, 0, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "0")
	n, ok = spell.format_decimal_i64(0, 2, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "0.00")

	// Signed i64 values including min(i64) and max(i64).
	n, ok = spell.format_decimal_i64(12345, 2, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "123.45")
	n, ok = spell.format_decimal_i64(-42, 4, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-0.0042")
	n, ok = spell.format_decimal_i64(-7, -3, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-7000")
	n, ok = spell.format_decimal_i64(min(i64), 0, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-9223372036854775808")
	n, ok = spell.format_decimal_i64(max(i64), 0, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "9223372036854775807")

	// 128-bit LE extremes and chunk boundaries (10^18 + 7, 10^36 + 5).
	min_i128_le: [16]u8
	min_i128_le[15] = 0x80
	n, ok = spell.format_decimal_bytes(min_i128_le[:], 0, false, buf[:])
	testing.expect_value(t, string(buf[:n]), "-170141183460469231731687303715884105728")
	testing.expect(t, ok)

	max_i128_le: [16]u8
	for i in 0 ..< 15 { max_i128_le[i] = 0xFF }
	max_i128_le[15] = 0x7F
	n, ok = spell.format_decimal_bytes(max_i128_le[:], 0, false, buf[:])
	testing.expect_value(t, string(buf[:n]), "170141183460469231731687303715884105727")
	testing.expect(t, ok)

	v_1e36_5 := transmute([16]u8)(u128le(u128(1_000_000_000_000_000_000) * u128(1_000_000_000_000_000_000) + 5))
	n, ok = spell.format_decimal_bytes(v_1e36_5[:], 0, false, buf[:])
	testing.expect_value(t, string(buf[:n]), "1000000000000000000000000000000000005")
	testing.expect(t, ok)

	// 256-bit LE extremes.
	min_i256_le: [32]u8
	min_i256_le[31] = 0x80
	n, ok = spell.format_decimal_bytes(min_i256_le[:], 0, false, buf[:])
	testing.expect_value(t, string(buf[:n]), "-57896044618658097711785492504343953926634992332820282019728792003956564819968")
	testing.expect(t, ok)

	max_i256_le: [32]u8
	for i in 0 ..< 31 { max_i256_le[i] = 0xFF }
	max_i256_le[31] = 0x7F
	n, ok = spell.format_decimal_bytes(max_i256_le[:], 2, false, buf[:])
	testing.expect_value(t, string(buf[:n]), "578960446186580977117854925043439539266349923328202820197287920039565648199.67")
	testing.expect(t, ok)

	// Big-endian decimals: 1-byte negative, 17-byte negative sign-extended, 32-byte min(i256).
	be_neg1 := [1]u8{0xFF}
	n, ok = spell.format_decimal_bytes(be_neg1[:], 0, true, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-1")

	be_neg128 := [1]u8{0x80}
	n, ok = spell.format_decimal_bytes(be_neg128[:], 1, true, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-12.8")

	be_17: [17]u8
	for i in 0 ..< 16 { be_17[i] = 0xFF }
	be_17[16] = 0xFE
	n, ok = spell.format_decimal_bytes(be_17[:], 0, true, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-2")

	min_i256_be: [32]u8
	min_i256_be[0] = 0x80
	n, ok = spell.format_decimal_bytes(min_i256_be[:], 0, true, buf[:])
	testing.expect_value(t, string(buf[:n]), "-57896044618658097711785492504343953926634992332820282019728792003956564819968")
	testing.expect(t, ok)

	// Error paths: scale out of bounds, empty/oversized BE bytes, wrong-length LE slices, short output buffer.
	_, ok = spell.format_decimal_i64(1, 129, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal_i64(1, -129, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal_bytes(min_i128_le[:15], 0, false, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal_bytes(min_i256_le[:17], 0, false, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal_bytes(min_i256_le[:31], 0, false, buf[:])
	testing.expect(t, !ok)
	oversize: [33]u8
	_, ok = spell.format_decimal_bytes(oversize[:], 0, false, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal_bytes(nil, 0, true, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal_bytes(oversize[:], 0, true, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal_i64(12345, 2, buf[:5])
	testing.expect(t, !ok)
}
