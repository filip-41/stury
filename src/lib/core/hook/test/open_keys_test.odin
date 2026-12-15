package hook_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

@(private = "file")
test_bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	if t.kind == .String && t.lo > 0 && src[t.lo - 1] == '"' {
		return 1, 1
	}
	return 0, 0
}

// Decodes `\x` escapes by stripping `\` (so `a\b` decodes to `ab`), and normalizes `0x10` == `16` for `.Number`.
@(private = "file")
test_decode_bytes :: proc "contextless" (src: []u8, t: tape.Token, buf: []u8) -> []u8 {
	raw := src[t.lo:][:t.n]
	if t.kind == .Number {
		if string(raw) == "0x10" {
			buf[0], buf[1] = '1', '6'
			return buf[:2]
		}
		n := min(len(raw), len(buf))
		for i in 0 ..< n {
			buf[i] = raw[i]
		}
		return buf[:n]
	}
	if t.spelling & tape.SPELLING_DECODE == 0 {
		n := min(len(raw), len(buf))
		for i in 0 ..< n {
			buf[i] = raw[i]
		}
		return buf[:n]
	}
	out := 0
	for i := 0; i < len(raw) && out < len(buf); i += 1 {
		if raw[i] == '\\' && i + 1 < len(raw) {
			i += 1
		}
		buf[out] = raw[i]
		out += 1
	}
	return buf[:out]
}

@(private = "file")
test_same_text :: proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
	abuf, bbuf: [64]u8 = ---, ---
	as := test_decode_bytes(src, a, abuf[:])
	bs := test_decode_bytes(other, b, bbuf[:])
	return string(as) == string(bs)
}

@(private = "file")
test_key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	buf: [64]u8 = ---
	return tape.text_hash(test_decode_bytes(src, t, buf[:]), seed)
}

@(private = "file", rodata)
TEST_FMT := tape.Format{
	name      = "test",
	bounds    = test_bounds,
	same_text = test_same_text,
	key_hash  = test_key_hash,
}

@(private = "file")
key_tok :: proc(lo, n: u64, kind: tape.Kind = .String, spelling: u16 = 0) -> tape.Token {
	return {lo = lo, n = u32(n), kind = kind, role = .Key, spelling = spelling}
}

@(private = "file")
obj_tok :: proc(lo: u64) -> tape.Token {
	return {lo = lo, kind = .Object, role = .Value}
}

@(private = "file")
arr_tok :: proc(lo: u64) -> tape.Token {
	return {lo = lo, kind = .Array, role = .Value}
}

@(private = "file")
end_tok :: proc(lo: u64) -> tape.Token {
	return {lo = lo, kind = .End, role = .Value}
}

@(test)
key_mask_matches_expected_key_bits :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ek := hook.expected_key("name")
	plain := key_tok(1, 4)
	decoded := key_tok(1, 4, .String, tape.SPELLING_DECODE)
	styled := key_tok(1, 4, .String, u16(1) << 11)
	testing.expect(t, (transmute([2]u64)plain)[1] & hook.KEY_MASK == ek.word)
	testing.expect(t, (transmute([2]u64)styled)[1] & hook.KEY_MASK == ek.word)
	testing.expect(t, (transmute([2]u64)decoded)[1] & hook.KEY_MASK != ek.word)
}

@(test)
open_keys_small_nested_and_earliest_repeat :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Zero-initialized destroy and double destroy are safe no-ops.
	empty: hook.Open_Keys
	hook.open_keys_destroy(&empty)
	hook.open_keys_destroy(&empty)

	// Nested objects: outer duplicate at offset 8 (closing second) beats inner duplicate at offset 21 (closing first).
	//                012345678901234567890123456
	src := transmute([]u8)string(`{"a":1,"a":{"x":1,"x":2}}`)
	room: [hook.OPEN_KEYS_INLINE]hook.Open_Key = ---
	ok: hook.Open_Keys
	ctx := context
	hook.open_keys_init(&ok, room[:], src, &TEST_FMT, mem.nil_allocator(), &ctx)
	defer hook.open_keys_destroy(&ok)

	hook.open_keys_token(&ok, obj_tok(0))
	hook.open_keys_token(&ok, key_tok(2, 1)) // "a" at quote 1
	hook.open_keys_token(&ok, key_tok(8, 1)) // "a" at quote 7 (duplicate!)
	hook.open_keys_token(&ok, obj_tok(11))
	hook.open_keys_token(&ok, key_tok(13, 1)) // "x" at quote 12
	hook.open_keys_token(&ok, key_tok(19, 1)) // "x" at quote 18 (duplicate!)
	hook.open_keys_token(&ok, end_tok(23))    // closes inner -> repeat = 18
	testing.expect_value(t, ok.repeat, u64(18))
	testing.expect_value(t, ok.depth, u32(1))
	hook.open_keys_token(&ok, end_tok(24))    // closes outer -> repeat = min(18, 7) = 7
	testing.expect_value(t, ok.repeat, u64(7))
	testing.expect_value(t, ok.depth, u32(0))
	testing.expect_value(t, ok.refused, nil)

	// Arrays between objects do not disrupt outer keys.
	//                01234567890123456789
	src2 := transmute([]u8)string(`{"a":[{"b":1}],"c":2}`)
	hook.open_keys_destroy(&ok)
	hook.open_keys_init(&ok, room[:], src2, &TEST_FMT, mem.nil_allocator(), &ctx)
	hook.open_keys_token(&ok, obj_tok(0))
	hook.open_keys_token(&ok, key_tok(2, 1))
	hook.open_keys_token(&ok, arr_tok(5))
	hook.open_keys_token(&ok, obj_tok(6))
	hook.open_keys_token(&ok, key_tok(8, 1))
	hook.open_keys_token(&ok, end_tok(12))
	hook.open_keys_token(&ok, end_tok(13))
	hook.open_keys_token(&ok, key_tok(16, 1))
	hook.open_keys_token(&ok, end_tok(20))
	testing.expect_value(t, ok.repeat, hook.NO_REPEAT)
	testing.expect_value(t, ok.refused, nil)

	// Unclosed objects are judged by `open_keys_finish` (e.g. walk fault after duplicate).
	hook.open_keys_destroy(&ok)
	hook.open_keys_init(&ok, room[:], src, &TEST_FMT, mem.nil_allocator(), &ctx)
	hook.open_keys_token(&ok, obj_tok(0))
	hook.open_keys_token(&ok, key_tok(2, 1))
	hook.open_keys_token(&ok, key_tok(8, 1))
	hook.open_keys_token(&ok, obj_tok(11))
	hook.open_keys_token(&ok, key_tok(13, 1))
	hook.open_keys_finish(&ok)
	testing.expect_value(t, ok.repeat, u64(7))
	testing.expect_value(t, ok.refused, nil)
}

@(test)
open_keys_decoded_and_typed_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Escaped `"a\b"` matches plain `"ab"`, while `.Number` `1` and `.String` `"1"` stay distinct,
	// and `.Number` `0x10` matches `.Number` `16`.
	//                012345678901234567890123456789012345
	src := transmute([]u8)string(`{"ab":1,"1":2,1:3,"a\b":4,0x10:5,16:6}`)
	room: [hook.OPEN_KEYS_INLINE]hook.Open_Key = ---
	ok: hook.Open_Keys
	ctx := context
	hook.open_keys_init(&ok, room[:], src, &TEST_FMT, context.allocator, &ctx)
	defer hook.open_keys_destroy(&ok)

	// `"1"` vs `1`: distinct kinds -> no duplicate.
	hook.open_keys_open(&ok)
	hook.open_keys_key(&ok, key_tok(9, 1, .String))  // "1"
	hook.open_keys_key(&ok, key_tok(14, 1, .Number)) // 1
	hook.open_keys_close(&ok)
	testing.expect_value(t, ok.repeat, hook.NO_REPEAT)

	// `"ab"` vs `"a\b"` (decoded) -> duplicate at quote 18.
	hook.open_keys_destroy(&ok)
	hook.open_keys_init(&ok, room[:], src, &TEST_FMT, context.allocator, &ctx)
	hook.open_keys_open(&ok)
	hook.open_keys_key(&ok, key_tok(2, 2, .String))
	hook.open_keys_key(&ok, key_tok(19, 3, .String, tape.SPELLING_DECODE))
	hook.open_keys_close(&ok)
	testing.expect_value(t, ok.repeat, u64(18))

	// `0x10` vs `16` (both `.Number`) -> duplicate at offset 33.
	hook.open_keys_destroy(&ok)
	hook.open_keys_init(&ok, room[:], src, &TEST_FMT, context.allocator, &ctx)
	hook.open_keys_open(&ok)
	hook.open_keys_key(&ok, key_tok(26, 4, .Number))
	hook.open_keys_key(&ok, key_tok(33, 2, .Number))
	hook.open_keys_close(&ok)
	testing.expect_value(t, ok.repeat, u64(33))
}

@(test)
open_keys_large_object_spills_and_frees_cleanly :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a 100-key object (> 64 inline room, > 128 inline hash slots -> heap spill for both room and slots).
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	toks := make([dynamic]tape.Token)
	defer delete(toks)
	strings.write_byte(&sb, '{')
	for i in 0 ..< 100 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		strings.write_byte(&sb, '"')
		lo := u64(strings.builder_len(sb))
		fmt.sbprintf(&sb, "key_%03d", i)
		n := u64(strings.builder_len(sb)) - lo
		strings.write_string(&sb, `":1`)
		append(&toks, key_tok(lo, n))
	}
	// Add one duplicate of key_010 at the end.
	strings.write_string(&sb, `,"`)
	dup_lo := u64(strings.builder_len(sb))
	strings.write_string(&sb, `key_010":2}`)
	dup_tok := key_tok(dup_lo, 7)

	src := transmute([]u8)strings.to_string(sb)
	m := hook.Memory_Budget{backing = context.allocator, limit = 1 << 20}
	a := hook.memory_budget(&m)

	// 1. All 100 distinct keys -> NO_REPEAT, and all heap allocations freed cleanly.
	room: [hook.OPEN_KEYS_INLINE]hook.Open_Key = ---
	ok: hook.Open_Keys
	ctx := context
	hook.open_keys_init(&ok, room[:], src, &TEST_FMT, a, &ctx)
	hook.open_keys_open(&ok)
	for tk in toks {
		hook.open_keys_key(&ok, tk)
	}
	hook.open_keys_close(&ok)
	testing.expect_value(t, ok.refused, nil)
	testing.expect_value(t, ok.repeat, hook.NO_REPEAT)
	testing.expect(t, ok.held > ok.inline) // proved room spilled to heap

	// 2. Reuse after `open_keys_destroy` and `open_keys_init` with duplicate at end -> catches exact quote offset.
	hook.open_keys_destroy(&ok)
	hook.open_keys_init(&ok, room[:], src, &TEST_FMT, a, &ctx)
	hook.open_keys_open(&ok)
	for tk in toks {
		hook.open_keys_key(&ok, tk)
	}
	hook.open_keys_key(&ok, dup_tok)
	hook.open_keys_close(&ok)
	testing.expect_value(t, ok.refused, nil)
	testing.expect_value(t, ok.repeat, dup_lo - 1)
	hook.open_keys_destroy(&ok)
	testing.expect_value(t, m.held, u64(0))

	// 3. Nil inline room allocates from heap on first key and frees cleanly.
	ok_nil: hook.Open_Keys
	hook.open_keys_init(&ok_nil, nil, src, &TEST_FMT, a, &ctx)
	hook.open_keys_open(&ok_nil)
	hook.open_keys_key(&ok_nil, toks[0])
	hook.open_keys_key(&ok_nil, toks[1])
	hook.open_keys_close(&ok_nil)
	testing.expect_value(t, ok_nil.refused, nil)
	testing.expect_value(t, ok_nil.repeat, hook.NO_REPEAT)
	hook.open_keys_destroy(&ok_nil)
	testing.expect_value(t, m.held, u64(0))
}

@(test)
open_keys_oom_sets_refused_and_beats_repeat :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build 70 distinct keys (> 64 inline room, also > 64 keys so slots need 256 > 128 inline slots).
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	toks := make([dynamic]tape.Token)
	defer delete(toks)
	for i in 0 ..< 70 {
		lo := u64(strings.builder_len(sb))
		fmt.sbprintf(&sb, "k%03d", i)
		append(&toks, key_tok(lo, 4))
	}
	src := transmute([]u8)strings.to_string(sb)
	ctx := context

	// 1. Spill of `room` with `mem.nil_allocator()` sets `refused = .Out_Of_Memory`.
	{
		small_room: [4]hook.Open_Key = ---
		ok: hook.Open_Keys
		hook.open_keys_init(&ok, small_room[:], src, &TEST_FMT, mem.nil_allocator(), &ctx)
		defer hook.open_keys_destroy(&ok)
		hook.open_keys_open(&ok)
		for i in 0 ..< 5 {
			hook.open_keys_key(&ok, toks[i])
		}
		testing.expect_value(t, ok.refused, runtime.Allocator_Error.Out_Of_Memory)
	}

	// 2. Nil inline room with `runtime.Allocator{}` sets `refused = .Out_Of_Memory`.
	{
		ok: hook.Open_Keys
		hook.open_keys_init(&ok, nil, src, &TEST_FMT, runtime.Allocator{}, &ctx)
		defer hook.open_keys_destroy(&ok)
		hook.open_keys_open(&ok)
		hook.open_keys_key(&ok, toks[0])
		testing.expect_value(t, ok.refused, runtime.Allocator_Error.Out_Of_Memory)
	}

	// 3. Spill of hash `slots` (> 64 keys in inline room of 70) with `mem.nil_allocator()` sets `refused`
	//    instead of silently accepting duplicates, AND preserves `refused` even when an inner object already
	//    recorded a duplicate in `repeat`.
	{
		wide_room: [80]hook.Open_Key = ---
		ok: hook.Open_Keys
		hook.open_keys_init(&ok, wide_room[:], src, &TEST_FMT, mem.nil_allocator(), &ctx)
		defer hook.open_keys_destroy(&ok)

		hook.open_keys_open(&ok)
		for tk in toks {
			hook.open_keys_key(&ok, tk)
		}
		// Inner object with a duplicate sets `ok.repeat`.
		hook.open_keys_open(&ok)
		hook.open_keys_key(&ok, toks[0])
		hook.open_keys_key(&ok, toks[0])
		hook.open_keys_close(&ok)
		testing.expect_value(t, ok.refused, nil)
		testing.expect(t, ok.repeat != hook.NO_REPEAT)

		// Closing the outer 70-key object needs 256 u32 slots (> 128 inline) -> hits `nil_allocator()` -> `refused`.
		hook.open_keys_close(&ok)
		testing.expect_value(t, ok.refused, runtime.Allocator_Error.Out_Of_Memory)
	}
}

// Verifies overlapping-word key equality across all boundary lengths (0..33 B), single-key fast pop nesting,
// and `open_keys_check_open` with mixed plain and escaped keys.
@(test)
open_keys_length_boundaries_single_pop_and_check_open :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ctx := context
	room: [hook.OPEN_KEYS_INLINE]hook.Open_Key = ---

	// 1. Overlapping-word equality boundaries: equal vs differing at first, mid, and last byte.
	lengths := [?]int{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17, 24, 31, 32, 33}
	for n in lengths {
		buf := make([]u8, 2 * max(n, 1))
		defer delete(buf)
		for i in 0 ..< n {
			buf[i] = u8('a' + (i % 26))
			buf[n + i] = buf[i]
		}
		k0 := key_tok(0, u64(n))
		k1 := key_tok(u64(n), u64(n))

		// Equal keys must be flagged as duplicate.
		ok: hook.Open_Keys
		hook.open_keys_init(&ok, room[:], buf, &TEST_FMT, context.allocator, &ctx)
		hook.open_keys_open(&ok)
		hook.open_keys_key(&ok, k0)
		hook.open_keys_key(&ok, k1)
		hook.open_keys_close(&ok)
		testing.expect_value(t, ok.repeat, u64(n))
		hook.open_keys_destroy(&ok)

		// Keys differing at first, middle, or last byte must remain distinct.
		if n > 0 {
			for pos in ([?]int{0, n / 2, n - 1}) {
				saved := buf[n + pos]
				buf[n + pos] = 'Z'
				hook.open_keys_init(&ok, room[:], buf, &TEST_FMT, context.allocator, &ctx)
				hook.open_keys_open(&ok)
				hook.open_keys_key(&ok, k0)
				hook.open_keys_key(&ok, k1)
				hook.open_keys_close(&ok)
				testing.expect_value(t, ok.repeat, hook.NO_REPEAT)
				hook.open_keys_destroy(&ok)
				buf[n + pos] = saved
			}
		}
	}

	// 2. Nested 1-key objects exercise the inline 1-key pop without disrupting outer keys.
	src := transmute([]u8)string(`{"a":{"b":{"c":1}},"a":2}`)
	ok: hook.Open_Keys
	hook.open_keys_init(&ok, room[:], src, &TEST_FMT, mem.nil_allocator(), &ctx)
	defer hook.open_keys_destroy(&ok)
	hook.open_keys_open(&ok)
	hook.open_keys_key(&ok, key_tok(2, 1))  // outer "a"
	hook.open_keys_open(&ok)
	hook.open_keys_key(&ok, key_tok(7, 1))  // mid "b" (1 key)
	hook.open_keys_open(&ok)
	hook.open_keys_key(&ok, key_tok(12, 1)) // inner "c" (1 key)
	hook.open_keys_close(&ok)               // fast-pops "c"
	testing.expect_value(t, ok.n, 2)
	hook.open_keys_close(&ok)               // fast-pops "b"
	testing.expect_value(t, ok.n, 1)
	hook.open_keys_key(&ok, key_tok(20, 1)) // duplicate outer "a" at quote 19
	hook.open_keys_close(&ok)
	testing.expect_value(t, ok.n, 0)
	testing.expect_value(t, ok.repeat, u64(19))

	// 3. `open_keys_check_open` detects decoded duplicates without popping `k.room`.
	src_esc := transmute([]u8)string(`{"ab":1,"a\b":2}`)
	ok2: hook.Open_Keys
	hook.open_keys_init(&ok2, room[:], src_esc, &TEST_FMT, context.allocator, &ctx)
	defer hook.open_keys_destroy(&ok2)
	hook.open_keys_open(&ok2)
	hook.open_keys_key(&ok2, key_tok(2, 2, .String))
	hook.open_keys_key(&ok2, key_tok(9, 3, .String, tape.SPELLING_DECODE))
	hook.open_keys_check_open(&ok2)
	testing.expect_value(t, ok2.repeat, u64(8))
	testing.expect_value(t, ok2.n, 2)
}

@(test)
open_keys_seeded_hash_semantics :: proc(t: ^testing.T) {
	testkit.deadline(t)

	seeded_room :: proc "contextless" (src: []u8, tok: tape.Node, _: ^tape.Format_Ext) -> int {
		_ = src
		return int(tok.n)
	}
	seeded_decode :: proc "contextless" (src: []u8, tok: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
		raw := src[tok.lo:][:tok.n]
		if len(buf) < len(raw) {
			return "", false
		}
		out := 0
		for i := 0; i < len(raw); i += 1 {
			if raw[i] == '\\' && i + 1 < len(raw) {
				i += 1
			}
			buf[out] = raw[i]
			out += 1
		}
		return string(buf[:out]), true
	}
	seeded_same :: proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
		abuf, bbuf: [600]u8 = ---, ---
		as, aok := seeded_decode(src, a, abuf[:], nil)
		bs, bok := seeded_decode(other, b, bbuf[:], nil)
		return aok && bok && as == bs
	}
	seeded_key_hash :: proc "contextless" (src: []u8, tok: tape.Token, seed: u64 = 0) -> u32 {
		buf: [600]u8 = ---
		if s, ok := seeded_decode(src, tok, buf[:], nil); ok {
			return tape.text_hash(transmute([]u8)s, seed)
		}
		return tape.text_hash(src[tok.lo:][:tok.n], seed)
	}
	seeded_fmt := tape.Format{
		name      = "test-seeded",
		bounds    = test_bounds,
		decode    = seeded_decode,
		room      = seeded_room,
		same_text = seeded_same,
		key_hash  = seeded_key_hash,
	}

	for seed in ([]u64{0xCAFEBABE_12345678, tape.random_seed()}) {
		// Wide object (> 12 keys, hashed): plain + escaped duplicates and >512 B decoded key.
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '{')
		spans: [18][2]u64
		flags: [18]u16
		n := 0
		for i in 0 ..< 14 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			klo := u64(strings.builder_len(sb) + 1)
			fmt.sbprintf(&sb, `"k_%02d"`, i)
			khi := u64(strings.builder_len(sb) - 1)
			spans[n] = {klo, khi - klo}
			flags[n] = 0
			n += 1
			strings.write_string(&sb, ":1")
		}
		// Long (> 512 B) plain key followed by identical decoded key (trailing `\z` -> `z`).
		long_raw := strings.repeat("z", 540)
		defer delete(long_raw)
		strings.write_byte(&sb, ',')
		l1_lo := u64(strings.builder_len(sb) + 1)
		strings.write_string(&sb, `"`)
		strings.write_string(&sb, long_raw)
		strings.write_string(&sb, `"`)
		l1_hi := u64(strings.builder_len(sb) - 1)
		spans[n] = {l1_lo, l1_hi - l1_lo}
		flags[n] = 0
		n += 1
		strings.write_string(&sb, ":1,")

		l2_lo := u64(strings.builder_len(sb) + 1)
		strings.write_string(&sb, `"`)
		strings.write_string(&sb, long_raw[:539])
		strings.write_string(&sb, `\z"`)
		l2_hi := u64(strings.builder_len(sb) - 1)
		spans[n] = {l2_lo, l2_hi - l2_lo}
		flags[n] = tape.SPELLING_DECODE
		n += 1
		strings.write_string(&sb, ":2,")

		// Also verify plain `"k_05"` duplicates entry 5 even when hashed under non-zero seed.
		dup_lo := u64(strings.builder_len(sb) + 1)
		strings.write_string(&sb, `"k_05"`)
		dup_hi := u64(strings.builder_len(sb) - 1)
		spans[n] = {dup_lo, dup_hi - dup_lo}
		flags[n] = 0
		n += 1
		strings.write_string(&sb, ":3}")

		src := transmute([]u8)strings.to_string(sb)
		room: [32]hook.Open_Key
		ctx := runtime.default_context()
		ok: hook.Open_Keys
		hook.open_keys_init(&ok, room[:], src, &seeded_fmt, context.allocator, &ctx, seed)
		defer hook.open_keys_destroy(&ok)

		hook.open_keys_open(&ok)
		for i in 0 ..< 16 {
			hook.open_keys_key(&ok, key_tok(spans[i][0], spans[i][1], .String, flags[i]))
		}
		hook.open_keys_check_open(&ok)
		// Duplicate >512 B decoded key matches entry 14's plain key (`bounds` adjusts by opening `"` = -1).
		testing.expect_value(t, ok.repeat, u64(spans[15][0] - 1))
		testing.expect_value(t, ok.n, 16)

		// Also check plain duplicate `"k_05"` on a fresh Open_Keys without the >512 B duplicate masking it.
		ok_plain: hook.Open_Keys
		hook.open_keys_init(&ok_plain, room[:], src, &seeded_fmt, context.allocator, &ctx, seed)
		defer hook.open_keys_destroy(&ok_plain)
		hook.open_keys_open(&ok_plain)
		for i in 0 ..< 15 {
			hook.open_keys_key(&ok_plain, key_tok(spans[i][0], spans[i][1], .String, flags[i]))
		}
		hook.open_keys_key(&ok_plain, key_tok(spans[16][0], spans[16][1], .String, flags[16]))
		hook.open_keys_check_open(&ok_plain)
		testing.expect_value(t, ok_plain.repeat, u64(spans[16][0] - 1))
	}
}
