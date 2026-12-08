package spell_tests

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/base/spell"
import testkit "stury:testkit/util"

@(test)
pointer_split_decodes_tokens :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for tc in ([?]struct { ptr: string, want: []string }{
		{"", {}},
		{"/", {""}},
		{"//", {"", ""}},
		{"/a/b", {"a", "b"}},
		{"/a~1b/m~0n/0/~01/", {"a/b", "m~n", "0", "~1", ""}},
		{"/~01", {"~1"}},
		{"/~10", {"/0"}},
		{"/~0~1~0", {"~/~"}},
	}) {
		p, err := spell.pointer_split(tc.ptr, context.allocator)
		defer spell.pointer_destroy(p, context.allocator)
		testing.expect_value(t, err, spell.Pointer_Error.None)
		testing.expect_value(t, len(p.tokens), len(tc.want))
		for want, i in tc.want {
			testing.expect_value(t, p.tokens[i], want)
		}
	}
}

@(test)
pointer_split_borrows_plain_tokens :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ptr := "/plain/es~1c"
	p, err := spell.pointer_split(ptr, context.allocator)
	defer spell.pointer_destroy(p, context.allocator)
	testing.expect_value(t, err, spell.Pointer_Error.None)
	testing.expect(t, raw_data(p.tokens[0]) == raw_data(ptr)[1:])
	testing.expect_value(t, len(p.store), 4)
	testing.expect_value(t, p.tokens[1], "es/c")
	plain, _ := spell.pointer_split("/a/b", context.allocator)
	defer spell.pointer_destroy(plain, context.allocator)
	testing.expect_value(t, len(plain.store), 0)
}

@(test)
pointer_split_refuses_bad_pointers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for tc in ([?]struct { ptr: string, err: spell.Pointer_Error }{
		{"no-leading-slash", .Missing_Slash}, {"a/b", .Missing_Slash},
		{"/a~2b", .Bad_Escape}, {"/a~", .Bad_Escape}, {"/~/", .Bad_Escape}, {"/a~~0", .Bad_Escape}, {"/~", .Bad_Escape},
	}) {
		p, err := spell.pointer_split(tc.ptr, context.allocator)
		testing.expectf(t, err == tc.err && p.tokens == nil, "%q gave %v", tc.ptr, err)
	}
}

@(test)
pointer_split_holds_no_allocation_on_failure :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for bad in ([2]runtime.Allocator{mem.nil_allocator(), {}}) {
		p, err := spell.pointer_split("/a/b~1c", bad)
		testing.expect(t, err == .Out_Of_Memory && p.tokens == nil)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	// The first allocation succeeds and the second is refused with a short result.
	fail := Second_Refused{backing = mem.tracking_allocator(&track)}
	p, err := spell.pointer_split("/plain/es~1c", {second_refused, &fail})
	testing.expect(t, err == .Out_Of_Memory && p.tokens == nil)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(private = "file")
Second_Refused :: struct {
	backing: runtime.Allocator,
	calls:   int,
}

@(private = "file")
second_refused :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Second_Refused)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		s.calls += 1
		if s.calls == 2 {
			return nil, nil
		}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
pointer_split_deep_pointer :: proc(t: ^testing.T) {
	testkit.deadline(t)
	depth := 100_000
	ptr := strings.repeat("/x~1", depth, context.allocator)
	defer delete(ptr)
	p, err := spell.pointer_split(ptr, context.allocator)
	defer spell.pointer_destroy(p, context.allocator)
	testing.expect_value(t, err, spell.Pointer_Error.None)
	testing.expect_value(t, len(p.tokens), depth)
	testing.expect_value(t, p.tokens[depth - 1], "x/")
}

@(test)
array_index_is_strict :: proc(t: ^testing.T) {
	testkit.deadline(t)
	when size_of(int) == 8 {
		max_ok_tok, max_over_tok :: "9223372036854775807", "9223372036854775808"
	} else {
		max_ok_tok, max_over_tok :: "2147483647", "2147483648"
	}
	for tc in ([?]struct { tok: string, idx: int, dash, ok: bool }{
		{"-", 0, true, true}, {"0", 0, false, true}, {"17", 17, false, true}, {"42", 42, false, true},
		{max_ok_tok, max(int), false, true},
		{"00", 0, false, false}, {"01", 0, false, false}, {"-1", 0, false, false}, {"+1", 0, false, false},
		{"1a", 0, false, false}, {"", 0, false, false}, {"--", 0, false, false},
		{max_over_tok, 0, false, false}, {"99999999999999999999", 0, false, false},
	}) {
		idx, dash, ok := spell.array_index(tc.tok)
		testing.expectf(t, ok == tc.ok && (!ok || (idx == tc.idx && dash == tc.dash)), "array_index(%q)", tc.tok)
	}
}

@(test)
token_escape_and_len :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [32]u8
	for tc in ([?]struct { raw, want: string }{
		{"", ""},
		{"plain", "plain"},
		{"a/b", "a~1b"},
		{"m~n", "m~0n"},
		{"~/~/", "~0~1~0~1"},
	}) {
		testing.expect_value(t, spell.token_escaped_len(tc.raw), len(tc.want))
		w := spell.token_escape(buf[:], tc.raw)
		testing.expect_value(t, string(buf[:w]), tc.want)
	}
}

@(test)
residue_hash_agrees_across_spellings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, spell.decimal_hash("18446744073709551616"), spell.integral_double_hash(18446744073709551616.0))
	testing.expect_value(t, spell.decimal_hash("-18446744073709551616"), spell.integral_double_hash(-18446744073709551616.0))
	testing.expect_value(t, spell.decimal_hash("00018446744073709551616"), spell.decimal_hash("18446744073709551616"))
	testing.expect_value(t, spell.decimal_hash("18446744073709551615"), spell.residue_hash(false, spell.residue(u128(max(u64)))))
	testing.expect_value(t, spell.decimal_hash("-0"), spell.decimal_hash("0"))
	// 2^122 == 1 mod (2^61 - 1) and 2^64 == 8 mod (2^61 - 1).
	testing.expect_value(t, spell.integral_double_hash(f64(1 << 64)), spell.residue_hash(false, 8))
	testing.expect_value(t, spell.integral_double_hash(-f64(1 << 64)), spell.residue_hash(true, 8))
	// 2^122: exp = 122 - 52 = 70, 70 % 61 = 9, m = 2^52 => 2^61 ≡ 1 (mod 2^61 - 1).
	two122 := transmute(f64)(u64(1023 + 122) << 52)
	testing.expect_value(t, spell.integral_double_hash(two122), spell.residue_hash(false, 1))
	// Full u128 domain for `residue`: values >= 2^122 + 2^61 - 1 must still reduce below 2^61 - 1.
	mod :: u128((u64(1) << 61) - 1)
	for v in ([?]u128{
		(u128(1) << 122) + mod,
		(u128(1) << 122) + mod + 1,
		(u128(1) << 126) - 1,
		max(u128) - 1,
		max(u128),
	}) {
		testing.expect_value(t, spell.residue(v), u64(v % mod))
	}
}
