package spell_tests

import "core:testing"
import "stury:lib/base/spell"
import testkit "stury:test/util"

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
		val, div:    i64,
		frac_digits: int,
		is_utc:      bool,
		want:        string,
	}
	tcases := []Time_Case{
		{0, 1, 0, false, "00:00:00"},
		{86399, 1, 0, true, "23:59:59Z"},
		{3661_500, 1000, 3, false, "01:01:01.5"},
		{3661_005, 1000, 3, true, "01:01:01.005Z"},
		{123_456_789, 1_000_000_000, 9, false, "00:00:00.123456789"},
	}
	for c in tcases {
		n, ok := spell.format_time_of_day(c.val, c.div, c.frac_digits, c.is_utc, buf[:])
		testing.expectf(t, ok && string(buf[:n]) == c.want, "tod(%d): got (%q, %v), want %q", c.val, string(buf[:n]), ok, c.want)
	}
	// Reject negative, >= 86400s, non-positive div, mismatched frac_digits, and short buffer.
	for bad in ([][3]i64{{-1, 1, 0}, {86400, 1, 0}, {0, 0, 0}, {500, 1000, 0}, {500, 1000, 2}}) {
		_, ok := spell.format_time_of_day(bad[0], bad[1], int(bad[2]), false, buf[:])
		testing.expectf(t, !ok, "tod bad %v accepted", bad)
	}
	_, ok_tshort := spell.format_time_of_day(0, 1, 0, true, buf[:8])
	testing.expect(t, !ok_tshort)

	Ts_Case :: struct {
		val, div:    i64,
		frac_digits: int,
		is_utc:      bool,
		want:        string,
	}
	tscases := []Ts_Case{
		{0, 1, 0, true, "1970-01-01T00:00:00Z"},
		{-1, 1000, 3, true, "1969-12-31T23:59:59.999Z"},
		{-1, 1_000_000_000, 9, false, "1969-12-31T23:59:59.999999999"},
		{min(i64), 1_000_000_000, 9, true, "1677-09-21T00:12:43.145224192Z"},
		{max(i64), 1_000_000_000, 9, true, "2262-04-11T23:47:16.854775807Z"},
	}
	for c in tscases {
		n, ok := spell.format_timestamp(c.val, c.div, c.frac_digits, c.is_utc, buf[:])
		testing.expectf(t, ok && string(buf[:n]) == c.want, "ts(%d): got (%q, %v), want %q", c.val, string(buf[:n]), ok, c.want)
	}
	_, ok_ts_div := spell.format_timestamp(0, 0, 0, true, buf[:])
	testing.expect(t, !ok_ts_div)
	_, ok_ts_short := spell.format_timestamp(0, 1, 0, true, buf[:19])
	testing.expect(t, !ok_ts_short)
}

@(test)
columnar_format_decimals_and_uuid :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [256]u8

	// Zero with negative, zero, and positive scale (never "-0" or "000").
	n, ok := spell.format_decimal_u128(0, true, -3, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "0")
	n, ok = spell.format_decimal_u128(0, true, 0, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "0")
	n, ok = spell.format_decimal_u128(0, true, 2, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "0.00")

	// Small u64, negative scale, small positive scale, leading zero fraction.
	n, ok = spell.format_decimal_u128(12345, false, 2, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "123.45")
	n, ok = spell.format_decimal_u128(42, true, 4, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-0.0042")
	n, ok = spell.format_decimal_u128(7, true, -3, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-7000")

	// 128-bit extremes: max(u128) and min(i128).
	n, ok = spell.format_decimal_u128(max(u128), false, 0, buf[:])
	testing.expect_value(t, string(buf[:n]), "340282366920938463463374607431768211455")
	testing.expect(t, ok)

	min_i128_le: [16]u8
	min_i128_le[15] = 0x80
	n, ok = spell.format_decimal128_le(min_i128_le[:], 0, buf[:])
	testing.expect_value(t, string(buf[:n]), "-170141183460469231731687303715884105728")
	testing.expect(t, ok)

	// 128-bit crossing 10^18 chunk boundary with leading zeros in lower chunk (10^18 + 7, 10^36 + 5).
	n, ok = spell.format_decimal_u128(u128(1_000_000_000_000_000_000) + 7, false, 0, buf[:])
	testing.expect_value(t, string(buf[:n]), "1000000000000000007")
	testing.expect(t, ok)
	n, ok = spell.format_decimal_u128(u128(1_000_000_000_000_000_000) * u128(1_000_000_000_000_000_000) + 5, false, 0, buf[:])
	testing.expect_value(t, string(buf[:n]), "1000000000000000000000000000000000005")
	testing.expect(t, ok)

	// 256-bit extremes: min(i256), max(i256), and small value fitting in u128.
	min_i256_le: [32]u8
	min_i256_le[31] = 0x80
	n, ok = spell.format_decimal256_le(min_i256_le[:], 0, buf[:])
	testing.expect_value(t, string(buf[:n]), "-57896044618658097711785492504343953926634992332820282019728792003956564819968")
	testing.expect(t, ok)

	max_i256_le: [32]u8
	for i in 0 ..< 31 { max_i256_le[i] = 0xFF }
	max_i256_le[31] = 0x7F
	n, ok = spell.format_decimal256_le(max_i256_le[:], 2, buf[:])
	testing.expect_value(t, string(buf[:n]), "578960446186580977117854925043439539266349923328202820197287920039565648199.67")
	testing.expect(t, ok)

	// Big-endian decimals: 1-byte negative, 16-byte min(i128), 17-byte negative sign-extended, 32-byte min(i256).
	be_neg1 := [1]u8{0xFF}
	n, ok = spell.format_decimal_be_bytes(be_neg1[:], 0, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-1")

	be_neg128 := [1]u8{0x80}
	n, ok = spell.format_decimal_be_bytes(be_neg128[:], 1, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-12.8")

	be_17: [17]u8
	for i in 0 ..< 16 { be_17[i] = 0xFF }
	be_17[16] = 0xFE
	n, ok = spell.format_decimal_be_bytes(be_17[:], 0, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "-2")

	min_i256_be: [32]u8
	min_i256_be[0] = 0x80
	n, ok = spell.format_decimal_be_bytes(min_i256_be[:], 0, buf[:])
	testing.expect_value(t, string(buf[:n]), "-57896044618658097711785492504343953926634992332820282019728792003956564819968")
	testing.expect(t, ok)

	// Error paths: scale out of bounds, empty/oversized BE bytes, short LE slices, short output buffer.
	_, ok = spell.format_decimal_u128(1, false, 129, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal_u128(1, false, -129, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal128_le(min_i128_le[:15], 0, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal256_le(min_i256_le[:31], 0, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal_be_bytes(nil, 0, buf[:])
	testing.expect(t, !ok)
	oversize: [33]u8
	_, ok = spell.format_decimal_be_bytes(oversize[:], 0, buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_decimal_u128(12345, false, 2, buf[:5])
	testing.expect(t, !ok)

	// UUID formatting.
	uuid_raw := [16]u8{0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10}
	n, ok = spell.format_uuid(uuid_raw[:], buf[:])
	testing.expect(t, ok && n == 36 && string(buf[:n]) == "01234567-89ab-cdef-fedc-ba9876543210")
	_, ok = spell.format_uuid(uuid_raw[:15], buf[:])
	testing.expect(t, !ok)
	_, ok = spell.format_uuid(uuid_raw[:], buf[:35])
	testing.expect(t, !ok)
}
