package tape_test

import "base:runtime"
import "core:testing"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

// The elements of an array of `count` the slice `s` takes, by the definition the rule gives: from `lo` up to `hi`, each
// counted from the end when negative and held to the array, and the first `limit` of them.
slice_elements :: proc(s: tape.Slice, count: int) -> (taken: [dynamic]int) {
	taken.allocator = context.temp_allocator
	from := int(s.lo) + count if s.lo < 0 else int(s.lo)
	from = max(from, 0)
	to := count
	if hi, bounded := s.hi.?; bounded {
		to = int(hi) + count if hi < 0 else min(int(hi), count)
	}
	for e in from ..< to {
		if s.limit > 0 && len(taken) == int(s.limit) {
			break
		}
		append(&taken, e)
	}
	return
}

slices :: proc() -> (all: [dynamic]tape.Slice) {
	all.allocator = context.temp_allocator
	for lo in -4 ..= 4 {
		for hi in -4 ..= 5 {
			for limit in 0 ..= 3 {
				append(&all, tape.Slice{i32(lo), nil if hi == 5 else Maybe(i32)(i32(hi)), i32(limit)})
			}
		}
	}
	return
}

// `slice_cut` is `max(u64)` for a slice counted from the end, and else the index past the last element any array
// gives, the one past the slice's last element when it takes any.
@(test)
slice_cuts_past_its_last_element :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for s in slices() {
		cut := tape.slice_cut(s)
		hi, bounded := s.hi.?
		if s.lo < 0 || bounded && hi < 0 {
			testing.expectf(t, cut == max(u64), "%v: %d", s, cut)
			continue
		}
		last := -1
		taken := slice_elements(s, 200)
		for k in taken {
			if k < 64 {
				last = max(last, k)
			}
			testing.expectf(t, u64(k) < cut, "%v cut at %d takes %d", s, cut, k)
		}
		if last >= 0 && last < 63 {
			testing.expectf(t, cut == u64(last + 1), "%v takes up to %d, cut at %d", s, last, cut)
		}
		if last == 63 {
			testing.expectf(t, cut == max(u64), "%v takes every element, cut at %d", s, cut)
		}
	}
}

@(test)
step_refused_matches_scalar_kinds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for kind in tape.Kind.Null ..= tape.Kind.Object {
		testing.expect_value(t, tape.step_refused(kind), tape.Presence.Missing if kind == .Null else .Wrong_Kind)
	}
}

@(test)
indexes_count_from_either_end :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for count in u64(0) ..= 4 {
		for i in i64(-6) ..= 6 {
			at, ok := tape.index_in(i, count)
			want := i >= 0 && u64(i) < count || i < 0 && u64(-i) <= count
			testing.expectf(t, ok == want, "%d of %d: %v", i, count, ok)
			if ok {
				testing.expectf(t, at == (u64(i) if i >= 0 else count - u64(-i)), "%d of %d: %d", i, count, at)
			}
		}
	}
}

// `read_dups`, `path_settles`, and `path_final` across duplicate policies.
@(test)
read_dups_and_path_depths :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for dups in tape.Duplicates.Default ..= tape.Duplicates.Group {
		for own in tape.Duplicates.Last ..= tape.Duplicates.Group {
			f := tape.Format{dups = own}
			want := own if dups == .Default else dups
			if want == .All || want == .Refuse {
				want = .Last
			}
			testing.expectf(t, tape.read_dups(&f, dups) == want, "%v under a format of %v: %v", dups, own, tape.read_dups(&f, dups))
		}
	}
	d, _ := tape.demand_of({{tape.Index(0), tape.Name("a"), tape.All{}, tape.Index(-1)}}, allocator = context.temp_allocator)
	x := d.paths[0]
	testing.expect_value(t, tape.path_settles(x, .First), 2)
	testing.expect_value(t, tape.path_settles(x, .Last), 1)
	testing.expect_value(t, tape.path_settles(x, .Group), 1)
	testing.expect_value(t, tape.path_final(x, .Last), 1)
	testing.expect_value(t, tape.path_final(x, .First), 3)
	testing.expect_value(t, tape.path_final(x, .Group), 3)
}

// A key is a name when its text is, whichever byte of a name of any length differs, and its kind is a scalar's.
@(test)
key_names_compare_every_byte :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	f := tape.Format{same_text = twice_same}
	for n in 0 ..= 40 {
		name := make([]u8, n, context.temp_allocator)
		for &b, i in name {
			b = u8('a' + i % 26)
		}
		// The key sits in the middle of a longer text, so a compare reading past its span finds other bytes.
		src := make([]u8, n + 20, context.temp_allocator)
		for &b in src {
			b = 'z'
		}
		key := tape.Token{lo = 10, n = u32(n), kind = .String}
		for differs in -1 ..< n {
			copy(src[10:], name)
			if differs >= 0 {
				src[10 + differs] ~= 1
			}
			testing.expectf(t, tape.key_names(&f, src, key, string(name)) == (differs < 0), "%q, byte %d of %d differs", name, differs, n)
		}
		copy(src[10:], name)
		longer := tape.Token{lo = 10, n = u32(n + 1), kind = .String}
		testing.expectf(t, !tape.key_names(&f, src, longer, string(name)), "%q read as a name one byte longer", name)
		if n > 0 {
			shorter := tape.Token{lo = 10, n = u32(n - 1), kind = .String}
			testing.expectf(t, !tape.key_names(&f, src, shorter, string(name)), "%q read as a name one byte shorter", name)
		}
		testing.expect(t, !tape.key_names(&f, src, {lo = 10, n = u32(n), kind = .Array}, string(name)))
	}
}

@(test)
keys_are_one_by_kind_and_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	f := tape.Format{same_text = twice_same}
	src := transmute([]u8)string("abcdefgh abcdefgh abcdefgx")
	a := tape.Token{lo = 0, n = 8, kind = .String}
	testing.expect(t, tape.same_keys(&f, src, a, src, {lo = 9, n = 8, kind = .String}))
	testing.expect(t, !tape.same_keys(&f, src, a, src, {lo = 18, n = 8, kind = .String}))
	testing.expect(t, !tape.same_keys(&f, src, a, src, {lo = 9, n = 7, kind = .String}))
	testing.expect(t, !tape.same_keys(&f, src, a, src, {lo = 9, n = 8, kind = .Number}))
	// A key with an escape is one by the format's own comparison, whatever its bytes.
	decoded := tape.Token{lo = 0, n = 1, kind = .String, spelling = tape.SPELLING_DECODE}
	testing.expect(t, tape.same_keys(&f, src, decoded, src, {lo = 0, n = 1, kind = .String, spelling = tape.SPELLING_DECODE}))
	testing.expect(t, !tape.same_keys(&f, src, decoded, src, {lo = 1, n = 1, kind = .String, spelling = tape.SPELLING_DECODE}))
}

// A text's hash, taken whole or a byte at a time, is the same for the same text and moves with every byte.
@(test)
text_hashes_every_byte :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for n in 0 ..= 65 {
		text := make([]u8, n, context.temp_allocator)
		for &b, i in text {
			b = u8('a' + i % 26)
		}
		hash := tape.text_hash(text)
		x := tape.text_hasher()
		for b in text {
			tape.text_hash_byte(&x, b)
		}
		testing.expectf(t, tape.text_hasher_end(&x) == hash, "%d bytes: whole %x, by byte %x", n, hash, tape.text_hasher_end(&x))
		for at in 0 ..< n {
			other := make([]u8, n, context.temp_allocator)
			copy(other, text)
			other[at] ~= 1
			testing.expectf(t, tape.text_hash(other) != hash, "%d bytes, byte %d changed: the hash does not move", n, at)
		}
	}
	testing.expect(t, tape.text_hash(transmute([]u8)string("ab")) != tape.text_hash(transmute([]u8)string("ab\x00")))
}

@(private = "file")
number_key_same :: proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
	return true
}

@(private = "file")
number_key_room :: proc "contextless" (src: []u8, t: tape.Token, _: ^tape.Format_Ext) -> int {
	return 5
}

@(private = "file")
number_key_text :: proc "contextless" (src: []u8, t: tape.Token, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	return string(buf[:copy(buf, "seven")]), true
}

// A number key's number kind shares a bit with `SPELLING_DECODE`, and no kind changes how the key reads: each goes to
// the format's `same_text`, `room` and `decode`.
@(test)
number_keys_read_the_same_for_every_number_kind :: proc(t: ^testing.T) {
	testkit.deadline(t)
	f := tape.Format{name = "numbers", same_text = number_key_same, room = number_key_room, decode = number_key_text}
	src := []u8{0x01}
	for kind in 0 ..< u16(16) {
		key := tape.Token{lo = 0, n = 1, kind = .Number, role = .Key, spelling = tape.number_spelling(kind, 0, 0)}
		testing.expectf(t, tape.key_names(&f, src, key, "1"), "key_names, number kind %d", kind)
		testing.expectf(t, tape.same_keys(&f, src, key, src, key), "same_keys, number kind %d", kind)
		testing.expectf(t, tape.text_room(&f, src, key) == 5, "text_room, number kind %d", kind)
		buf: [5]u8
		text, ok := tape.node_text(&f, src, key, buf[:])
		testing.expectf(t, ok && text == "seven", "node_text, number kind %d: %q", kind, text)
		// A number value reads as its bytes, or in a `.Binary` format as the format's decode of them.
		value := key
		value.role = .Value
		testing.expectf(t, tape.text_room(&f, src, value) == 0, "text_room of a number value, kind %d", kind)
		written, value_ok := tape.node_text(&f, src, value, buf[:])
		testing.expectf(t, value_ok && written == "\x01", "node_text of a number value, kind %d: %q", kind, written)
		binary := f
		binary.caps = {.Binary}
		testing.expectf(t, tape.text_room(&binary, src, value) == 5, "text_room of a binary number value, kind %d", kind)
		decoded, decoded_ok := tape.node_text(&binary, src, value, buf[:])
		testing.expectf(t, decoded_ok && decoded == "seven", "node_text of a binary number value, kind %d: %q", kind, decoded)
	}
}

// A byte string value reads as its payload, its bytes in the text or the format's decode of them.
@(test)
byte_strings_read_as_their_payload :: proc(t: ^testing.T) {
	testkit.deadline(t)
	f := tape.Format{name = "bytes", decode = number_key_text}
	src := []u8{0xde, 0xad}
	buf: [5]u8
	text, ok := tape.node_text(&f, src, tape.Token{lo = 0, n = 2, kind = .Bytes}, buf[:])
	testing.expect(t, ok && text == "\xde\xad")
	text, ok = tape.node_text(&f, src, tape.Token{lo = 0, n = 2, kind = .Bytes, spelling = tape.SPELLING_DECODE}, buf[:])
	testing.expect(t, ok && text == "seven")
}

// Regression cases for statically empty `slice_cut` and asymmetric `same_keys` decode flags.
@(test)
step_boundary_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Statically empty positive slices cut immediately at 0.
	testing.expect_value(t, tape.slice_cut(tape.Slice{5, 3, 0}), u64(0))
	testing.expect_value(t, tape.slice_cut(tape.Slice{5, 5, 0}), u64(0))
	testing.expect_value(t, tape.slice_cut(tape.Slice{0, 0, 2}), u64(0))
	testing.expect_value(t, tape.slice_cut(tape.Slice{2_000_000, 1_000_000, 0}), u64(0))
	// `same_keys` folds `a.kind == b.kind`: asymmetric `SPELLING_DECODE` and `.Number` key vs value roles still dispatch.
	f := tape.Format{same_text = number_key_same}
	src := transmute([]u8)string("1 2")
	plain_a := tape.Token{lo = 0, n = 1, kind = .String}
	plain_b := tape.Token{lo = 2, n = 1, kind = .String}
	dec_a := tape.Token{lo = 0, n = 1, kind = .String, spelling = tape.SPELLING_DECODE}
	dec_b := tape.Token{lo = 2, n = 1, kind = .String, spelling = tape.SPELLING_DECODE}
	testing.expect(t, !tape.same_keys(&f, src, plain_a, src, plain_b))
	testing.expect(t, tape.same_keys(&f, src, dec_a, src, plain_b))
	testing.expect(t, tape.same_keys(&f, src, plain_a, src, dec_b))
	num_val_a := tape.Token{lo = 0, n = 1, kind = .Number, role = .Value}
	num_val_b := tape.Token{lo = 2, n = 1, kind = .Number, role = .Value}
	num_key_b := tape.Token{lo = 2, n = 1, kind = .Number, role = .Key}
	testing.expect(t, !tape.same_keys(&f, src, num_val_a, src, num_val_b))
	testing.expect(t, tape.same_keys(&f, src, num_val_a, src, num_key_b))
}

@(test)
raw_key_eq_short_covers_lengths_0_to_16 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect(t, tape.raw_key_eq_short(nil, nil, 0))
	a_buf, b_buf: [24]u8
	for i in 0 ..< len(a_buf) {
		a_buf[i] = u8('a' + i)
		b_buf[i] = u8('A' + i)
	}
	for n in 0 ..= 16 {
		// Place spans at offset 3 so unaligned loads are exercised and sentinel bytes surround the span.
		a := a_buf[3:]
		b := b_buf[3:]
		copy(b[:n], a[:n])
		testing.expectf(t, tape.raw_key_eq_short(raw_data(a), raw_data(b), n), "equal n=%d", n)
		for pos in 0 ..< n {
			b[pos] ~= 1
			testing.expectf(t, !tape.raw_key_eq_short(raw_data(a), raw_data(b), n), "differs n=%d pos=%d", n, pos)
			b[pos] ~= 1
		}
	}
}

@(test)
read_budget_and_option_helpers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	p: tape.Pieces
	testing.expect(t, !tape.read_lax({}))
	testing.expect(t, tape.read_lax({budget = {steps = 1}}))
	testing.expect(t, tape.read_lax({pieces = &p}))
	testing.expect(t, tape.read_lax({budget = {steps = 5}, pieces = &p}))

	testing.expect_value(t, tape.read_depth({}), u64(tape.DEFAULT_DEPTH))
	testing.expect_value(t, tape.read_depth({budget = {depth = 1}}), u64(1))
	testing.expect_value(t, tape.read_depth({budget = {depth = max(u32)}}), u64(max(u32)))

	testing.expect_value(t, tape.read_steps({}), max(u64))
	testing.expect_value(t, tape.read_steps({budget = {steps = 1}}), u64(2))
	testing.expect_value(t, tape.read_steps({budget = {steps = 99}}), u64(100))
	testing.expect_value(t, tape.read_steps({budget = {steps = max(u64) - 1}}), max(u64))
	testing.expect_value(t, tape.read_steps({budget = {steps = max(u64)}}), max(u64))

	cap_nodes := int(min(u64(tape.NO_NODE) - 1, u64(max(int) / size_of(tape.Node))))
	testing.expect_value(t, tape.node_most(0, {}), 0)
	testing.expect_value(t, tape.node_most(500, {}), 500)
	testing.expect_value(t, tape.node_most(500, {budget = {nodes = 120}}), 120)
	testing.expect_value(t, tape.node_most(80, {budget = {nodes = 120}}), 80)
	testing.expect_value(t, tape.node_most(max(u64), {}), cap_nodes)
	testing.expect_value(t, tape.node_most(max(u64), {budget = {nodes = max(u32)}}), cap_nodes)
}

@(test)
dups_validation_rules :: proc(t: ^testing.T) {
	testkit.deadline(t)
	plain := tape.Format{name = "plain", refuses = {.Ragged}, options = .None}
	ahead := tape.Format{name = "ahead", caps = {.Names_Ahead}, refuses = {.Bare_Quote}, options = .Dsv}

	for d in tape.Duplicates.Default ..= tape.Duplicates.Group {
		opts := tape.Options{dups = d}
		testing.expectf(t, tape.validate_dups(nil, opts) == (d != .Refuse), "validate nil %v", d)
		testing.expectf(t, tape.validate_dups(&plain, opts) == (d != .Refuse), "validate plain %v", d)
		testing.expectf(t, tape.validate_dups(&ahead, opts), "validate ahead %v", d)

		want_nil := d != .All && d != .Refuse
		want_ahead := d != .All
		testing.expectf(t, tape.path_dups(nil, opts) == want_nil, "path nil %v", d)
		testing.expectf(t, tape.path_dups(&plain, opts) == want_nil, "path plain %v", d)
		testing.expectf(t, tape.path_dups(&ahead, opts) == want_ahead, "path ahead %v", d)
	}
}

// A path's pointer escapes `~` and `/` in names and spells indexes in decimal, and the root's is empty.
@(test)
a_paths_pointer_escapes_its_names :: proc(t: ^testing.T) {
	testkit.deadline(t)
	steps := [?]tape.Step{tape.Name("a/b"), tape.Name("~"), tape.Index(12), tape.Name("")}
	ptr, err := tape.pointer_of(steps[:], context.allocator)
	defer delete(ptr)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, ptr, "/a~1b/~0/12/")
	root, rerr := tape.pointer_of(nil, context.allocator)
	testing.expect_value(t, rerr, nil)
	testing.expect_value(t, root, "")

	plain := [?]tape.Step{tape.Name("foo"), tape.Index(-1), tape.Index(0)}
	pptr, perr := tape.pointer_of(plain[:], context.allocator)
	defer delete(pptr)
	testing.expect_value(t, perr, nil)
	testing.expect_value(t, pptr, "/foo/-1/0")

	all_steps := [?]tape.Step{tape.All{}, tape.Name("")}
	aptr, aerr := tape.pointer_of(all_steps[:], context.allocator)
	defer delete(aptr)
	testing.expect_value(t, aerr, nil)
	testing.expect_value(t, aptr, "//")

	oom_ptr, oom_err := tape.pointer_of(steps[:], runtime.nil_allocator())
	testing.expect_value(t, oom_err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, oom_ptr, "")
}
