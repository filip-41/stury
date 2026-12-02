package spell_probe

import bench "bench:harness"
import "stury:lib/base/spell"

NUM_COUNT :: 1024
UTF8_LEN :: 64 * 1024

Span :: struct {
	lo, hi: u64,
}

Probe_Data :: struct {
	int_buf:     [dynamic]u8,
	int_spans:   [NUM_COUNT]Span,
	int_bytes:   int,
	flt_buf:     [dynamic]u8,
	flt_spans:   [NUM_COUNT]Span,
	flt_bytes:   int,
	mix_buf:     [dynamic]u8,
	mix_spans:   [NUM_COUNT]Span,
	mix_bytes:   int,
	f64_vals:    [NUM_COUNT]f64,
	f32_vals:    [NUM_COUNT]f32,
	i64_vals:    [NUM_COUNT]i64,
	utf8_buf:    []u8,
	esc_buf:     [dynamic]u8,
	esc_offs:    [NUM_COUNT]int,
	esc_bytes:   int,
	ent_buf:     [dynamic]u8,
	ent_spans:   [NUM_COUNT]Span,
	ent_bytes:   int,
	date_strs:   [NUM_COUNT]string,
	date_bytes:  int,
	out:         [64]u8,
}

bench_number_short_int :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	src := d.int_buf[:]
	for sp in d.int_spans {
		num, ok := spell.number_short(src, sp.lo, sp.hi)
		if ok {
			sum += num.bits + u64(num.kind)
		}
	}
	return sum
}

bench_number_short_float :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	src := d.flt_buf[:]
	for sp in d.flt_spans {
		num, ok := spell.number_short(src, sp.lo, sp.hi)
		if ok {
			sum += num.bits + u64(num.kind)
		}
	}
	return sum
}

bench_number_strict_mixed :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	src := d.mix_buf[:]
	for sp in d.mix_spans {
		num, ok := spell.number_strict(src, sp.lo, sp.hi)
		if ok {
			sum += num.bits + u64(num.kind)
		}
	}
	return sum
}

bench_put_f64 :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	dst := raw_data(d.out[:])
	for f in d.f64_vals {
		n, ok := spell.put_f64(dst, f)
		if ok && n > 0 {
			sum = sum * 31 + u64(n) + u64(d.out[0]) + u64(d.out[n - 1])
		}
	}
	return sum
}

bench_put_f32 :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	dst := raw_data(d.out[:])
	for f in d.f32_vals {
		n, ok := spell.put_f32(dst, f)
		if ok && n > 0 {
			sum = sum * 31 + u64(n) + u64(d.out[0]) + u64(d.out[n - 1])
		}
	}
	return sum
}

bench_put_i64 :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	dst := raw_data(d.out[:])
	for v in d.i64_vals {
		n := spell.put_i64(dst, v)
		sum = sum * 31 + u64(n) + u64(d.out[0]) + u64(d.out[n - 1])
	}
	return sum
}

bench_text_scan_utf8 :: proc(d: ^Probe_Data) -> u64 {
	bad, lax := spell.text_scan(d.utf8_buf, 0, u64(len(d.utf8_buf)), false)
	return u64(bad + 1) + (u64(1) if lax else u64(0))
}

bench_string_escape :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	base := raw_data(d.esc_buf[:])
	total := len(d.esc_buf)
	for off in d.esc_offs {
		r, n := spell.string_escape(base[off:], total - off)
		sum = sum * 31 + u64(r) + u64(n)
	}
	return sum
}

bench_entity_prefix :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	base := raw_data(d.ent_buf[:])
	for sp in d.ent_spans {
		text, q := spell.entity_prefix(base[sp.lo:], base[sp.hi:])
		sum = sum * 31 + u64(len(text)) + u64(uintptr(q) - uintptr(base[sp.lo:]))
	}
	return sum
}

bench_date_time_utc :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	for s in d.date_strs {
		sec, nsec, ok := spell.date_time_utc(s)
		if ok {
			sum = sum * 31 + u64(sec) + u64(nsec)
		}
	}
	return sum
}

append_span :: proc(buf: ^[dynamic]u8, s: string) -> Span {
	lo := u64(len(buf))
	append(buf, s)
	hi := u64(len(buf))
	// Trailing delimiter byte ensures SWAR/padding loads see a non-digit terminator.
	append(buf, ',')
	return Span{lo = lo, hi = hi}
}

main :: proc() {
	d := new(Probe_Data)
	d.utf8_buf = make([]u8, UTF8_LEN)
	defer {
		delete(d.utf8_buf)
		delete(d.int_buf)
		delete(d.flt_buf)
		delete(d.mix_buf)
		delete(d.esc_buf)
		delete(d.ent_buf)
		free(d)
	}

	int_samples := [8]string{
		"0", "-42", "12345", "987654321",
		"-2147483648", "9007199254740991", "1000000000000", "7",
	}
	flt_samples := [8]string{
		"0.0", "-3.14159", "123.456789", "0.000125",
		"99999.99", "-0.5", "42.125", "1234567.89",
	}
	mix_samples := [8]string{
		"1234567890123456789", "-9223372036854775808", "1.7976931348623157e308", "2.2250738585072014e-308",
		"3.1415926535897932384626433", "6.02214076e23", "-0.00000000123456789", "18446744073709551615",
	}
	for i in 0 ..< NUM_COUNT {
		s_int := int_samples[i & 7]
		d.int_spans[i] = append_span(&d.int_buf, s_int)
		d.int_bytes += len(s_int)

		s_flt := flt_samples[i & 7]
		d.flt_spans[i] = append_span(&d.flt_buf, s_flt)
		d.flt_bytes += len(s_flt)

		s_mix := mix_samples[i & 7]
		d.mix_spans[i] = append_span(&d.mix_buf, s_mix)
		d.mix_bytes += len(s_mix)
	}
	// Extra 16-byte pad so `number_short` over-reads stay inside the slice allocation.
	for _ in 0 ..< 16 {
		append(&d.int_buf, ' ')
		append(&d.flt_buf, ' ')
		append(&d.mix_buf, ' ')
	}

	f64_samples := [8]f64{
		0.0, -42.5, 3.141592653589793, 1e-12,
		1.7976931348623157e308, 2.2250738585072014e-308, 123456789.012345, -0.000123456789,
	}
	f32_samples := [8]f32{
		0.0, -42.5, 3.1415927, 1e-6,
		3.4028235e38, 1.1754944e-38, 12345.625, -0.0012345,
	}
	i64_samples := [8]i64{
		0, 7, -42, 123456,
		-987654321, 9007199254740991, max(i64), min(i64),
	}
	for i in 0 ..< NUM_COUNT {
		d.f64_vals[i] = f64_samples[i & 7]
		d.f32_vals[i] = f32_samples[i & 7]
		d.i64_vals[i] = i64_samples[i & 7]
	}

	for i := 0; i < UTF8_LEN; {
		rem := UTF8_LEN - i
		switch {
		case rem >= 4 && (i & 31) == 0:
			d.utf8_buf[i], d.utf8_buf[i + 1], d.utf8_buf[i + 2], d.utf8_buf[i + 3] = 0xF0, 0x9F, 0x98, 0x80
			i += 4
		case rem >= 3 && (i & 15) == 0:
			d.utf8_buf[i], d.utf8_buf[i + 1], d.utf8_buf[i + 2] = 0xE2, 0x82, 0xAC
			i += 3
		case rem >= 2 && (i & 7) == 0:
			d.utf8_buf[i], d.utf8_buf[i + 1] = 0xC3, 0xA9
			i += 2
		case:
			d.utf8_buf[i] = u8('a' + (i % 26))
			i += 1
		}
	}

	esc_samples := [8]string{
		"\\n", "\\t", "\\\"", "\\\\",
		"\\u0041", "\\u00e9", "\\u20AC", "\\uD83D\\uDE00",
	}
	for i in 0 ..< NUM_COUNT {
		s := esc_samples[i & 7]
		d.esc_offs[i] = len(d.esc_buf)
		append(&d.esc_buf, s)
		d.esc_bytes += len(s)
	}

	ent_samples := [8]string{
		"amp;", "lt;", "gt;", "quot;",
		"nbsp;", "CounterClockwiseContourIntegral;", "notanentity;", "copy;",
	}
	for i in 0 ..< NUM_COUNT {
		s := ent_samples[i & 7]
		d.ent_spans[i] = append_span(&d.ent_buf, s)
		d.ent_bytes += len(s)
	}

	date_samples := [4]string{
		"2026-11-28T16:45:12Z",
		"2026-11-28T16:45:12.123456789+02:00",
		"1970-01-01T00:00:00-05:30",
		"2024-02-29T23:59:59.5Z",
	}
	for i in 0 ..< NUM_COUNT {
		s := date_samples[i & 3]
		d.date_strs[i] = s
		d.date_bytes += len(s)
	}

	bench.run_with("number_short_int", d.int_bytes, d, bench_number_short_int)
	bench.run_with("number_short_float", d.flt_bytes, d, bench_number_short_float)
	bench.run_with("number_strict_mixed", d.mix_bytes, d, bench_number_strict_mixed)
	bench.run_with("put_f64", NUM_COUNT * size_of(f64), d, bench_put_f64)
	bench.run_with("put_f32", NUM_COUNT * size_of(f32), d, bench_put_f32)
	bench.run_with("put_i64", NUM_COUNT * size_of(i64), d, bench_put_i64)
	bench.run_with("text_scan_utf8_64k", UTF8_LEN, d, bench_text_scan_utf8)
	bench.run_with("string_escape", d.esc_bytes, d, bench_string_escape)
	bench.run_with("entity_prefix", d.ent_bytes, d, bench_entity_prefix)
	bench.run_with("date_time_utc", d.date_bytes, d, bench_date_time_utc)
}
