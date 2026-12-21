package kernel_scan_probe

import "base:intrinsics"
import "core:math/bits"
import bench "bench:harness"
import k "stury:lib/base/kernel"

DATA_LEN :: 64 * 1024

// The buffers are slices so every length reaches the kernels at run time, as a caller's would.
Probe_Data :: struct {
	ascii:  []u8,
	utf8:   []u8,
	ws:     []u8,
	pretty: []u8,
	out:    [64]u8,
	bs_bkt: k.Byte_Set,
	bs_gen: k.Byte_Set,
}

bench_index_byte_64k :: proc(p: ^Probe_Data) -> u64 {
	return u64(k.index_byte(p.ascii, '\n'))
}

bench_count_byte_64k :: proc(p: ^Probe_Data) -> u64 {
	return u64(k.count_byte(p.ascii, 'e'))
}

bench_count_chars_utf8_64k :: proc(p: ^Probe_Data) -> u64 {
	return u64(k.count_chars(p.utf8))
}

bench_utf8_valid_64k :: proc(p: ^Probe_Data) -> u64 {
	return u64(int(k.utf8_valid(p.utf8)))
}

// 64 all-ASCII texts of `LEN` bytes, so the ASCII fast path decides the row.
ascii_valid :: proc(p: ^Probe_Data, $LEN: int) -> u64 {
	total: u64
	for i in 0 ..< 64 {
		total += u64(int(k.utf8_valid(p.ascii[i:i + LEN])))
	}
	return total
}

bench_utf8_valid_ascii_100 :: proc(p: ^Probe_Data) -> u64 {return ascii_valid(p, 100)}

bench_utf8_valid_ascii_300 :: proc(p: ^Probe_Data) -> u64 {return ascii_valid(p, 300)}

bench_utf8_valid_ascii_600 :: proc(p: ^Probe_Data) -> u64 {return ascii_valid(p, 600)}

bench_utf8_valid_ascii_4k :: proc(p: ^Probe_Data) -> u64 {return ascii_valid(p, 4096)}

bench_skip_ws_64k :: proc(p: ^Probe_Data) -> u64 {
	base := raw_data(p.ws)
	end := k.skip_ws(base, base[len(p.ws):])
	return u64(intrinsics.ptr_sub(end, base))
}

// Pretty-printed text: one space after a token, a newline and an indent between lines.
bench_skip_ws_pretty_64k :: proc(p: ^Probe_Data) -> u64 {
	base := raw_data(p.pretty)
	end := base[len(p.pretty):]
	total: u64
	for q := base; q < end; q = q[1:] {
		q = k.skip_ws(q, end)
		total += u64(q[0])
	}
	return total
}

bench_index_set_bucket_64k :: proc(p: ^Probe_Data) -> u64 {
	return u64(k.index_set(p.ascii, p.bs_bkt))
}

bench_index_set_general_64k :: proc(p: ^Probe_Data) -> u64 {
	return u64(k.index_set(p.ascii, p.bs_gen))
}

bench_compress_64k :: proc(p: ^Probe_Data) -> u64 {
	total: u64
	mask := u64(0x5555_5555_5555_5555)
	base := raw_data(p.ascii)
	out := raw_data(p.out[:])
	for off := 0; off + 64 <= len(p.ascii); off += 64 {
		n := k.compress(k.Tier(0), k.load(base[off:]), mask, out)
		total += u64(n) + u64(out[0])
		mask = bits.rotate_left64(mask, 1)
	}
	return total
}

main :: proc() {
	d := new(Probe_Data)
	d.ascii = make([]u8, DATA_LEN)
	d.utf8 = make([]u8, DATA_LEN)
	d.ws = make([]u8, DATA_LEN)
	d.pretty = make([]u8, DATA_LEN)
	defer {
		delete(d.ascii)
		delete(d.utf8)
		delete(d.ws)
		delete(d.pretty)
		free(d)
	}

	for i in 0 ..< DATA_LEN {
		d.ascii[i] = u8('a' + (i % 26))
	}
	d.ascii[DATA_LEN - 17] = '\n'

	// Mix of ASCII and valid 2/3/4-byte UTF-8 sequences.
	for i := 0; i < DATA_LEN; {
		rem := DATA_LEN - i
		switch {
		case rem >= 4 && (i & 31) == 0:
			d.utf8[i], d.utf8[i + 1], d.utf8[i + 2], d.utf8[i + 3] = 0xF0, 0x9F, 0x98, 0x80
			i += 4
		case rem >= 3 && (i & 15) == 0:
			d.utf8[i], d.utf8[i + 1], d.utf8[i + 2] = 0xE2, 0x82, 0xAC
			i += 3
		case rem >= 2 && (i & 7) == 0:
			d.utf8[i], d.utf8[i + 1] = 0xC3, 0xA9
			i += 2
		case:
			d.utf8[i] = u8('a' + (i % 26))
			i += 1
		}
	}

	ws_pat := [4]u8{' ', '\t', '\n', '\r'}
	for i in 0 ..< DATA_LEN {
		d.ws[i] = ws_pat[i & 3]
	}
	d.ws[DATA_LEN - 5] = '{'

	pretty_pat := "\"a\": 1,\n    \"b\": 2,\n"
	for i in 0 ..< DATA_LEN {
		d.pretty[i] = pretty_pat[i % len(pretty_pat)]
	}
	d.pretty[DATA_LEN - 1] = 'x'

	m_bkt: [4]u64
	m_bkt['\n' / 64] |= 1 << ('\n' % 64)
	m_bkt['\r' / 64] |= 1 << ('\r' % 64)
	d.bs_bkt = k.byte_set(m_bkt)

	// 10 distinct row values (one low nibble per high nibble) force the general path. None is in `'a'..'z'`
	// or `'\n'`, so `index_set_general_64k` scans the full 64 KiB.
	m_gen: [4]u64
	gen_rows := [10]u8{0x00, 0x11, 0x22, 0x33, 0x84, 0x95, 0xA6, 0xB7, 0xC8, 0xD9}
	for b in gen_rows {
		m_gen[b / 64] |= u64(1) << uint(b % 64)
	}
	d.bs_gen = k.byte_set(m_gen)
	when ODIN_ARCH != .arm64 && !k.NO_SIMD {
		assert(!d.bs_gen.buckets)
	}

	bench.run_with("index_byte_64k", DATA_LEN, d, bench_index_byte_64k)
	bench.run_with("count_byte_64k", DATA_LEN, d, bench_count_byte_64k)
	bench.run_with("count_chars_utf8_64k", DATA_LEN, d, bench_count_chars_utf8_64k)
	bench.run_with("utf8_valid_64k", DATA_LEN, d, bench_utf8_valid_64k)
	bench.run_with("utf8_valid_ascii_100", 64 * 100, d, bench_utf8_valid_ascii_100)
	bench.run_with("utf8_valid_ascii_300", 64 * 300, d, bench_utf8_valid_ascii_300)
	bench.run_with("utf8_valid_ascii_600", 64 * 600, d, bench_utf8_valid_ascii_600)
	bench.run_with("utf8_valid_ascii_4k", 64 * 4096, d, bench_utf8_valid_ascii_4k)
	bench.run_with("skip_ws_64k", DATA_LEN, d, bench_skip_ws_64k)
	bench.run_with("skip_ws_pretty_64k", DATA_LEN, d, bench_skip_ws_pretty_64k)
	bench.run_with("index_set_bucket_64k", DATA_LEN, d, bench_index_set_bucket_64k)
	bench.run_with("index_set_general_64k", DATA_LEN, d, bench_index_set_general_64k)
	bench.run_with("compress_64k", DATA_LEN, d, bench_compress_64k)
}
