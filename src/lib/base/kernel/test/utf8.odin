package kernel_tests

import "base:intrinsics"
import "core:math/rand"
import "core:simd"
import "core:testing"
import "core:unicode/utf8"
import k "stury:lib/base/kernel"
import testkit "stury:testkit/util"

// Returns whether the kernel finds `src` valid UTF-8, a 64-byte block at a time, skipping ASCII blocks when
// `skip_ascii` is set.
@(enable_target_feature = FEATURES)
kernel_utf8 :: proc(src: []u8, skip_ascii: bool) -> bool {
	s: k.Utf8_State
	high: bool
	for lo := 0; lo < len(src); lo += 64 {
		b := k.load_block(src, lo)
		k.utf8_next(T, b, skip_ascii && k.is_ascii(b), &s, &high)
	}
	return k.utf8_ok(s)
}

// Checks `kernel_utf8`, with and without skipping ASCII blocks, and `utf8_valid` against a known `want`.
check_utf8_want :: proc(t: ^testing.T, src: []u8, want: bool, loc := #caller_location) {
	for skip in ([2]bool{false, true}) {
		got := kernel_utf8(src, skip)
		if got != want {
			testing.expectf(t, false, "% x, skip ascii %v: %v, want %v", src, skip, got, want, loc = loc)
		}
	}
	got := k.utf8_valid(src)
	if got != want {
		testing.expectf(t, false, "% x, utf8_valid: %v, want %v", src, got, want, loc = loc)
	}
}

// Checks `kernel_utf8`, with and without skipping ASCII blocks, and `utf8_valid` against the standard library.
check_utf8 :: proc(t: ^testing.T, src: []u8, loc := #caller_location) {
	check_utf8_want(t, src, utf8.valid_string(string(src)), loc)
}

// Each pair of bytes followed by two bytes that continue, end or break a sequence, placed where a 16-byte vector
// ends and where the 128-byte text ends. Sharded across first-byte quarters so `core:testing` runs them in parallel.
@(private = "file")
check_utf8_pairs_range :: proc(t: ^testing.T, a_lo, a_hi: int) {
	buf: [128]u8
	for &b in buf {
		b = 'a'
	}
	// All bytes outside `buf[at:][:n]` are ASCII `'a'`, so validity depends only on `seq[:n]` and is invariant across
	// every four-byte placement `at <= 124`. At `at == 126` only `a` and `b` fit (`n == 2`).
	four_ats := [?]int{14, 15, 30, 31, 46, 47, 62, 63}
	for a in a_lo ..< a_hi {
		for b in 0 ..< 256 {
			pair := [2]u8{u8(a), u8(b)}
			want2 := utf8.valid_string(string(pair[:]))
			copy(buf[126:], pair[:])
			check_utf8_want(t, buf[:], want2)
			buf[126], buf[127] = 'a', 'a'
			for c in ([?]u8{'a', 0x80, 0xbf, 0xc2}) {
				for d in ([?]u8{'a', 0x80, 0xbf, 0xc2}) {
					seq := [4]u8{u8(a), u8(b), c, d}
					want4 := utf8.valid_string(string(seq[:]))
					for at in four_ats {
						copy(buf[at:], seq[:])
						check_utf8_want(t, buf[:], want4)
						for &x in buf[at:][:4] {
							x = 'a'
						}
					}
				}
			}
		}
	}
}

@(test)
utf8_every_pair :: proc(t: ^testing.T) {
	testkit.deadline(t)
	check_utf8_pairs_range(t, 0, 64)
}

@(test)
utf8_every_pair_q1 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	check_utf8_pairs_range(t, 64, 128)
}

@(test)
utf8_every_pair_q2 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	check_utf8_pairs_range(t, 128, 192)
}

@(test)
utf8_every_pair_q3 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	check_utf8_pairs_range(t, 192, 256)
}

// Inputs of 1 to 192 bytes ending in a lead byte with fewer continuation bytes than its size needs, so an open
// sequence ends a full block or a padded tail.
@(test)
utf8_sequence_at_end :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [192]u8
	for n in 1 ..= len(buf) {
		for lead in ([]u8{0xc2, 0xdf, 0xe0, 0xe1, 0xed, 0xef, 0xf0, 0xf3, 0xf4}) {
			size := lead < 0xe0 ? 2 : lead < 0xf0 ? 3 : 4
			second := u8(lead == 0xe0 ? 0xa0 : lead == 0xf0 ? 0x90 : 0x80)
			for conts in 0 ..< size {
				if conts + 1 > n {
					break
				}
				for &b in buf[:n] {
					b = 'a'
				}
				at := n - conts - 1
				buf[at] = lead
				for i in 1 ..= conts {
					buf[at + i] = i == 1 ? second : 0x80
				}
				check_utf8(t, buf[:n])
			}
		}
	}
}

// Random text of valid characters of every UTF-8 size, with a random run of ASCII bytes, then 0 to 2 random bytes.
@(test)
utf8_random_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 6)
	chars := []rune{'a', 'a', 'a', 0x7f, 0x80, 0x7ff, 0x800, 0xd7ff, 0xe000, 0xfffd, 0xffff, 0x10000, 0x10ffff}
	buf: [64 * 6]u8
	for _ in 0 ..< testkit.rounds(20000) {
		n := 1 + rand.int_max(len(buf))
		ascii_from, ascii_to := rand.int_max(n), rand.int_max(n)
		for i := 0; i < n; {
			bytes, size := utf8.encode_rune(rand.choice(chars))
			if ascii_from <= i && i < ascii_to {
				bytes, size = {'a', 0, 0, 0}, 1
			}
			size = min(size, n - i)
			copy(buf[i:], bytes[:size])
			i += size
		}
		for _ in 0 ..< rand.int_max(3) {
			buf[rand.int_max(n)] = u8(rand.int_max(256))
		}
		check_utf8(t, buf[:n])
	}
}

// Returns whether `src` holds no error, with a sequence open at its end allowed. It is clean when `src` plus one of
// the shortest completions of a lead byte is valid UTF-8. A last byte that is a lead no byte completes, 0xC0, 0xC1 or
// 0xF5 and up, reads as the lead of its length that some byte does.
reference_clean :: proc(src: []u8) -> bool {
	if utf8.valid_string(string(src)) {
		return true
	}
	buf: [64 * 4 + 3]u8
	copy(buf[:], src)
	if n := len(src); n > 0 {
		switch buf[n - 1] {
		case 0xc0, 0xc1:
			buf[n - 1] = 0xc2
		case 0xf5 ..= 0xff:
			buf[n - 1] = 0xf0
		}
	}
	for second in ([]u8{0x80, 0x90, 0xa0}) {
		for rest in 0 ..< 3 {
			buf[len(src)] = second
			for i in 1 ..= rest {
				buf[len(src) + i] = 0x80
			}
			if utf8.valid_string(string(buf[:len(src) + 1 + rest])) {
				return true
			}
		}
	}
	return false
}

// Random text of 64 to 256 bytes, often cut inside a sequence, then 0 to 2 random bytes. Checks `utf8_clean` after
// the whole blocks against `reference_clean`.
@(test, enable_target_feature = FEATURES)
utf8_clean_at_block_end :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 9)
	chars := []rune{'a', 0x80, 0x7ff, 0x800, 0xffff, 0x10000, 0x10ffff}
	buf: [64 * 4 + 3]u8
	for _ in 0 ..< testkit.rounds(20000) {
		n := 64 * (1 + rand.int_max(4))
		for i := 0; i < len(buf); {
			bytes, size := utf8.encode_rune(rand.choice(chars))
			size = min(size, len(buf) - i)
			copy(buf[i:], bytes[:size])
			i += size
		}
		for _ in 0 ..< rand.int_max(3) {
			buf[rand.int_max(n)] = u8(rand.int_max(256))
		}
		s: k.Utf8_State
		high: bool
		for lo := 0; lo < n; lo += 64 {
			k.utf8_next(T, k.load(raw_data(buf[lo:])), false, &s, &high)
		}
		want := reference_clean(buf[:n])
		testing.expectf(t, k.utf8_clean(T, s) == want, "% x: %v, want %v", buf[n - 8:n], !want, want)
	}
}

// Whether `utf8_window` finds no fault in `src` read as 16-byte windows after a window of zeros, with ASCII after it so
// a sequence left open shows.
@(enable_target_feature = FEATURES)
window_utf8 :: proc(src: []u8) -> bool {
	buf: [64]u8
	for &b in buf {
		b = 'a'
	}
	copy(buf[:], src)
	prev, err: #simd[16]u8
	for lo := 0; lo < len(buf); lo += 16 {
		v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(buf[lo:])))
		err = simd.bit_or(err, k.utf8_window(prev, v))
		prev = v
	}
	return simd.reduce_or(err) == 0
}

// Every pair of bytes followed by two others, placed across a 16-byte window edge, against `core:unicode/utf8`.
@(test)
utf8_window_every_pair :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [48]u8
	for &b in buf {
		b = 'a'
	}
	for at in ([]int{14, 15, 30, 44}) {
		n := min(4, len(buf) - at)
		for a in 0 ..< 256 {
			for b in 0 ..< 256 {
				for c in ([]u8{'a', 0x80, 0xbf}) {
					seq := [4]u8{u8(a), u8(b), c, 0x80}
					copy(buf[at:], seq[:n])
					want := utf8.valid_string(string(buf[:]))
					testing.expectf(t, window_utf8(buf[:]) == want, "% x", buf)
					for &x in buf[at:][:n] {
						x = 'a'
					}
				}
			}
		}
	}
}

// Each lead byte at every position of a text of several blocks, followed by none to four continuation bytes, so the
// bytes it makes continuations cross every register and block boundary, and ASCII blocks follow it.
@(test)
utf8_lead_every_position :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [300]u8
	for at in 0 ..< len(buf) {
		for lead in ([]u8{0xc2, 0xe1, 0xed, 0xf0, 0xf4}) {
			for conts in 0 ..= 4 {
				for &b in buf {
					b = 'a'
				}
				buf[at] = lead
				for i in 1 ..= conts {
					if at + i < len(buf) {
						buf[at + i] = 0x90 if lead == 0xf0 && i == 1 else 0x80
					}
				}
				check_utf8(t, buf[:])
			}
		}
	}
}

// Whether `utf8_stop` of the register holding byte `last` finds `buf[:last + 1]` clean, as a text of one block.
@(enable_target_feature = FEATURES)
stop_clean :: proc(buf: ^[64]u8, last: int) -> bool {
	s: k.Utf8_State
	b := k.load(raw_data(buf[:]))
	return k.utf8_stop(T, b, k.is_ascii(b), &s, false, u64(last))
}

// Empty and nil slices are valid UTF-8.
@(test)
utf8_valid_empty :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect(t, k.utf8_valid(nil), "nil slice read as invalid UTF-8")
	empty: []u8
	testing.expect(t, k.utf8_valid(empty), "empty slice read as invalid UTF-8")
	buf: [1]u8
	testing.expect(t, k.utf8_valid(buf[:0]), "zero-length subslice read as invalid UTF-8")
}

// Runs `prev` through `utf8_next` and then stops on `next` at `last` with `high == true`.
@(enable_target_feature = FEATURES)
stop_after_block :: proc(prev, next: ^[64]u8, last: int) -> bool {
	s: k.Utf8_State
	high: bool
	pb := k.load(raw_data(prev[:]))
	k.utf8_next(T, pb, k.is_ascii(pb), &s, &high)
	nb := k.load(raw_data(next[:]))
	return k.utf8_stop(T, nb, k.is_ascii(nb), &s, high, u64(last))
}

// `utf8_stop` with `high == true` at `last == 0`: catches an open 2-, 3-, or 4-byte sequence from the prior block,
// and accepts a completed sequence, for both all-ASCII `next` and non-ASCII junk past `last`.
@(test)
utf8_stop_with_high_at_zero :: proc(t: ^testing.T) {
	testkit.deadline(t)
	open_tails := [][]u8{
		{0xc2},
		{0xe2},
		{0xe2, 0x82},
		{0xf0},
		{0xf0, 0x9f},
		{0xf0, 0x9f, 0x9a},
	}
	for tail in open_tails {
		prev: [64]u8
		for &b in prev {
			b = 'a'
		}
		copy(prev[64 - len(tail):], tail)
		for ascii in ([2]bool{true, false}) {
			next: [64]u8
			for &b in next {
				b = 'a'
			}
			next[0] = '"'
			if !ascii {
				next[1] = 0xff
				next[2] = 0x80
			}
			testing.expectf(t, !stop_after_block(&prev, &next, 0), "open tail % x, ascii %v: passed", tail, ascii)
		}
	}
	closed_tails := [][]u8{
		{0xc3, 0xa9},
		{0xe2, 0x82, 0xac},
		{0xf0, 0x9f, 0x9a, 0x80},
	}
	for tail in closed_tails {
		prev: [64]u8
		for &b in prev {
			b = 'a'
		}
		copy(prev[64 - len(tail):], tail)
		for ascii in ([2]bool{true, false}) {
			next: [64]u8
			for &b in next {
				b = 'a'
			}
			next[0] = '"'
			if !ascii {
				next[1] = 0xff
				next[2] = 0xc0
			}
			testing.expectf(t, stop_after_block(&prev, &next, 0), "closed tail % x, ascii %v: failed", tail, ascii)
		}
	}
}

// `utf8_stop` checks the bytes up to its stop and none past it, though they share the register: random text with a
// stop at each place, then bytes that are no UTF-8, or begin or continue a sequence, right after it.
@(test)
utf8_stop_ignores_bytes_past_the_stop :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 23)
	chars := []rune{'a', 0x80, 0x7ff, 0x800, 0xffff, 0x10000, 0x10ffff}
	junk := []u8{0xff, 0x80, 0xc0, 0xc3, 0xe2, 0xf5, 0xed, 0xa0, 0xf4}
	buf: [64]u8
	for _ in 0 ..< testkit.rounds(4000) {
		for i := 0; i < len(buf); {
			bytes, size := utf8.encode_rune(rand.choice(chars))
			size = min(size, len(buf) - i)
			copy(buf[i:], bytes[:size])
			i += size
		}
		last := rand.int_max(len(buf))
		for &b in buf[last + 1:] {
			b = rand.choice(junk)
		}
		// A fault in the stop byte itself shows only once a byte follows it, so the damage lies before it.
		for _ in 0 ..< rand.int_max(2) {
			if last > 0 {
				buf[rand.int_max(last)] = u8(rand.int_max(256))
			}
		}
		want := reference_clean(buf[:last + 1])
		testing.expectf(t, stop_clean(&buf, last) == want, "last %d: % x, want %v", last, buf, want)
	}
}

// A valid string followed in its register by bytes that are no UTF-8, as in a JSONC comment after a string.
@(test)
utf8_stop_after_a_quote :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for last in 0 ..< 63 {
		for tail in ([]string{"\xff", "\xc3", "\x80\x80", "\xe2\x82", "\xed\xa0\x80", "\xc3\xa9\xff"}) {
			buf: [64]u8
			for &b in buf {
				b = 'a'
			}
			copy(buf[last + 1:], transmute([]u8)tail)
			testing.expectf(t, stop_clean(&buf, last), "last %d, tail % x", last, transmute([]u8)tail)
		}
	}
}

// Checks `ascii_prefix` across empty/nil slices, all lengths 1..35 and >64B,
// full ASCII range (0x00..0x7F), single non-ASCII bytes at every offset, and multiple non-ASCII bytes.
@(test)
ascii_prefix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, k.ascii_prefix(nil), 0)
	empty: []u8
	testing.expect_value(t, k.ascii_prefix(empty), 0)

	lengths := [?]int{
		0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
		16, 17, 18, 23, 24, 25, 30, 31, 32, 33, 35,
		63, 64, 65, 79, 80, 127, 128, 129, 200,
	}
	buf: [200]u8
	for n in lengths {
		for i in 0 ..< n {
			buf[i] = u8(i & 0x7F)
		}
		s := buf[:n]
		testing.expectf(t, k.ascii_prefix(s) == n, "all-ascii len=%d: got %d", n, k.ascii_prefix(s))

		for pos in 0 ..< n {
			saved := s[pos]
			for bad in ([?]u8{0x80, 0xC3, 0xFF}) {
				s[pos] = bad
				testing.expectf(t, k.ascii_prefix(s) == pos, "len=%d pos=%d bad=0x%02x: got %d", n, pos, bad, k.ascii_prefix(s))
			}
			// Second non-ASCII byte later must still return the first offset.
			if pos + 5 < n {
				saved2 := s[pos + 5]
				s[pos] = 0x80
				s[pos + 5] = 0xFF
				testing.expectf(t, k.ascii_prefix(s) == pos, "two-bad len=%d pos=%d: got %d", n, pos, k.ascii_prefix(s))
				s[pos + 5] = saved2
			}
			s[pos] = saved
		}
	}
}

// Checks `utf8_valid` (both `(ok, ascii)` and `#optional_ok`) across empty/nil, 1..35B, >64B, ASCII, and UTF-8 at every offset.
@(test)
utf8_valid_every_length_and_offset :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ok0, a0 := k.utf8_valid(nil)
	testing.expect(t, a0 && ok0)
	empty: []u8
	ok1, a1 := k.utf8_valid(empty)
	testing.expect(t, a1 && ok1)

	lengths := [?]int{
		1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
		16, 17, 18, 23, 24, 25, 30, 31, 32, 33, 35,
		63, 64, 65, 80, 127, 128, 129, 200,
	}
	valid_seqs := [?][]u8{
		{0xC3, 0xA9},             // U+00E9
		{0xE2, 0x82, 0xAC},       // U+20AC
		{0xF0, 0x9F, 0x9A, 0x80}, // U+1F680
	}
	invalid_seqs := [?][]u8{
		{0x80},                   // stray continuation
		{0xFF},                   // invalid lead
		{0xC3},                   // truncated 2-byte
		{0xC3, 'a'},              // broken 2-byte
		{0xE2, 0x82},             // truncated 3-byte
		{0xED, 0xA0, 0x80},       // UTF-16 surrogate
		{0xF0, 0x9F, 0x9A},       // truncated 4-byte
		{0xF4, 0x90, 0x80, 0x80}, // > U+10FFFF
	}

	buf: [200]u8
	for n in lengths {
		for i in 0 ..< n {
			buf[i] = u8('a' + (i % 26))
		}
		s := buf[:n]
		ok, ascii := k.utf8_valid(s)
		testing.expectf(t, ascii && ok, "all-ascii len=%d: got (%v, %v)", n, ok, ascii)
		testing.expectf(t, k.utf8_valid(s), "all-ascii len=%d: utf8_valid false", n)

		for seq in valid_seqs {
			if len(seq) > n {
				continue
			}
			for pos in 0 ..= n - len(seq) {
				copy(s[pos:], seq)
				v, a := k.utf8_valid(s)
				testing.expectf(t, !a && v, "valid seq % x len=%d pos=%d: got (%v, %v)", seq, n, pos, v, a)
				testing.expectf(t, k.utf8_valid(s), "valid seq % x len=%d pos=%d: utf8_valid false", seq, n, pos)
				for j in 0 ..< len(seq) {
					s[pos + j] = u8('a' + ((pos + j) % 26))
				}
			}
		}

		for seq in invalid_seqs {
			if len(seq) > n {
				continue
			}
			for pos in 0 ..= n - len(seq) {
				copy(s[pos:], seq)
				v, a := k.utf8_valid(s)
				testing.expectf(t, !a && !v, "invalid seq % x len=%d pos=%d: got (%v, %v)", seq, n, pos, v, a)
				testing.expectf(t, !k.utf8_valid(s), "invalid seq % x len=%d pos=%d: utf8_valid true", seq, n, pos)
				for j in 0 ..< len(seq) {
					s[pos + j] = u8('a' + ((pos + j) % 26))
				}
			}
		}
	}
}

// Checks `utf8_step` directly on valid boundaries, invalid leads, overlongs, surrogates, > U+10FFFF,
// truncated prefixes, and Unicode Table 3-7 maximal ill-formed subparts.
@(test)
utf8_step_every_boundary :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		bytes: []u8,
		step:  k.Utf8_Step,
		adv:   int,
	}
	cases := [?]Case{
		// Valid boundaries (2, 3, 4 bytes) with trailing bytes untouched.
		{{0xC2, 0x80, 'x'}, .Ok, 2},
		{{0xDF, 0xBF, 'x'}, .Ok, 2},
		{{0xE0, 0xA0, 0x80, 'x'}, .Ok, 3},
		{{0xED, 0x9F, 0xBF, 'x'}, .Ok, 3},
		{{0xEE, 0x80, 0x80, 'x'}, .Ok, 3},
		{{0xEF, 0xBF, 0xBF, 'x'}, .Ok, 3},
		{{0xF0, 0x90, 0x80, 0x80, 'x'}, .Ok, 4},
		{{0xF4, 0x8F, 0xBF, 0xBF, 'x'}, .Ok, 4},
		// Invalid single lead/continuation bytes.
		{{0x80}, .Ill, 1},
		{{0xBF}, .Ill, 1},
		{{0xC0, 0x80}, .Ill, 1},
		{{0xC1, 0xBF}, .Ill, 1},
		{{0xF5, 0x80, 0x80, 0x80}, .Ill, 1},
		{{0xFF}, .Ill, 1},
		// Second-byte range violations (overlong, surrogate, > U+10FFFF) advance by 1 (maximal subpart).
		{{0xE0, 0x9F, 0x80}, .Ill, 1},
		{{0xED, 0xA0, 0x80}, .Ill, 1},
		{{0xF0, 0x8F, 0x80, 0x80}, .Ill, 1},
		{{0xF4, 0x90, 0x80, 0x80}, .Ill, 1},
		// Valid prefix followed by non-continuation advances past the valid prefix only.
		{{0xC2, 'a'}, .Ill, 1},
		{{0xE1, 0x80, 'a'}, .Ill, 2},
		{{0xF0, 0x90, 0x80, 'a'}, .Ill, 3},
		// Truncated valid prefixes return `.Truncated` pointing to `end`.
		{{0xC2}, .Truncated, 1},
		{{0xE0}, .Truncated, 1},
		{{0xE0, 0xA0}, .Truncated, 2},
		{{0xF0}, .Truncated, 1},
		{{0xF0, 0x90}, .Truncated, 2},
		{{0xF0, 0x90, 0x80}, .Truncated, 3},
		// Truncated invalid second byte is `.Ill`, not `.Truncated`.
		{{0xE0, 0x80}, .Ill, 1},
		{{0xED, 0xA0}, .Ill, 1},
		{{0xF0, 0x80}, .Ill, 1},
		{{0xF4, 0x90}, .Ill, 1},
	}
	for tc in cases {
		p := raw_data(tc.bytes)
		q, step := k.utf8_step(p, p[len(tc.bytes):])
		adv := intrinsics.ptr_sub(q, p)
		testing.expectf(t, step == tc.step && adv == tc.adv, "% x: got (%v, %d), want (%v, %d)", tc.bytes, step, adv, tc.step, tc.adv)
	}
}

when ODIN_ARCH == .amd64 {
	when T == .V3 {
		@(test, enable_target_feature = FEATURES)
		utf8_window32_boundaries :: proc(t: ^testing.T) {
			testkit.deadline(t)
			check := proc(t: ^testing.T, buf: ^[32]u8) {
				v := transmute(#simd[32]u8)buf^
				got := k.all_zero(k.utf8_window32(T, v))
				want := utf8.valid_string(string(buf[:]))
				testing.expectf(t, got == want, "utf8_window32 % x: got %v, want %v", buf^, got, want)
			}
			// Valid sequences crossing the 16-byte lane boundary (offsets 14, 15, 16) with trailing zero padding.
			valid_seqs := [?][]u8{{0xC3, 0xA9}, {0xE2, 0x82, 0xAC}, {0xF0, 0x9F, 0x98, 0x80}}
			for seq in valid_seqs {
				for pos in ([?]int{0, 14, 15, 16, 27}) {
					buf: [32]u8
					for i in 0 ..< pos {
						buf[i] = 'a'
					}
					copy(buf[pos:], seq)
					check(t, &buf)
				}
			}
			// Invalid sequences & truncated leads before zero padding.
			bad_seqs := [?][]u8{{0x80}, {0xC0, 0x80}, {0xED, 0xA0, 0x80}, {0xF4, 0x90, 0x80, 0x80}, {0xE2, 0x82}}
			for seq in bad_seqs {
				for pos in ([?]int{0, 14, 15, 16, 28}) {
					buf: [32]u8
					for i in 0 ..< pos {
						buf[i] = 'a'
					}
					copy(buf[pos:], seq)
					check(t, &buf)
				}
			}
		}
	}
}
