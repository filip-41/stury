package tape_test

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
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
			text[at] ~= 1
			testing.expectf(t, tape.text_hash(text) != hash, "%d bytes, byte %d changed: the hash does not move", n, at)
			text[at] ~= 1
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

	// Extra `pointer_of` boundaries: `Index(min(int))`, `Slice`, `Descend`.
	edge_steps := [?]tape.Step{tape.Index(min(int)), tape.Slice{lo = 1, hi = 3}, tape.Descend{}}
	eptr, eerr := tape.pointer_of(edge_steps[:], context.allocator)
	defer delete(eptr)
	testing.expect_value(t, eerr, nil)
	when size_of(int) == 8 {
		testing.expect_value(t, eptr, "/-9223372036854775808//")
	} else {
		testing.expect_value(t, eptr, "/-2147483648//")
	}

	// C1 + G180-F05: `append_pointer` matches `pointer_of` across `steps`, `all_steps`, and `edge_steps`.
	abuf: [dynamic]u8; defer delete(abuf)
	for pair in ([?]struct{ s: []tape.Step, want: string }{{steps[:], ptr}, {all_steps[:], aptr}, {edge_steps[:], eptr}}) {
		clear(&abuf)
		testing.expect(t, tape.append_pointer(&abuf, pair.s) == nil && string(abuf[:]) == pair.want)
	}
	// B1/C6: `append_node_path_pointer` handles `.Index`, grouped `.Key`, `.Text`, `.Attribute`, and `max_bytes`.
	np_ptr: tape.Node_Path; defer tape.destroy_node_path(&np_ptr)
	np_ptr.same_keys_grouped = true
	append(&np_ptr.text, "ka")
	append(&np_ptr.segs, ..([]tape.Node_Path_Seg{{kind = .Index, index = 2}, {kind = .Key, key_lo = 0, key_len = 1, same_key_index = 2, same_key_total = 2}, {kind = .Text, key_lo = 0, key_len = 1}, {kind = .Attribute, key_lo = 1, key_len = 1}}))
	clear(&abuf); ex, _ := tape.append_node_path_pointer(&abuf, &np_ptr); testing.expect(t, !ex && string(abuf[:]) == "/2/k/1/k/@a")
	clear(&abuf); ex, _ = tape.append_node_path_pointer(&abuf, &np_ptr, max_bytes = 4); testing.expect(t, ex)
}

@(test)
step_path_and_dups_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Extreme `index_in` and `slice_cut` boundaries.
	at_min, ok_min := tape.index_in(min(i64), max(u64))
	testing.expect(t, ok_min && at_min == max(u64) - (u64(1) << 63))
	_, ok_min_oob := tape.index_in(min(i64), (u64(1) << 63) - 1)
	testing.expect(t, !ok_min_oob)
	testing.expect_value(t, tape.slice_cut(tape.Slice{lo = max(i32), hi = nil, limit = max(i32)}), u64(max(i32)) * 2)
	testing.expect_value(t, tape.slice_cut(tape.Slice{lo = 2, hi = nil, limit = -5}), max(u64))

	// Out-of-range `Duplicates` rejected by `validate_dups`/`path_dups` and clamped to `.Last` by `read_dups`.
	ahead := tape.Format{name = "ahead", caps = {.Names_Ahead}, dups = .First}
	bad_opts := tape.Options{dups = tape.Duplicates(99)}
	testing.expect(t, !tape.validate_dups(&ahead, bad_opts))
	testing.expect(t, !tape.validate_dups(nil, bad_opts))
	testing.expect(t, !tape.path_dups(&ahead, bad_opts))

	// `steps_equal` across all 5 `Step` variants and `Maybe(i32)` nil vs 0.
	a := []tape.Step{tape.Name("k"), tape.Index(-1), tape.All{limit = 2}, tape.Slice{lo = 0, hi = nil, limit = 1}, tape.Descend{}}
	b := []tape.Step{tape.Name("k"), tape.Index(-1), tape.All{limit = 2}, tape.Slice{lo = 0, hi = nil, limit = 1}, tape.Descend{}}
	c := []tape.Step{tape.Name("k"), tape.Index(-1), tape.All{limit = 2}, tape.Slice{lo = 0, hi = 0, limit = 1}, tape.Descend{}}
	testing.expect(t, tape.steps_equal(nil, nil))
	testing.expect(t, tape.steps_equal(a, b))
	testing.expect(t, !tape.steps_equal(a, c))
	testing.expect(t, !tape.steps_equal(a, a[:4]))
	// A1 + G180-F02: `default_ns` resolves on XML scalar & `.Array` elements, false for `"html_fragment"` (`.Fold_Css`).
	ns_src := transmute([]u8)string("rsolo")
	ns_nodes := [?]tape.Node{{lo = 0, n = 4, kind = .Object, role = .Value, spelling = 1}, {lo = 1, n = 4, kind = .String, role = .Key}, {lo = 1, n = 2, kind = .Array, role = .Value, spelling = 1}, {lo = 1, n = 1, kind = .String, role = .Value}}
	ns_facts := [?]tape.Fact{{node = 3, kind = .Namespace, spelling = u16(tape.Known_Namespace.Html)}}
	ns_scopes := [1]tape.Markup_Scope{{node = 3, end = 4, parent = tape.NO_SCOPE}}
	ns_ext := tape.Doc_Ext{format = tape.Markup_Ext{scopes = ns_scopes[:], whole = true}}
	xml_fmt, html_fmt := tape.Format{name = "xml"}, tape.Format{name = "html_fragment", caps = {.Fold_Css}}
	ns_doc := tape.Document{src = ns_src, nodes = ns_nodes[:], facts = ns_facts[:], present = {.Namespace}, ext = &ns_ext, format = &xml_fmt}
	np_ns: tape.Node_Path; defer tape.destroy_node_path(&np_ns)
	ok_x, _ := tape.node_path(&ns_doc, 2, &np_ns); testing.expect(t, ok_x && np_ns.segs[0].default_ns)
	ns_doc.format = &html_fmt
	ok_h, _ := tape.node_path(&ns_doc, 2, &np_ns); testing.expect(t, ok_h && !np_ns.segs[0].default_ns)
	// G180-F03 + G180-F01: repeated `#text` siblings counted `(1, 2)`/`(2, 2)`; partial `.Last` skips sibling count.
	tx_src := transmute([]u8)string("ab")
	tx_nodes := [?]tape.Node{{lo = 0, n = 5, kind = .Object, role = .Value, spelling = 2}, {lo = 0, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_TEXT_KEY}, {lo = 0, n = 1, kind = .String}, {lo = 0, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_TEXT_KEY}, {lo = 1, n = 1, kind = .String}}
	tx_doc := tape.Document{src = tx_src, nodes = tx_nodes[:]}
	ok_t1, _ := tape.node_path(&tx_doc, 2, &np_ns, count_siblings = true)
	ok_t2, _ := tape.node_path(&tx_doc, 4, &np_ns, count_siblings = true)
	testing.expect(t, ok_t1 && ok_t2 && np_ns.segs[0].same_key_total == 2 && np_ns.segs[0].same_key_index == 2)
	pl := tape.Partial{dups = .Last}; tx_doc.partial = &pl
	ok_p, _ := tape.node_path(&tx_doc, 4, &np_ns, count_siblings = true)
	testing.expect(t, ok_p && np_ns.segs[0].same_key_total == 1 && np_ns.segs[0].same_key_index == 1)
}

@(test)
stream_text_and_lax_helpers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `lax_utf8_piece`: long ASCII (>32 B), valid UTF-8, leading/mid/trailing/consecutive bad bytes, truncated sequence.
	raw := []u8{
		0xFF, 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p',
		'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z', '0', '1', '2', '3', '4', '5', '6',
		0xC3, 0xA9, // U+00E9
		0x80, 0xFE, // consecutive invalid bytes
		0xE2, 0x82, // truncated 3-byte sequence at end
	}
	want := "\uFFFDabcdefghijklmnopqrstuvwxyz0123456\u00E9\uFFFD\uFFFD\uFFFD"
	pos := u64(0)
	out: [128]u8
	w := 0
	for pos < u64(len(raw)) {
		piece := tape.lax_utf8_piece(raw, &pos, u64(len(raw)))
		w += copy(out[w:], piece)
	}
	testing.expect_value(t, string(out[:w]), want)

	// 2. `lax_text_decode`, `lax_same_text`, `lax_key_hash` (including `SPELLING_LAX` alone without `SPELLING_DECODE` and OOB spans).
	tok_lax := tape.Token{lo = 0, n = u32(len(raw)), kind = .String, spelling = tape.SPELLING_LAX}
	tok_want := tape.Token{lo = 0, n = u32(len(want)), kind = .String}
	dec, ok := tape.lax_text_decode(raw, tok_lax, out[:len(want)])
	testing.expect(t, ok && dec == want)
	_, short_ok := tape.lax_text_decode(raw, tok_lax, out[:len(want) - 1])
	testing.expect(t, !short_ok)
	_, oob_ok := tape.lax_text_decode(raw, {lo = 0, n = u32(len(raw) + 1), kind = .String}, out[:])
	testing.expect(t, !oob_ok)
	testing.expect(t, tape.lax_same_text(raw, tok_lax, transmute([]u8)want, tok_want))
	testing.expect(t, !tape.lax_same_text(raw, tok_lax, transmute([]u8)want[:len(want) - 1], {n = u32(len(want) - 1), kind = .String}))
	testing.expect_value(t, tape.lax_key_hash(raw, tok_lax), tape.text_hash(transmute([]u8)want))
	testing.expect_value(t, tape.lax_key_hash(raw, {lo = u64(len(raw) + 1), n = 1, kind = .String}), tape.text_hash(nil))

	// 3. `stream_text_decoded`, `stream_same_text`, `stream_key_hash` across chunk splits and prefix mismatches.
	Stream :: struct {
		chunks: [][]u8,
		i:      int,
	}
	s_init :: proc "contextless" (src: []u8, tok: tape.Token) -> Stream {
		_ = src
		switch tok.lo {
		case 0:
			@(static) c0 := [4][]u8{{}, {'a', 'b'}, {}, {'c'}}
			return {chunks = c0[:]}
		case 1:
			@(static) c1 := [3][]u8{{'a'}, {'b', 'c'}, {}}
			return {chunks = c1[:]}
		case 2:
			@(static) c2 := [2][]u8{{'a'}, {'b'}}
			return {chunks = c2[:]}
		}
		return {}
	}
	s_next :: proc "contextless" (r: ^Stream) -> ([]u8, bool) {
		if r.i >= len(r.chunks) {
			return nil, false
		}
		c := r.chunks[r.i]
		r.i += 1
		return c, true
	}
	r0 := s_init(nil, {lo = 0})
	exact: [3]u8
	s_ok_str, s_ok := tape.stream_text_decoded(&r0, exact[:], s_next)
	testing.expect(t, s_ok && s_ok_str == "abc")
	r0_short := s_init(nil, {lo = 0})
	_, s_short := tape.stream_text_decoded(&r0_short, exact[:2], s_next)
	testing.expect(t, !s_short)
	r_empty := s_init(nil, {lo = 9})
	s_emp, s_emp_ok := tape.stream_text_decoded(&r_empty, nil, s_next)
	testing.expect(t, s_emp_ok && s_emp == "")

	d0 := tape.Token{lo = 0, n = 3, kind = .String, spelling = tape.SPELLING_DECODE}
	d1 := tape.Token{lo = 1, n = 3, kind = .String, spelling = tape.SPELLING_DECODE}
	d2 := tape.Token{lo = 2, n = 2, kind = .String, spelling = tape.SPELLING_DECODE}
	testing.expect(t, tape.stream_same_text(nil, d0, nil, d1, s_init, s_next))
	testing.expect(t, !tape.stream_same_text(nil, d0, nil, d2, s_init, s_next))
	testing.expect(t, !tape.stream_same_text(nil, d2, nil, d0, s_init, s_next))
	testing.expect_value(t, tape.stream_key_hash(nil, d0, s_init, s_next), tape.text_hash(transmute([]u8)string("abc")))
	testing.expect_value(t, tape.stream_key_hash(nil, d1, s_init, s_next), tape.text_hash(transmute([]u8)string("abc")))
}

@(test)
format_options_refused_and_format_reads_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `options_refused`: nil format, out-of-range `dups`, `refuses`, and every `Options_Family` arm including `.Html`.
	testing.expect_value(t, tape.options_refused(nil, {}), tape.Error(tape.Bad_Option{"spec"}))
	f_none := tape.Format{options = .None, refuses = {.Invalid_Utf8}}
	f_dsv := tape.Format{options = .Dsv}
	f_xml := tape.Format{options = .Xml}
	f_html := tape.Format{options = .Html}
	f_yaml := tape.Format{options = .Yaml}
	f_sheet := tape.Format{options = .Sheet}

	testing.expect_value(t, tape.options_refused(&f_none, {dups = tape.Duplicates(99)}), tape.Error(tape.Bad_Option{"dups"}))
	testing.expect_value(t, tape.options_refused(&f_none, {tolerate = {.Invalid_Utf8}}), tape.Error(tape.Bad_Option{"tolerate"}))
	testing.expect_value(t, tape.options_refused(&f_none, {}), nil)
	testing.expect_value(t, tape.options_refused(&f_none, {format = tape.Dsv_Options{}}), tape.Error(tape.Bad_Option{"format"}))

	testing.expect_value(t, tape.options_refused(&f_dsv, {format = tape.Dsv_Options{}}), nil)
	testing.expect_value(t, tape.options_refused(&f_dsv, {format = tape.Xml_Options{}}), tape.Error(tape.Bad_Option{"format"}))

	testing.expect_value(t, tape.options_refused(&f_xml, {format = tape.Xml_Options{infer = true, arrays = .Always}}), nil)
	testing.expect_value(t, tape.options_refused(&f_xml, {format = tape.Xml_Options{root = "r"}}), tape.Error(tape.Bad_Option{"format"}))
	testing.expect_value(t, tape.options_refused(&f_xml, {format = tape.Xml_Options{allow_mixed = true}}), tape.Error(tape.Bad_Option{"format"}))
	testing.expect_value(t, tape.options_refused(&f_xml, {format = tape.Xml_Options{arrays = tape.Xml_Arrays(99)}}), tape.Error(tape.Bad_Option{"format"}))

	testing.expect_value(t, tape.options_refused(&f_html, {format = tape.Xml_Options{infer = true, arrays = .Auto}}), nil)
	testing.expect_value(t, tape.options_refused(&f_html, {format = tape.Xml_Options{arrays = .Always}}), tape.Error(tape.Bad_Option{"format"}))
	testing.expect_value(t, tape.options_refused(&f_html, {format = tape.Xml_Options{arrays = .Schema}}), tape.Error(tape.Bad_Option{"format"}))
	testing.expect_value(t, tape.options_refused(&f_html, {format = tape.Xml_Options{root = "r"}}), tape.Error(tape.Bad_Option{"format"}))
	testing.expect_value(t, tape.options_refused(&f_html, {format = tape.Xml_Options{allow_mixed = true}}), tape.Error(tape.Bad_Option{"format"}))

	testing.expect_value(t, tape.options_refused(&f_yaml, {format = tape.Yaml_Options{dialect = .Yaml_1_1}}), nil)
	testing.expect_value(t, tape.options_refused(&f_yaml, {format = tape.Yaml_Options{dialect = tape.Yaml_Dialect(99)}}), tape.Error(tape.Bad_Option{"format"}))

	testing.expect_value(t, tape.options_refused(&f_sheet, {format = tape.Sheet_Options{no_header = true}}), nil)
	testing.expect_value(t, tape.options_refused(&f_sheet, {format = tape.Sheet_Options{flags = {.Freeze_Header}}}), tape.Error(tape.Bad_Option{"format"}))
	testing.expect_value(t, tape.options_refused(&f_sheet, {format = tape.Sheet_Options{flags = {.Shared_Strings}}}), tape.Error(tape.Bad_Option{"format"}))
	testing.expect_value(t, tape.options_refused(&f_sheet, {format = tape.Yaml_Options{}}), tape.Error(tape.Bad_Option{"format"}))

	// 2. `format_reads`: nil format, below `first`, and `first + 256` (16-bit truncation regression) all return `Bad_Option{"spec"}`.
	Test_Spec :: enum u8 { A, B }
	Test_Recs :: struct {
		using records: tape.Records,
		spec:          Test_Spec,
	}
	FIRST :: tape.Format_Id(10)
	v_fn :: proc(src: []u8, spec: Test_Spec, opts: tape.Options, a: runtime.Allocator) -> tape.Error {
		_, _, _, _ = src, spec, opts, a
		return nil
	}
	b_fn :: proc(src: []u8, spec: Test_Spec, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		_, _, _, _ = src, spec, opts, a
		return {}, nil
	}
	s_fn :: proc(src: []u8, demand: ^tape.Demand, spec: Test_Spec, read: tape.Read_Options, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		_, _, _, _, _, _ = src, demand, spec, read, opts, a
		return {}, nil
	}
	ro_fn :: proc(src: []u8, framing: tape.Framing, spec: Test_Spec, opts: tape.Options, path: []tape.Step) -> Test_Recs {
		_, _, _, _ = src, framing, opts, path
		return {spec = spec}
	}
	rv_fn :: proc(r: ^Test_Recs, out: []tape.Record, a: runtime.Allocator) -> int {
		_, _, _ = r, out, a
		return 0
	}
	rn_fn :: proc(r: ^Test_Recs, out: []tape.Record, a: runtime.Allocator) -> int {
		_, _, _ = r, out, a
		return 0
	}
	rs_fn :: proc(r: ^Test_Recs, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read: tape.Read_Options, a: runtime.Allocator) -> int {
		_, _, _, _, _, _ = r, demand, out, docs, read, a
		return 0
	}
	reads := tape.format_reads(Test_Spec, FIRST, v_fn, b_fn, s_fn, Test_Recs, ro_fn, rv_fn, rn_fn, rs_fn)

	bad_low := tape.Format{id = FIRST - 1}
	bad_hi := tape.Format{id = FIRST + 2}
	bad_trunc := tape.Format{id = FIRST + 256} // u8(256) == 0 would previously truncate to `.A`
	good_b := tape.Format{id = FIRST + 1}

	for bad in ([]^tape.Format{nil, &bad_low, &bad_hi, &bad_trunc}) {
		testing.expect_value(t, reads.validate(bad, nil, {}, context.allocator), tape.Error(tape.Bad_Option{"spec"}))
		_, berr := reads.build(bad, nil, {}, context.allocator)
		testing.expect_value(t, berr, tape.Error(tape.Bad_Option{"spec"}))
		_, serr := reads.scan(bad, nil, nil, {}, {}, context.allocator)
		testing.expect_value(t, serr, tape.Error(tape.Bad_Option{"spec"}))
		recs, rerr := reads.records(bad, nil, .Lines, {}, nil, context.allocator)
		testing.expect(t, rerr == nil && recs != nil && recs.at == .Done && recs.err == tape.Error(tape.Bad_Option{"spec"}))
		tape.destroy_records(recs)
	}
	testing.expect_value(t, reads.validate(&good_b, nil, {}, context.allocator), nil)
	_, oom_rerr := reads.records(&good_b, nil, .Lines, {}, nil, runtime.nil_allocator())
	testing.expect_value(t, oom_rerr, runtime.Allocator_Error.Out_Of_Memory)
}

@(test)
keyed_text_hash_doc_index_and_tabular_seed :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `random_seed` produces non-zero, distinct seeds on successive calls.
	r1 := tape.random_seed()
	r2 := tape.random_seed()
	testing.expect(t, r1 != 0 && r2 != 0 && r1 != r2)

	// Seeded text hash variants (`text_hash_short`, `text_hash`, `text_hash64`, `text_hasher`) stay mutually consistent
	// across lengths and diverge across different seeds.
	ALT_SEED :: u64(0x9E3779B97F4A7C15)
	samples := []string{
		"",
		"a",
		"alpha_key",
		"medium_key_19_bytes",
		"long_key_for_text_hash_spanning_more_than_thirty_two_bytes_0123456789",
	}
	for s in samples {
		b := transmute([]u8)s
		h0 := tape.text_hash(b, 0)
		h1 := tape.text_hash(b, ALT_SEED)
		hr := tape.text_hash(b, r1)
		if len(b) > 0 {
			testing.expect(t, h0 != h1 && h0 != hr)
		}
		tr := tape.text_hasher(ALT_SEED)
		for ch in b {
			tape.text_hash_byte(&tr, ch)
		}
		testing.expect_value(t, tape.text_hasher_end(&tr), h1)
		testing.expect(t, tape.text_hash64(b, 0) != tape.text_hash64(b, ALT_SEED) || len(b) == 0)
	}

	// Adversarial HashDoS: 32 distinct keys colliding to bucket 0 mod 64 under seed=0 disperse under non-zero/random seeds.
	BUCKET_MASK :: u32(63)
	colliders: [32][16]u8
	collider_lens: [32]int
	found := 0
	for n := 0; found < len(colliders) && n < 100_000; n += 1 {
		formatted := fmt.bprintf(colliders[found][:], "k_%d", n)
		if (tape.text_hash(transmute([]u8)formatted, 0) & BUCKET_MASK) == 0 {
			collider_lens[found] = len(formatted)
			found += 1
		}
	}
	testing.expect_value(t, found, len(colliders))
	seen_alt: u64
	seen_rand: u64
	for i in 0 ..< found {
		key := colliders[i][:collider_lens[i]]
		testing.expect_value(t, tape.text_hash(key, 0) & BUCKET_MASK, u32(0))
		seen_alt |= u64(1) << (tape.text_hash(key, ALT_SEED) & BUCKET_MASK)
		seen_rand |= u64(1) << (tape.text_hash(key, r1) & BUCKET_MASK)
	}
	pop_alt := intrinsics.count_ones(seen_alt)
	pop_rand := intrinsics.count_ones(seen_rand)
	testing.expectf(t, pop_alt >= 16 && pop_rand >= 16, "expected bucket dispersal >= 16, got alt=%d rand=%d", pop_alt, pop_rand)

	// `Doc_Index` with non-zero seed indexes both plain and escaped (`SPELLING_DECODE`) keys over `> SMALL_OBJECT` members.
	doc_sb: [256]u8
	pos := 0
	nodes_arr: [1 + 2 * 10]tape.Node
	nodes_arr[0] = container(0, len(nodes_arr), 10, .Object)
	ni := 1
	// Key 0 is a decoded key: `"x"` under `TWICE` decodes to `"xx"`.
	doc_sb[pos] = 'x'
	nodes_arr[ni] = tape.Node{lo = u64(pos), n = 1, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE}
	pos += 1
	nodes_arr[ni + 1] = scalar(pos, 1, .Number)
	doc_sb[pos] = '0'
	pos += 1
	ni += 2
	for k in 1 ..< 10 {
		ks := fmt.bprintf(doc_sb[pos:], "field_%02d", k)
		nodes_arr[ni] = scalar(pos, len(ks), .String, .Key)
		pos += len(ks)
		vs := fmt.bprintf(doc_sb[pos:], "%d", k)
		nodes_arr[ni + 1] = scalar(pos, len(vs), .Number)
		pos += len(vs)
		ni += 2
	}
	doc := tape.Document{src = doc_sb[:pos], nodes = nodes_arr[:], format = &TWICE}
	for s in ([]u64{ALT_SEED, r1}) {
		idx := tape.Doc_Index{allocator = context.allocator, seed = s}
		defer tape.destroy_index(&idx)
		rd := tape.Reader{doc = &doc, index = &idx}
		v_dec, p_dec := tape.member(rd, 0, "xx")
		testing.expect(t, p_dec == .Found && v_dec == 2)
		v_plain, p_plain := tape.member(rd, 0, "field_07")
		testing.expect(t, p_plain == .Found && v_plain == 16)
		_, p_miss := tape.member(rd, 0, "missing")
		testing.expect_value(t, p_miss, tape.Presence.Missing)
	}

	// `make_tabular_ext` preserves `ext.seed` and resolves `>= SMALL_OBJECT` row members via `tape.member`.
	tab_keys: [10]tape.Node
	tab_pos := 0
	tab_buf: [256]u8
	for k in 0 ..< 10 {
		ks := fmt.bprintf(tab_buf[tab_pos:], "col_%02d", k)
		tab_keys[k] = scalar(tab_pos, len(ks), .String, .Key)
		tab_pos += len(ks)
	}
	tab_ext, tab_err := tape.make_tabular_ext(tab_buf[:tab_pos], tab_keys[:], .Last, 1, context.allocator, seed = r1)
	testing.expect_value(t, tab_err, nil)
	defer free(tab_ext, context.allocator)
	// Layout: 0 = table Array (n = 1 + 11), 1 = row Object (n = 11), 2..11 = 10 cells.
	tab_nodes: [12]tape.Node
	tab_nodes[0] = container(0, 12, 1, .Array)
	tab_nodes[1] = container(0, 11, 10, .Object)
	for k in 0 ..< 10 {
		tab_nodes[2 + k] = scalar(0, 1, .Number)
	}
	tab_doc := tape.Document{src = tab_buf[:tab_pos], nodes = tab_nodes[:], format = &TWICE, ext = tab_ext}
	trd := tape.Reader{doc = &tab_doc}
	col_node, col_p := tape.member(trd, 1, "col_08")
	testing.expect(t, col_p == .Found && col_node == 10)
	_, miss_p := tape.member(trd, 1, "col_99")
	testing.expect_value(t, miss_p, tape.Presence.Missing)
}
