package spell_tests

import "core:testing"
import "core:time"
import "stury:lib/base/spell"
import testkit "stury:testkit/util"

@(private = "file")
expect_pred :: proc(t: ^testing.T, pred: proc "contextless" (string) -> bool, good, bad: []string, loc := #caller_location) {
	for s in good {
		testing.expectf(t, pred(s), "%q", s, loc = loc)
	}
	for s in bad {
		testing.expectf(t, !pred(s), "%q", s, loc = loc)
	}
}

// RFC 3339 date-times read, and a text that breaks the grammar or names no day or time is refused.
@(test)
date_times_follow_rfc_3339 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	good := []string{
		"2013-03-21T20:04:00Z",
		"2013-03-21t20:04:00z",
		"2013-03-21T20:04:00-00:00",
		"2013-03-21T20:04:00+23:59",
		"2013-03-21T20:04:00-23:59",
		"2024-02-29t23:59:60.5+00:00",
		"1990-12-31T15:59:60-08:00",
		"1991-01-01T00:00:60+00:01",
		"2024-01-01T23:58:60+23:59",
		"2024-01-01T00:00:60-23:59",
		"2000-01-01T00:00:00.123456789123+01:30",
		"0000-02-29T00:00:00Z",
		"9999-12-31T23:59:59Z",
	}
	bad := []string{
		"",
		"2013-03-21",
		"2013-03-21T20:04:00",
		"2013-03-21T20:04Z",
		"2013-02-29T00:00:00Z",
		"1900-02-29T00:00:00Z",
		"2013-13-01T00:00:00Z",
		"2013-03-21T24:00:00Z",
		"2013-03-21T20:60:00Z",
		"2013-03-21T20:04:61Z",
		"2013-03-21T20:04:00.",
		"2013-03-21T20:04:00.Z",
		"2013-03-21T20:04:00.5",
		"2013-03-21T20:04:60Z",
		"2024-01-01T23:59:60+00:01",
		"2024-01-01T23:59:60-23:59",
		"2013-03-21 20:04:00Z",
		"2013-03-21T20:04:00+0100",
		"2013-03-21T20:04:00+24:00",
		"2013-03-21T20:04:00-24:00",
		"2013-03-21T20:04:00+00:60",
		"2013-03-21T20:04:00Z ",
		"2013-03-21T20:04:00+01:000",
	}
	expect_pred(t, spell.is_date_time, good, bad)
}

// RFC 3339 full-dates enforce proleptic Gregorian leap years and month lengths across 0000..9999.
@(test)
full_dates_follow_rfc_3339 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	good := []string{
		"0000-01-01",
		"0000-02-29",
		"1900-02-28",
		"2000-02-29",
		"2024-02-29",
		"2100-02-28",
		"2400-02-29",
		"2024-04-30",
		"2024-07-31",
		"2024-08-31",
		"9999-12-31",
	}
	bad := []string{
		"",
		"2024-01-1",
		"2024-01-01 ",
		"2024/01/01",
		"2024-00-01",
		"2024-13-01",
		"2024-01-00",
		"2024-01-32",
		"1900-02-29",
		"2100-02-29",
		"2023-02-29",
		"2024-04-31",
		"2024-06-31",
		"2024-09-31",
		"2024-11-31",
		"202a-01-01",
		"2024-0a-01",
		"2024-01-0a",
	}
	expect_pred(t, spell.is_full_date, good, bad)
}

// XSD dates allow any year length, negative years, and time/timezone suffixes, but leap days still follow
// the proleptic Gregorian rule (including the 100/400 century exceptions).
@(test)
xsd_calendar_dates_follow_gregorian_leap_years :: proc(t: ^testing.T) {
	testkit.deadline(t)
	good := []string{
		"2024-02-29",
		"2000-02-29",
		"0000-02-29",
		"-0004-02-29",
		"2024-02-29Z",
		"2024-02-29+14:00",
		"2024-02-29T23:59:59Z",
		"2024-12-31T00:00:00-14:00",
		"12024-02-29",
		"2026-01-31",
	}
	bad := []string{
		"",
		"-",
		"2025-02-29",
		"1900-02-29",
		"2100-02-29",
		"12025-02-29",
		"2026-04-31",
		"2026-06-31",
		"2026-13-01",
		"2026-00-10",
		"2026-01-00",
		"2026-01-32",
		"202-02-29",
		"2024-2-29",
		"2024-02-2",
		"2024/02/29",
		"x2024-02-29",
	}
	expect_pred(t, spell.is_xsd_calendar_date, good, bad)
}

// `date_time_nsec` converts UTC offsets, sub-nanosecond truncation, leap seconds, and >64-byte space-separated inputs.
@(test)
date_time_nsec_converts_valid_instants :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		text: string,
		want: i64,
	}
	cases := []Case{
		{"1970-01-01T00:00:00Z", 0},
		{"1970-01-01t00:00:00z", 0},
		{"1970-01-01T00:00:00-00:00", 0},
		{"1970-01-01 00:00:00+00:00", 0},
		{"1969-12-31T23:59:59Z", -1_000_000_000},
		{"1970-01-01T00:00:00.5Z", 500_000_000},
		{"1970-01-01T00:00:00.05Z", 50_000_000},
		{"1970-01-01T00:00:00.000000001Z", 1},
		{"1970-01-01T00:00:00.0000000009Z", 0},
		{"1970-01-01T00:00:00.1234567899Z", 123_456_789},
		{"1970-01-01T23:59:00+23:59", 0},
		{"1969-12-31T00:01:00-23:59", 0},
		{"1979-05-27T07:32:00-08:00", 296_667_120_000_000_000},
		{"1979-05-27 00:32:00.5+07:00", 296_587_920_500_000_000},
		// Leap seconds map to 00:00:00[.frac] of the next day in UTC.
		{"1990-12-31T23:59:60Z", 662_688_000_000_000_000},
		{"1990-12-31T15:59:60-08:00", 662_688_000_000_000_000},
		{"1991-01-01T00:00:60+00:01", 662_688_000_000_000_000},
		{"2024-02-29T23:59:60.5+00:00", 1_709_251_200_500_000_000},
		// Space-separated timestamps longer than 64 bytes.
		{"2024-01-01 00:00:00.0000000000000000000000000000000000000000000001Z", 1_704_067_200_000_000_000},
		{"2024-01-01 00:00:00.123456789999999999999999999999999999999999999+00:00", 1_704_067_200_123_456_789},
	}
	for c in cases {
		nsec, spelled, in_range := spell.date_time_nsec(c.text)
		testing.expectf(t, spelled && in_range && nsec == c.want, "%q: got (%d, %v, %v), want %d", c.text, nsec, spelled, in_range, c.want)
	}
	// Invalid spellings return (0, false, false).
	for bad in ([]string{"", "2024-01-01", "2024-01-01T00:00:00.", "2024-01-01T00:00:60Z", "1979-05-27T07:32Z"}) {
		nsec, spelled, in_range := spell.date_time_nsec(bad)
		testing.expectf(t, nsec == 0 && !spelled && !in_range, "%q: got (%d, %v, %v)", bad, nsec, spelled, in_range)
	}
	// Cross-check calendar math against `core:time.components_to_time` across leap and century boundaries.
	check_dates := []struct {
		text: string,
		y, m, d: int,
	}{
		{"1678-01-01T00:00:00Z", 1678, 1, 1},
		{"1700-03-01T00:00:00Z", 1700, 3, 1},
		{"1800-02-28T00:00:00Z", 1800, 2, 28},
		{"1900-03-01T00:00:00Z", 1900, 3, 1},
		{"1969-12-31T00:00:00Z", 1969, 12, 31},
		{"1970-01-01T00:00:00Z", 1970, 1, 1},
		{"2000-02-29T00:00:00Z", 2000, 2, 29},
		{"2000-03-01T00:00:00Z", 2000, 3, 1},
		{"2100-03-01T00:00:00Z", 2100, 3, 1},
		{"2200-02-28T00:00:00Z", 2200, 2, 28},
		{"2261-12-31T00:00:00Z", 2261, 12, 31},
	}
	for c in check_dates {
		want_t, ok := time.components_to_time(c.y, c.m, c.d, 0, 0, 0, 0)
		testing.expectf(t, ok, "%q", c.text)
		got, spelled, in_range := spell.date_time_nsec(c.text)
		testing.expectf(t, spelled && in_range && got == want_t._nsec, "%q: got %d, want %d", c.text, got, want_t._nsec)
	}
}

// `date_time_nsec` covers the full `[min(i64), max(i64)]` UTC range, including offset-shifted instants.
@(test)
date_time_nsec_bounds_exact_i64_range :: proc(t: ^testing.T) {
	testkit.deadline(t)
	in_cases := []struct {
		text: string,
		want: i64,
	}{
		{"1677-09-21T00:12:43.145224192Z", min(i64)},
		{"1677-09-21T00:12:43.999999999Z", -9_223_372_036_000_000_001},
		{"1677-09-21T00:12:44Z", -9_223_372_036_000_000_000},
		{"2262-04-11T23:47:16.854775807Z", max(i64)},
		// Local time outside i64 bounds, but UTC instant inside bounds.
		{"2262-04-12T00:00:00+01:00", 9_223_369_200_000_000_000},
		{"2262-04-12T23:46:16.854775807+23:59", max(i64)},
		{"1677-09-20T23:00:00-02:00", -9_223_369_200_000_000_000},
		{"1677-09-20T00:13:43.145224192-23:59", min(i64)},
		{"1677-09-20T00:13:44-23:59", -9_223_372_036_000_000_000},
	}
	for c in in_cases {
		nsec, spelled, in_range := spell.date_time_nsec(c.text)
		testing.expectf(t, spelled && in_range && nsec == c.want, "%q: got (%d, %v, %v), want %d", c.text, nsec, spelled, in_range, c.want)
	}
	out_cases := []string{
		"1677-09-21T00:12:43.145224191Z",
		"1677-09-21T00:12:43Z",
		"1677-09-20T00:13:43.145224191-23:59",
		"2262-04-11T23:47:16.854775808Z",
		"2262-04-12T23:46:16.854775808+23:59",
		"0000-01-01T00:00:00Z",
		"9999-12-31T23:59:59Z",
	}
	for s in out_cases {
		nsec, spelled, in_range := spell.date_time_nsec(s)
		testing.expectf(t, nsec == 0 && spelled && !in_range, "%q: got (%d, %v, %v)", s, nsec, spelled, in_range)
	}
}

// Optional seconds (TOML 1.1) are opt-in on `date_time_nsec` and never accepted by strict `is_date_time`.
@(test)
date_time_nsec_optional_seconds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	want_z, _, _ := spell.date_time_nsec("1979-05-27T07:32:00Z")
	want_off, _, _ := spell.date_time_nsec("1979-05-27T07:32:00+01:00")
	want_frac, _, _ := spell.date_time_nsec("1979-05-27T07:32:15.5Z")

	testing.expect(t, !spell.is_date_time("1979-05-27T07:32Z"))

	nsec, spelled, in_range := spell.date_time_nsec("1979-05-27T07:32Z", optional_seconds = true)
	testing.expectf(t, spelled && in_range && nsec == want_z, "got (%d, %v, %v)", nsec, spelled, in_range)

	nsec, spelled, in_range = spell.date_time_nsec("1979-05-27 07:32+01:00", optional_seconds = true)
	testing.expectf(t, spelled && in_range && nsec == want_off, "got (%d, %v, %v)", nsec, spelled, in_range)

	nsec, spelled, in_range = spell.date_time_nsec("1979-05-27T07:32:15.5Z", optional_seconds = true)
	testing.expectf(t, spelled && in_range && nsec == want_frac, "got (%d, %v, %v)", nsec, spelled, in_range)

	// Fraction without seconds, missing offset, and bad offset still fail when `optional_seconds` is true.
	for bad in ([]string{"1979-05-27T07:32", "1979-05-27T07:32.5Z", "1979-05-27T07:32.1234Z", "1979-05-27T07:32+24:00"}) {
		nsec, spelled, in_range = spell.date_time_nsec(bad, optional_seconds = true)
		testing.expectf(t, nsec == 0 && !spelled && !in_range, "%q: got (%d, %v, %v)", bad, nsec, spelled, in_range)
	}
}

// RFC 3339 full-times enforce `HH:MM:SS`, optional fractional digits, `Z`/`z` or `±HH:MM` offset, and UTC 23:59 leap seconds.
@(test)
full_times_follow_rfc_3339 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	good := []string{
		"00:00:00Z",
		"00:00:00z",
		"23:59:59+00:00",
		"23:59:59-00:00",
		"12:34:56.789+23:59",
		"12:34:56.000000000123-23:59",
		"23:59:60Z",
		"23:59:60.5+00:00",
		"15:59:60-08:00",
		"00:00:60+00:01",
		"23:58:60+23:59",
		"00:00:60-23:59",
	}
	bad := []string{
		"",
		"00:00Z",
		"00:00:00",
		"24:00:00Z",
		"23:60:00Z",
		"23:59:61Z",
		"23:59:00.",
		"23:59:00.Z",
		"23:59:00.5",
		"20:04:60Z",
		"23:59:60+00:01",
		"23:59:60-23:59",
		"12:00:00+24:00",
		"12:00:00-24:00",
		"12:00:00+00:60",
		"12:00:00+0100",
		"12:00:00Z ",
		" 12:00:00Z",
		"12:00:00+01:000",
	}
	expect_pred(t, spell.is_full_time, good, bad)
}

// `date_time_utc` covers the full 0000..9999 year range, sub-second pre-epoch timestamps, offsets, leap seconds, and
// optional seconds without overflowing `i64` nanoseconds.
@(test)
date_time_utc_covers_full_range :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		text: string,
		sec:  i64,
		nsec: u32,
	}
	cases := []Case{
		{"1970-01-01T00:00:00Z", 0, 0},
		{"1969-12-31T23:59:59.5Z", -1, 500_000_000},
		{"1969-12-31T23:59:59.000000001Z", -1, 1},
		{"1990-12-31T23:59:60.25Z", 662_688_000, 250_000_000},
		{"0000-01-01T00:00:00Z", -62_167_219_200, 0},
		{"0000-01-01T00:00:00.1234567899Z", -62_167_219_200, 123_456_789},
		{"1677-09-21T00:12:43.145224191Z", -9_223_372_037, 145_224_191},
		{"2262-04-11T23:47:16.854775808Z", 9_223_372_036, 854_775_808},
		{"9999-12-31T23:59:59.999999999Z", 253_402_300_799, 999_999_999},
		{"9999-12-31 23:59:59-01:00", 253_402_304_399, 0},
	}
	for c in cases {
		sec, nsec, ok := spell.date_time_utc(c.text)
		testing.expectf(t, ok && sec == c.sec && nsec == c.nsec, "%q: got (%d, %d, %v), want (%d, %d, true)", c.text, sec, nsec, ok, c.sec, c.nsec)
	}
	sec, nsec, ok := spell.date_time_utc("0000-01-01 00:00Z", optional_seconds = true)
	testing.expectf(t, ok && sec == -62_167_219_200 && nsec == 0, "optional_seconds: got (%d, %d, %v)", sec, nsec, ok)

	for bad in ([]string{"", "2024-01-01", "2024-01-01T00:00Z", "2024-01-01T00:00:60Z", "0000-01-01T00:00:00."}) {
		s, ns, bok := spell.date_time_utc(bad)
		testing.expectf(t, !bok && s == 0 && ns == 0, "%q: got (%d, %d, %v)", bad, s, ns, bok)
	}
}

// `put_rfc3339_utc` formats `i64` Unix nanoseconds (including epoch, pre-1970 sub-second negatives, leap/century
// boundaries, `min(i64)`/`max(i64)`, and trimmed nanosecond fractions) and rejects buffers shorter than 30 bytes.
@(test)
put_rfc3339_utc_formats_nsec_range :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		nsec: i64,
		want: string,
	}
	cases := []Case{
		{0, "1970-01-01T00:00:00Z"},
		{1, "1970-01-01T00:00:00.000000001Z"},
		{10, "1970-01-01T00:00:00.00000001Z"},
		{100_000_000, "1970-01-01T00:00:00.1Z"},
		{500_000_000, "1970-01-01T00:00:00.5Z"},
		{50_000_000, "1970-01-01T00:00:00.05Z"},
		{100_000_010, "1970-01-01T00:00:00.10000001Z"},
		{123_456_789, "1970-01-01T00:00:00.123456789Z"},
		{999_999_999, "1970-01-01T00:00:00.999999999Z"},
		{-1, "1969-12-31T23:59:59.999999999Z"},
		{-500_000_000, "1969-12-31T23:59:59.5Z"},
		{-999_999_999, "1969-12-31T23:59:59.000000001Z"},
		{-1_000_000_000, "1969-12-31T23:59:59Z"},
		{-1_000_000_001, "1969-12-31T23:59:58.999999999Z"},
		{-86_400_000_000_000, "1969-12-31T00:00:00Z"},
		{min(i64), "1677-09-21T00:12:43.145224192Z"},
		{min(i64) + 1, "1677-09-21T00:12:43.145224193Z"},
		{-9_223_372_036_000_000_000, "1677-09-21T00:12:44Z"},
		{max(i64), "2262-04-11T23:47:16.854775807Z"},
		{max(i64) - 7, "2262-04-11T23:47:16.8547758Z"},
	}
	buf: [32]u8
	for c in cases {
		n, ok := spell.put_rfc3339_utc(buf[:], c.nsec)
		got := string(buf[:n])
		testing.expectf(t, ok && got == c.want, "nsec=%d: got (%q, %v), want %q", c.nsec, got, ok, c.want)
		rt, spelled, in_range := spell.date_time_nsec(got)
		testing.expectf(t, spelled && in_range && rt == c.nsec, "roundtrip %q: got (%d, %v, %v), want %d", got, rt, spelled, in_range, c.nsec)
	}

	// Leap and non-leap century boundaries cross-checked against `core:time.components_to_time`.
	dates := []struct {
		want:                  string,
		y, mo, d, h, mi, s, ns: int,
	}{
		{"1678-01-01T00:00:00Z", 1678, 1, 1, 0, 0, 0, 0},
		{"1700-02-28T23:59:59Z", 1700, 2, 28, 23, 59, 59, 0},
		{"1700-03-01T00:00:00Z", 1700, 3, 1, 0, 0, 0, 0},
		{"1800-02-28T12:34:56.78Z", 1800, 2, 28, 12, 34, 56, 780_000_000},
		{"1900-02-28T23:59:59.5Z", 1900, 2, 28, 23, 59, 59, 500_000_000},
		{"1900-03-01T00:00:00Z", 1900, 3, 1, 0, 0, 0, 0},
		{"2000-02-29T00:00:00Z", 2000, 2, 29, 0, 0, 0, 0},
		{"2000-02-29T23:59:59.999Z", 2000, 2, 29, 23, 59, 59, 999_000_000},
		{"2024-02-29T15:30:45.123456Z", 2024, 2, 29, 15, 30, 45, 123_456_000},
		{"2100-02-28T23:59:59Z", 2100, 2, 28, 23, 59, 59, 0},
		{"2100-03-01T00:00:00Z", 2100, 3, 1, 0, 0, 0, 0},
		{"2200-02-28T00:00:00Z", 2200, 2, 28, 0, 0, 0, 0},
		{"2261-12-31T23:59:59Z", 2261, 12, 31, 23, 59, 59, 0},
	}
	for c in dates {
		ct, ct_ok := time.components_to_time(c.y, c.mo, c.d, c.h, c.mi, c.s, c.ns)
		testing.expectf(t, ct_ok, "%q", c.want)
		nsec, spelled, in_range := spell.date_time_nsec(c.want)
		testing.expectf(t, spelled && in_range && nsec == ct._nsec, "parse %q: got %d, want %d", c.want, nsec, ct._nsec)
		n, ok := spell.put_rfc3339_utc(buf[:], ct._nsec)
		testing.expectf(t, ok && string(buf[:n]) == c.want, "%q: got (%q, %v)", c.want, string(buf[:n]), ok)
	}

	// Short destination buffers (`< 30` bytes) fail without writing; exactly 30 bytes succeeds.
	for sz in 0 ..< 30 {
		n, ok := spell.put_rfc3339_utc(buf[:sz], 0)
		testing.expectf(t, !ok && n == 0, "short buf len=%d: got (%d, %v)", sz, n, ok)
	}
	n30, ok30 := spell.put_rfc3339_utc(buf[:30], 123_456_789)
	testing.expectf(t, ok30 && n30 == 30 && string(buf[:n30]) == "1970-01-01T00:00:00.123456789Z", "exact 30: got (%q, %v)", string(buf[:n30]), ok30)
}

// `put_rfc3339_utc_sec` covers years `0000..=9999` (including leap days at century boundaries) and rejects out-of-range
// years (`< 0`, `>= 10000`), invalid sub-second values (`>= 1e9`), and short buffers.
@(test)
put_rfc3339_utc_sec_full_year_range_and_bounds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		sec:  i64,
		frac: u32,
		want: string,
	}
	cases := []Case{
		{-62_167_219_200, 0, "0000-01-01T00:00:00Z"},
		{-62_167_219_200, 1, "0000-01-01T00:00:00.000000001Z"},
		{-62_162_121_600, 0, "0000-02-29T00:00:00Z"},
		{-62_162_035_200, 0, "0000-03-01T00:00:00Z"},
		{-62_135_596_800, 0, "0001-01-01T00:00:00Z"},
		{-2_203_977_600, 0, "1900-02-28T00:00:00Z"},
		{-2_203_891_200, 0, "1900-03-01T00:00:00Z"},
		{0, 0, "1970-01-01T00:00:00Z"},
		{951_782_400, 0, "2000-02-29T00:00:00Z"},
		{1_709_164_800, 500_000_000, "2024-02-29T00:00:00.5Z"},
		{4_107_456_000, 0, "2100-02-28T00:00:00Z"},
		{4_107_542_400, 0, "2100-03-01T00:00:00Z"},
		{13_574_563_200, 0, "2400-02-29T00:00:00Z"},
		{253_402_300_799, 0, "9999-12-31T23:59:59Z"},
		{253_402_300_799, 999_999_999, "9999-12-31T23:59:59.999999999Z"},
	}
	buf: [32]u8
	for c in cases {
		n, ok := spell.put_rfc3339_utc_sec(buf[:], c.sec, c.frac)
		got := string(buf[:n])
		testing.expectf(t, ok && got == c.want, "sec=%d frac=%d: got (%q, %v), want %q", c.sec, c.frac, got, ok, c.want)
		rt_sec, rt_frac, rt_ok := spell.date_time_utc(got)
		testing.expectf(t, rt_ok && rt_sec == c.sec && rt_frac == c.frac, "roundtrip %q: got (%d, %d, %v)", got, rt_sec, rt_frac, rt_ok)
	}

	// Out-of-range years (< 0000 and >= 10000) and invalid fraction (>= 1e9) return (0, false).
	bad := []struct {
		sec:  i64,
		frac: u32,
	}{
		{-62_167_219_201, 0},
		{-62_167_219_201, 999_999_999},
		{min(i64), 0},
		{253_402_300_800, 0},
		{max(i64), 0},
		{0, 1_000_000_000},
		{0, max(u32)},
	}
	for b in bad {
		n, ok := spell.put_rfc3339_utc_sec(buf[:], b.sec, b.frac)
		testing.expectf(t, !ok && n == 0, "bad (%d, %d): got (%d, %v)", b.sec, b.frac, n, ok)
	}
	n, ok := spell.put_rfc3339_utc_sec(buf[:29], 0, 0)
	testing.expectf(t, !ok && n == 0, "short buf: got (%d, %v)", n, ok)
}

// `normalize_yaml_timestamp` validates YAML 1.1 timestamps (strict dates, relaxed single-digit month/day/hour,
// whitespace separators, short offsets) and normalizes them into canonical RFC 3339.
@(test)
normalize_yaml_timestamp_formats_relaxed_forms :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		src:        string,
		want:       string,
		has_time:   bool,
		has_offset: bool,
	}
	cases := []Case{
		{"2024-01-15", "2024-01-15", false, false},
		{"2024-02-29", "2024-02-29", false, false},
		{"2001-12-15 2:59:43.10 -5", "2001-12-15T02:59:43.10-05:00", true, true},
		{"2001-12-15T2:59:43.1Z", "2001-12-15T02:59:43.1Z", true, true},
		{"2024-01-15 10:20:30Z", "2024-01-15T10:20:30Z", true, true},
		{"2024-01-15\t10:20:30\t+5:30", "2024-01-15T10:20:30+05:30", true, true},
		{"2024-1-5 2:03:04", "2024-01-05T02:03:04", true, false},
		{"2024-1-5t2:03:04z", "2024-01-05T02:03:04Z", true, true},
		{"1990-12-31 23:59:60Z", "1990-12-31T23:59:60Z", true, true},
	}
	buf: [64]u8
	for c in cases {
		// Validate-only (`dst == nil`)
		vn, vht, vho, vok := spell.normalize_yaml_timestamp(nil, c.src)
		testing.expectf(t, vok && vn == 0 && vht == c.has_time && vho == c.has_offset, "nil %q: (%d,%v,%v,%v)", c.src, vn, vht, vho, vok)
		// Normalize into buffer
		n, ht, ho, ok := spell.normalize_yaml_timestamp(buf[:], c.src)
		got := string(buf[:n])
		testing.expectf(t, ok && got == c.want && ht == c.has_time && ho == c.has_offset, "%q: got (%q,%v,%v,%v) want %q", c.src, got, ht, ho, ok, c.want)
	}
	for bad in ([]string{
		"",
		"2024-1-5",                  // date-only requires 2-digit month & day
		"2024-02-30",                // invalid calendar day
		"2023-02-29",                // non-leap year
		"2024-01-15 24:00:00Z",      // bad hour
		"2024-01-15 10:20:60",       // leap second without offset
		"2024-01-15 10:20:60Z",      // leap second not at UTC 23:59
		"2024-01-15 10:20:30 ",      // trailing whitespace
		"2024-01-15 10:20:30+24:00", // bad offset hour
		"2024-01-15 10:20:30Zextra", // trailing garbage after Z
		"2024-01-15 10:20:30.",      // empty fraction
	}) {
		n, ht, ho, ok := spell.normalize_yaml_timestamp(buf[:], bad)
		testing.expectf(t, !ok && n == 0 && !ht && !ho, "bad %q: got (%d, %v, %v, %v)", bad, n, ht, ho, ok)
	}
	// Too-short output buffer fails cleanly without leaking `has_offset`.
	n2, ht2, ho2, ok2 := spell.normalize_yaml_timestamp(buf[:10], "2001-12-15 2:59:43.10 -5")
	testing.expectf(t, !ok2 && n2 == 0 && !ht2 && !ho2, "short dst: (%d, %v, %v, %v)", n2, ht2, ho2, ok2)
}

@(test)
date_epoch_and_civil_i64_helpers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Civil i64 round-trip across negative, epoch, and far-future dates.
	for days in ([]i64{-4371952, -719529, -719528, -1, 0, 1, 11016, 2932896, 2932897}) {
		cy, cm, cd := spell.civil_from_days_i64(days)
		testing.expect_value(t, spell.days_from_civil_i64(cy, cm, cd), days)
	}

	// `epoch_to_sec_nsec` and `epoch_to_nsec`.
	s, ns, eok := spell.epoch_to_sec_nsec({u64(100), .Int})
	testing.expect(t, eok && s == 100 && ns == 0)
	s, ns, eok = spell.epoch_to_sec_nsec({transmute(u64)f64(-0.5), .Float})
	testing.expect(t, eok && s == -1 && ns == 500_000_000)
	s, ns, eok = spell.epoch_to_sec_nsec({transmute(u64)f64(-4e-10), .Float})
	testing.expect(t, eok && s == 0 && ns == 0)
	_, _, eok = spell.epoch_to_sec_nsec({max(u64), .Uint})
	testing.expect(t, !eok)
	// Rejects year -1 float just below MIN_YEAR0_SEC under default bounds.
	_, _, eok = spell.epoch_to_sec_nsec({transmute(u64)f64(spell.MIN_YEAR0_SEC - 1), .Float})
	testing.expect(t, !eok)
	s, ns, eok = spell.epoch_to_sec_nsec({transmute(u64)f64(spell.MIN_YEAR0_SEC), .Float})
	testing.expect(t, eok && s == spell.MIN_YEAR0_SEC && ns == 0)

	en, nok := spell.epoch_to_nsec({u64(1), .Int})
	testing.expect(t, nok && en == 1_000_000_000)
	_, nok = spell.epoch_to_nsec({u64(max(i64)), .Int})
	testing.expect(t, !nok)
}
