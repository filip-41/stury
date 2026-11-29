package diff_test

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:cbor"
import "stury:dsv"
import "stury:html"
import "stury:json"
import "stury:lib/core/tape"
import "stury:lib/ops/diff"
import "stury:msgpack"
import "stury:testkit"
import "stury:toml"
import "stury:xml"
import "stury:yaml"

@(private = "file")
build_json :: proc(t: ^testing.T, text: string, spec := json.Spec.Json, max_depth := u32(0)) -> (doc: tape.Document, ok: bool) {
	opts := tape.Options{budget = {depth = max_depth}}
	err: tape.Error
	doc, err = json.build(transmute([]u8)text, spec, opts, runtime.heap_allocator())
	return doc, testing.expectf(t, err == nil, "%s: %v", text, err)
}

@(private = "file")
node_json :: proc(doc: ^tape.Document, at: tape.Node_Index, alloc: runtime.Allocator) -> string {
	out, _, err := json.write(doc, .Json, {node = at}, alloc)
	if err != nil {
		return ""
	}
	return string(out)
}

@(private = "file")
format_steps :: proc(sb: ^strings.Builder, steps: []tape.Step) {
	for s in steps {
		#partial switch step in s {
		case tape.Name:
			strings.write_byte(sb, '.')
			strings.write_string(sb, string(step))
		case tape.Index:
			fmt.sbprintf(sb, "[%d]", int(step))
		}
	}
}

@(private = "file")
render :: proc(r: diff.Result, a, b: ^tape.Document) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for c, i in r.changes {
		if i > 0 {
			strings.write_byte(&sb, ';')
		}
		switch c.op {
		case .Added:
			strings.write_byte(&sb, '+')
		case .Removed:
			strings.write_byte(&sb, '-')
		case .Changed:
			strings.write_byte(&sb, '~')
		case .Fact:
			strings.write_byte(&sb, '#')
		}
		format_steps(&sb, c.path)
		if c.op == .Fact {
			strings.write_string(&sb, " ")
			strings.write_string(&sb, c.old_text)
			strings.write_string(&sb, " > ")
			strings.write_string(&sb, c.new_text)
			continue
		}
		if c.op != .Added {
			strings.write_string(&sb, " ")
			strings.write_string(&sb, node_json(a, c.old_node, context.temp_allocator))
		}
		if c.op != .Removed {
			strings.write_string(&sb, " > ")
			strings.write_string(&sb, node_json(b, c.new_node, context.temp_allocator))
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
expect_diff :: proc(t: ^testing.T, old, new, want: string, opts := diff.Options{}, spec := json.Spec.Json) -> bool {
	a, a_ok := build_json(t, old, spec)
	defer tape.destroy_document(&a)
	b, b_ok := build_json(t, new, spec)
	defer tape.destroy_document(&b)
	if !a_ok || !b_ok {
		return false
	}
	r, err := diff.diff_documents(&a, &b, opts, runtime.heap_allocator())
	testing.expect(t, err == nil)
	defer diff.destroy_result(&r)
	defer free_all(context.temp_allocator)
	got := render(r, &a, &b)
	return testing.expectf(t, got == want, "%s against %s: got %q, want %q", old, new, got, want)
}

@(test)
diff_objects :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_diff(t, `{"a":1,"b":2,"c":3}`, `{"b":2,"a":5,"d":4}`, `~.a 1 > 5;-.c 3;+.d > 4`)
	expect_diff(t, `{"a":{"x":[1]}}`, `{"a":{"x":[1]}}`, ``)
	expect_diff(t, `{"a":{"x":[1,2]}}`, `{"a":{"x":[1,3]}}`, `~.a.x[1] 2 > 3`)
	// Decoded escaped strings and keys compare by decoded text.
	expect_diff(t, `{"a\nb":"hi\u0021"}`, `{"a\u000ab":"hi!"}`, ``)
}

@(test)
diff_kinds_and_numbers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_diff(t, `1`, `"1"`, `~ 1 > "1"`)
	expect_diff(t, `[1.0,1e2,-0.0]`, `[1,100,0]`, ``)
	expect_diff(t, `{"a":null}`, `{"a":[]}`, `~.a null > []`)
	a, a_ok := build_json(t, `{"a":null}`)
	defer tape.destroy_document(&a)
	b, b_ok := build_json(t, `{"a":false}`)
	defer tape.destroy_document(&b)
	if !a_ok || !b_ok {
		return
	}
	r, _ := diff.diff_documents(&a, &b, {}, runtime.heap_allocator())
	defer diff.destroy_result(&r)
	testing.expect(t, len(r.changes) == 1 && r.changes[0].kind_changed)
}

@(test)
diff_array_modes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_diff(t, `[1,2,3,4]`, `[1,3,4,5]`, `-[1] 2;+[3] > 5`)
	expect_diff(t, `[1,2,3]`, `[1,9,3]`, `~[1] 2 > 9`)
	expect_diff(t, `[3,1,2]`, `[1,2,3]`, `-[0] 3;+[2] > 3`)
	expect_diff(t, `[3,1,2]`, `[1,2,3]`, ``, {arrays = .Set})
	expect_diff(t, `[1,1,2]`, `[1,2,2]`, `+[2] > 2;-[1] 1`, {arrays = .Set})
	expect_diff(t, `[1,2,3]`, `[2,3]`, `~[0] 1 > 2;~[1] 2 > 3;-[2] 3`, {arrays = .Position})
}

@(test)
diff_keyed_arrays :: proc(t: ^testing.T) {
	testkit.deadline(t)
	old := `[{"id":1,"v":"a"},{"id":2,"v":"b"},{"id":3,"v":"c"}]`
	new := `[{"id":3,"v":"c"},{"id":2,"v":"B"},{"id":4,"v":"d"}]`
	keys := []diff.Key_Rule{{member = "id"}}
	expect_diff(t, old, new, `~[1].v "b" > "B";+[2] > {"id":4,"v":"d"};-[0] {"id":1,"v":"a"}`, {keys = keys})
	nested := []diff.Key_Rule{{at = {tape.Name("rows")}, member = "id"}}
	expect_diff(t, `{"rows":[{"id":1,"v":1},{"id":2,"v":2}]}`, `{"rows":[{"id":2,"v":3},{"id":1,"v":1}]}`, `~.rows[0].v 2 > 3`, {keys = nested})
}

@(test)
diff_facts_jsonc_xml_and_toml :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	expect_diff(t, `{"a":1 /*x*/}`, `{"a":1 /*y*/}`, `#.a x > y`, {facts = true}, .Jsonc)
	expect_diff(t, `{"a":1 /*x*/}`, `{"a":1 /*x*/}`, ``, {facts = true}, .Jsonc)
	expect_diff(t, `{"a":1 /*x*/}`, `{"a":1 /*y*/}`, ``, {}, .Jsonc)

	// Strict JSON vs JSONC: comments are ignored when one format does not carry them.
	jsonc, _ := build_json(t, `{"a":1 /*x*/}`, .Jsonc)
	defer tape.destroy_document(&jsonc)
	strict, _ := build_json(t, `{"a":1}`)
	defer tape.destroy_document(&strict)
	r, _ := diff.diff_documents(&jsonc, &strict, {facts = true}, alloc)
	defer diff.destroy_result(&r)
	testing.expect_value(t, len(r.changes), 0)

	// XML attribute facts.
	xa, e1 := xml.build(transmute([]u8)string(`<r a="1" b="2">hi</r>`), .Xml, {}, alloc)
	xb, e2 := xml.build(transmute([]u8)string(`<r b="2" a="9">hi</r>`), .Xml, {}, alloc)
	defer tape.destroy_document(&xa)
	defer tape.destroy_document(&xb)
	testing.expect(t, e1 == nil && e2 == nil)
	xr, _ := diff.diff_documents(&xa, &xb, {facts = true}, alloc)
	defer diff.destroy_result(&xr)
	testing.expect_value(t, len(xr.changes), 1)
	testing.expect_value(t, xr.changes[0].op, diff.Op.Fact)
	testing.expect_value(t, xr.changes[0].fact_kind, tape.Fact_Kind.Attribute)
	testing.expect_value(t, xr.changes[0].old_text, "a=1\nb=2")
	testing.expect_value(t, xr.changes[0].new_text, "a=9\nb=2")

	// TOML comments & tags.
	ta, te1 := toml.build(transmute([]u8)string("# c1\nd = 2024-01-02\n"), .Toml_1_0, {}, alloc)
	tb, te2 := toml.build(transmute([]u8)string("# c2\nd = 2024-01-02\n"), .Toml_1_0, {}, alloc)
	defer tape.destroy_document(&ta)
	defer tape.destroy_document(&tb)
	testing.expect(t, te1 == nil && te2 == nil)
	tr, _ := diff.diff_documents(&ta, &tb, {facts = true}, alloc)
	defer diff.destroy_result(&tr)
	testing.expect(t, len(tr.changes) == 1 && tr.changes[0].op == .Fact && tr.changes[0].old_text == "c1" && tr.changes[0].new_text == "c2")
}

@(private = "file")
lcs_length :: proc(xs, ys: []int) -> int {
	row := make([]int, len(ys) + 1, context.temp_allocator)
	for x in xs {
		diag := 0
		for y, j in ys {
			above := row[j + 1]
			row[j + 1] = diag + 1 if x == y else max(row[j + 1], row[j])
			diag = above
		}
	}
	return row[len(ys)]
}

@(private = "file")
array_text :: proc(xs: []int) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '[')
	for x, i in xs {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, "%d", x)
	}
	strings.write_byte(&sb, ']')
	return strings.to_string(sb)
}

@(test)
diff_sequence_is_minimal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	r := rand.create(0x5d1ff)
	rng := rand.default_random_generator(&r)
	for _ in 0 ..< 400 {
		xs := make([]int, rand.int_max(24, rng), context.temp_allocator)
		ys := make([]int, rand.int_max(24, rng), context.temp_allocator)
		alphabet := 2 + rand.int_max(5, rng)
		for &x in xs {
			x = rand.int_max(alphabet, rng)
		}
		for &y in ys {
			y = rand.int_max(alphabet, rng)
		}
		a, a_ok := build_json(t, array_text(xs))
		b, b_ok := build_json(t, array_text(ys))
		if !a_ok || !b_ok {
			tape.destroy_document(&a)
			tape.destroy_document(&b)
			return
		}
		res, _ := diff.diff_documents(&a, &b, {}, runtime.heap_allocator())
		removed, added := 0, 0
		for c in res.changes {
			switch c.op {
			case .Removed:
				removed += 1
			case .Added:
				added += 1
			case .Changed:
				removed, added = removed + 1, added + 1
			case .Fact:
			}
		}
		keep := lcs_length(xs, ys)
		ok := testing.expectf(t, removed == len(xs) - keep && added == len(ys) - keep, "%s against %s: rem %d add %d, want %d %d", array_text(xs), array_text(ys), removed, added, len(xs) - keep, len(ys) - keep)
		diff.destroy_result(&res)
		tape.destroy_document(&a)
		tape.destroy_document(&b)
		free_all(context.temp_allocator)
		if !ok {
			return
		}
	}
}

@(test)
diff_bounds_long_arrays_and_edit_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	defer free_all(context.temp_allocator)

	// Edit cap triggers truncation.
	{
		a, _ := build_json(t, `[1,2,3,4,5,6]`)
		defer tape.destroy_document(&a)
		b, _ := build_json(t, `[7,8,9,10,11,12]`)
		defer tape.destroy_document(&b)
		r, _ := diff.diff_documents(&a, &b, {max_edits = 4}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, r.truncated && len(r.changes) == 1 && r.changes[0].op == .Changed)
	}

	// max_changes stops early.
	{
		a, _ := build_json(t, `{"a":1,"b":2,"c":3,"d":4}`)
		defer tape.destroy_document(&a)
		b, _ := build_json(t, `{"a":9,"b":9,"c":9,"d":9}`)
		defer tape.destroy_document(&b)
		r, _ := diff.diff_documents(&a, &b, {max_changes = 2}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, r.truncated && len(r.changes) == 2)
	}

	// Long 20,000-element array with scattered edits.
	{
		n := 20_000
		xs := make([]int, n, context.temp_allocator)
		ys := make([]int, n, context.temp_allocator)
		for i in 0 ..< n {
			xs[i], ys[i] = i, i
		}
		for i := 7; i < n; i += 1009 {
			ys[i] = -1 - i
		}
		a, a_ok := build_json(t, array_text(xs))
		defer tape.destroy_document(&a)
		b, b_ok := build_json(t, array_text(ys))
		defer tape.destroy_document(&b)
		if !a_ok || !b_ok {
			return
		}
		r, _ := diff.diff_documents(&a, &b, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expectf(t, !r.truncated && len(r.changes) == (n - 7 + 1008) / 1009, "got %d changes", len(r.changes))
	}
}

@(private = "file")
deep_array :: proc(levels: int, leaf: string, alloc: runtime.Allocator) -> string {
	b := make([]u8, 2 * levels + len(leaf), alloc)
	for i in 0 ..< levels {
		b[i] = '['
		b[levels + len(leaf) + i] = ']'
	}
	copy(b[levels:], leaf)
	return string(b)
}

// Explicit heap stack proof: 10,000-level deep nesting works cleanly with zero native recursion,
// and respects `max_depth` when exceeded.
@(test)
diff_deep_nesting_10000_levels :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	LEVELS :: 10_000
	sa := deep_array(LEVELS, "0", alloc)
	defer delete(sa, alloc)
	sb := deep_array(LEVELS, "1", alloc)
	defer delete(sb, alloc)

	a, a_ok := build_json(t, sa, .Json, max_depth = 12_000)
	defer tape.destroy_document(&a)
	b, b_ok := build_json(t, sb, .Json, max_depth = 12_000)
	defer tape.destroy_document(&b)
	if !a_ok || !b_ok {
		return
	}

	r, err := diff.diff_documents(&a, &b, {max_depth = 12_000}, alloc)
	testing.expect(t, err == nil)
	testing.expectf(t, !r.too_deep && len(r.changes) == 1 && len(r.changes[0].path) == LEVELS, "too_deep=%v changes=%d", r.too_deep, len(r.changes))
	diff.destroy_result(&r)

	p, perr := diff.diff_to_patch(&a, &b, {max_depth = 12_000}, alloc)
	testing.expect(t, perr == nil)
	testing.expect(t, !p.too_deep && len(p.ops) == 1 && p.ops[0].op == .Replace)
	diff.destroy_patch(&p)

	// Exceeding `max_depth` reports `too_deep`.
	r2, _ := diff.diff_documents(&a, &b, {max_depth = 512}, alloc)
	testing.expect(t, r2.too_deep)
	diff.destroy_result(&r2)
}

@(test)
pointer_rfc6901_encoding_and_decoding :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Root encoding (via `diff_to_patch`) and decoding.
	{
		a, _ := build_json(t, `1`)
		b, _ := build_json(t, `2`)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		p, e0 := diff.diff_to_patch(&a, &b, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, e0 == nil && len(p.ops) == 1 && p.ops[0].path == "")
	}
	root_toks, de0 := diff.decode_pointer("", alloc)
	testing.expect(t, de0 == .None && len(root_toks) == 0)

	// Escaping `~` -> `~0`, `/` -> `~1`, and empty key verified end-to-end through `diff_to_patch`.
	{
		a, _ := build_json(t, `{"a/b":{"m~n":[{"~1/0":{"":1}}]}}`)
		b, _ := build_json(t, `{"a/b":{"m~n":[{"~1/0":{"":2}}]}}`)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		p, e1 := diff.diff_to_patch(&a, &b, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, e1 == nil && len(p.ops) == 1)
		enc := p.ops[0].path
		testing.expect_value(t, enc, "/a~1b/m~0n/0/~01~10/")

		toks, de1 := diff.decode_pointer(enc, alloc)
		defer diff.destroy_pointer_tokens(toks, alloc)
		testing.expect(t, de1 == .None && len(toks) == 5)
		testing.expect_value(t, toks[0], "a/b")
		testing.expect_value(t, toks[1], "m~n")
		testing.expect_value(t, toks[2], "0")
		testing.expect_value(t, toks[3], "~1/0")
		testing.expect_value(t, toks[4], "")
	}

	// Additional RFC 6901 decode edge cases.
	{
		t1, e1 := diff.decode_pointer("/", alloc)
		defer diff.destroy_pointer_tokens(t1, alloc)
		testing.expect(t, e1 == .None && len(t1) == 1 && t1[0] == "")

		t2, e2 := diff.decode_pointer("//", alloc)
		defer diff.destroy_pointer_tokens(t2, alloc)
		testing.expect(t, e2 == .None && len(t2) == 2 && t2[0] == "" && t2[1] == "")

		t3, e3 := diff.decode_pointer("/~01", alloc)
		defer diff.destroy_pointer_tokens(t3, alloc)
		testing.expect(t, e3 == .None && len(t3) == 1 && t3[0] == "~1")
	}

	// Error cases.
	for tc in ([?]struct { ptr: string, err: diff.Pointer_Error }{
		{"no-leading-slash", .Missing_Slash}, {"/a~2b", .Bad_Escape}, {"/a~", .Bad_Escape},
		{"/~/", .Bad_Escape}, {"/a~~0", .Bad_Escape},
	}) {
		_, perr := diff.decode_pointer(tc.ptr, alloc)
		testing.expect_value(t, perr, tc.err)
	}

	// Strict RFC 6901 array index parsing.
	for tc in ([?]struct { tok: string, idx: int, dash, ok: bool }{
		{"-", 0, true, true}, {"0", 0, false, true}, {"42", 42, false, true},
		{"01", 0, false, false}, {"00", 0, false, false}, {"-1", 0, false, false},
		{"+1", 0, false, false}, {"1a", 0, false, false}, {"9223372036854775808", 0, false, false}, {"", 0, false, false},
	}) {
		idx, dash, ok := diff.parse_array_index(tc.tok)
		testing.expectf(t, ok == tc.ok && (!ok || (idx == tc.idx && dash == tc.dash)), "parse_array_index(%q)", tc.tok)
	}
}

@(test)
diff_to_patch_basic :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	a, _ := build_json(t, `{"a/b":1,"rm":true,"arr":[1,2,3,4]}`)
	defer tape.destroy_document(&a)
	b, _ := build_json(t, `{"a/b":2,"add":"ok","arr":[1,3,4,5]}`)
	defer tape.destroy_document(&b)

	p, err := diff.diff_to_patch(&a, &b, {}, alloc)
	testing.expect(t, err == nil)
	defer diff.destroy_patch(&p)
	testing.expect_value(t, len(p.ops), 5)
	testing.expect(t, p.ops[0].op == .Replace && p.ops[0].path == "/a~1b")
	testing.expect(t, p.ops[1].op == .Remove && p.ops[1].path == "/rm")
	testing.expect(t, p.ops[2].op == .Remove && p.ops[2].path == "/arr/1")
	testing.expect(t, p.ops[3].op == .Add && p.ops[3].path == "/arr/3")
	testing.expect(t, p.ops[4].op == .Add && p.ops[4].path == "/add")
}

// C1: XML `.Group` repeated elements compare as ordered grouped arrays in diff, hash, equality, and diff_to_patch.
@(test)
diff_xml_group_repeated_elements :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Repeated sibling key with changed 2nd element MUST detect the diff (not 0 changes!).
	{
		xa, ea := xml.build(transmute([]u8)string(`<r><a>1</a><a>1</a></r>`), .Xml, {}, alloc)
		xb, eb := xml.build(transmute([]u8)string(`<r><a>1</a><a>2</a></r>`), .Xml, {}, alloc)
		defer tape.destroy_document(&xa)
		defer tape.destroy_document(&xb)
		testing.expect(t, ea == nil && eb == nil)

		r, err := diff.diff_documents(&xa, &xb, {}, alloc)
		testing.expect(t, err == nil)
		defer diff.destroy_result(&r)
		testing.expect_value(t, len(r.changes), 1)
		testing.expect_value(t, r.changes[0].op, diff.Op.Changed)
		testing.expect(t, tape.steps_equal(r.changes[0].path, {tape.Name("r"), tape.Name("a"), tape.Index(1)}))

		p, perr := diff.diff_to_patch(&xa, &xb, {}, alloc)
		testing.expect(t, perr == nil)
		defer diff.destroy_patch(&p)
		testing.expect_value(t, len(p.ops), 1)
		testing.expect(t, p.ops[0].op == .Replace && p.ops[0].path == "/r/a/1")
	}

	// 2. Single element vs repeated group detects kind change and emits grouped Patch_Op.
	{
		xa, ea := xml.build(transmute([]u8)string(`<r><a>1</a></r>`), .Xml, {}, alloc)
		xb, eb := xml.build(transmute([]u8)string(`<r><a>1</a><a>2</a></r>`), .Xml, {}, alloc)
		defer tape.destroy_document(&xa)
		defer tape.destroy_document(&xb)
		testing.expect(t, ea == nil && eb == nil)

		r, _ := diff.diff_documents(&xa, &xb, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, len(r.changes) == 1 && r.changes[0].op == .Changed && r.changes[0].kind_changed)

		p, _ := diff.diff_to_patch(&xa, &xb, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, len(p.ops) == 1 && p.ops[0].op == .Replace && p.ops[0].path == "/r/a" && len(p.ops[0].nodes) == 2)
	}

	// 3. Interleaved XML repeated keys equal contiguous order & cross-format JSON array.
	{
		xa, ea := xml.build(transmute([]u8)string(`<r><a>1</a><b>2</b><a>3</a></r>`), .Xml, {}, alloc)
		xb, eb := xml.build(transmute([]u8)string(`<r><a>1</a><a>3</a><b>2</b></r>`), .Xml, {}, alloc)
		jdoc, ej := json.build(transmute([]u8)string(`{"r":{"a":["1","3"],"b":"2"}}`), .Json, {}, alloc)
		defer tape.destroy_document(&xa)
		defer tape.destroy_document(&xb)
		defer tape.destroy_document(&jdoc)
		testing.expect(t, ea == nil && eb == nil && ej == nil)

		r1, _ := diff.diff_documents(&xa, &xb, {}, alloc)
		defer diff.destroy_result(&r1)
		testing.expect_value(t, len(r1.changes), 0)

		r2, _ := diff.diff_documents(&xa, &jdoc, {}, alloc)
		defer diff.destroy_result(&r2)
		testing.expect_value(t, len(r2.changes), 0)
	}
}

// C2: CBOR `.Wide` bignums, exact decimals, negative -2^64, and unspellable >8192-byte bignum raw-bytes fallback.
@(test)
diff_cbor_wide_numbers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	make_cbor_bignum :: proc(byte_len: int, low_byte: u8, alloc: runtime.Allocator) -> []u8 {
		// Tag 2 (0xC2) + byte string header (2-byte len 0x59 for >= 256, 1-byte 0x58 for 24..255) + 0x01 + zeros + low_byte.
		out := make([dynamic]u8, 0, byte_len + 4, alloc)
		append(&out, 0xC2)
		if byte_len < 256 {
			append(&out, 0x58, u8(byte_len))
		} else {
			append(&out, 0x59, u8(byte_len >> 8), u8(byte_len & 0xFF))
		}
		append(&out, 0x01)
		for _ in 1 ..< byte_len - 1 {
			append(&out, 0x00)
		}
		append(&out, low_byte)
		return out[:]
	}

	expect_doc_changes :: proc(t: ^testing.T, a, b: ^tape.Document, want: int, alloc: runtime.Allocator, loc := #caller_location) {
		r, err := diff.diff_documents(a, b, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expectf(t, err == nil && len(r.changes) == want, "got %d changes (%v), want %d", len(r.changes), err, want, loc = loc)
	}

	// 1. 2^2000 vs 2^2000 + 1 (251-byte) and >BIGNUM_BYTES_MAX (8200-byte) raw-bytes fallback.
	for sz in ([?]int{251, 8200}) {
		b1, b2 := make_cbor_bignum(sz, 0x00, alloc), make_cbor_bignum(sz, 0x01, alloc)
		defer delete(b1, alloc)
		defer delete(b2, alloc)
		d1, e1 := cbor.build(b1, .Cbor, {}, alloc)
		d2, e2 := cbor.build(b2, .Cbor, {}, alloc)
		defer tape.destroy_document(&d1)
		defer tape.destroy_document(&d2)
		testing.expect(t, e1 == nil && e2 == nil)
		expect_doc_changes(t, &d1, &d1, 0, alloc)
		expect_doc_changes(t, &d1, &d2, 1, alloc)
	}

	// 2. CBOR 10^20+1 vs JSON, 3. CBOR Decimal(-30,1) vs JSON, 4. CBOR -2^64 vs JSON.
	for tc in ([?]struct { cbor_bytes: []u8, eq_json, ne_json: string }{
		{{0xC2, 0x49, 0x05, 0x6B, 0xC7, 0x5E, 0x2D, 0x63, 0x10, 0x00, 0x01}, `100000000000000000001`, `100000000000000000002`},
		{{0xC4, 0x82, 0x38, 0x1D, 0x01}, `1e-30`, `2e-30`},
		{{0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF}, `-18446744073709551616`, ""},
	}) {
		cdoc, ce := cbor.build(tc.cbor_bytes, .Cbor, {}, alloc)
		j1, je1 := json.build(transmute([]u8)tc.eq_json, .Json, {}, alloc)
		defer tape.destroy_document(&cdoc)
		defer tape.destroy_document(&j1)
		testing.expect(t, ce == nil && je1 == nil)
		expect_doc_changes(t, &cdoc, &j1, 0, alloc)
		if tc.ne_json != "" {
			j2, je2 := json.build(transmute([]u8)tc.ne_json, .Json, {}, alloc)
			defer tape.destroy_document(&j2)
			testing.expect_value(t, je2, nil)
			expect_doc_changes(t, &cdoc, &j2, 1, alloc)
		}
	}
}

// H1 + M2: `diff_to_patch` loop break on `max_changes`/`too_deep`, and empty `{}`/`[]` at `depth == max_depth`.
@(test)
diff_patch_limits_and_empty_containers_at_max_depth :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// M2: Empty `{}` and `[]` at exact `max_depth` compare equal with `!too_deep`.
	for txt in ([?]string{`[[{}]]`, `[[[]]]`}) {
		a, _ := build_json(t, txt)
		b, _ := build_json(t, txt)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		r, err := diff.diff_documents(&a, &b, {max_depth = 2}, alloc)
		testing.expect(t, err == nil && !r.too_deep && len(r.changes) == 0)
		diff.destroy_result(&r)
	}

	// Non-empty container at `depth == max_depth` still marks `too_deep`.
	{
		a, _ := build_json(t, `[[[1]]]`)
		b, _ := build_json(t, `[[[1]]]`)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		r, _ := diff.diff_documents(&a, &b, {max_depth = 2}, alloc)
		testing.expect(t, r.too_deep)
		diff.destroy_result(&r)
	}

	// H1: `diff_to_patch` stops immediately at `max_changes` (labeled `break patch_loop`).
	{
		a, _ := build_json(t, `{"a":1,"b":2,"c":3,"d":4}`)
		b, _ := build_json(t, `{"a":9,"b":9,"c":9,"d":9}`)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		p, err := diff.diff_to_patch(&a, &b, {max_changes = 2}, alloc)
		testing.expect(t, err == nil && p.truncated && len(p.ops) == 2)
		diff.destroy_patch(&p)
	}

	// H1: `diff_to_patch` stops immediately on `too_deep` without emitting sibling ops after it.
	{
		a, _ := build_json(t, `{"a":{"x":1},"b":2}`)
		b, _ := build_json(t, `{"a":{"x":9},"b":99}`)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		p, err := diff.diff_to_patch(&a, &b, {max_depth = 1}, alloc)
		testing.expect(t, err == nil && p.too_deep && len(p.ops) == 0)
		diff.destroy_patch(&p)
	}
}

@(test)
diff_long_escaped_object_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	defer free_all(context.temp_allocator)

	// >256-byte escaped JSON key must not segfault in `diff_documents` or drop diffs in `diff_to_patch`.
	long_key := strings.concatenate({strings.repeat("a", 260, context.temp_allocator), `\n`, "tail"}, context.temp_allocator)
	sa := fmt.tprintf(`{{"%s":1,"keep":true}}`, long_key)
	sb := fmt.tprintf(`{{"%s":2,"keep":true}}`, long_key)
	a, a_ok := build_json(t, sa)
	b, b_ok := build_json(t, sb)
	defer tape.destroy_document(&a)
	defer tape.destroy_document(&b)
	if !a_ok || !b_ok {
		return
	}

	r, err := diff.diff_documents(&a, &b, {}, alloc)
	defer diff.destroy_result(&r)
	testing.expect(t, err == nil && len(r.changes) == 1 && r.changes[0].op == .Changed)

	r_eq, err_eq := diff.diff_documents(&a, &a, {}, alloc)
	defer diff.destroy_result(&r_eq)
	testing.expect(t, err_eq == nil && len(r_eq.changes) == 0 && r_eq.arena == nil)

	p, perr := diff.diff_to_patch(&a, &b, {}, alloc)
	defer diff.destroy_patch(&p)
	testing.expect(t, perr == nil && len(p.ops) == 1 && p.ops[0].op == .Replace)

	p_eq, perr_eq := diff.diff_to_patch(&a, &a, {}, alloc)
	defer diff.destroy_patch(&p_eq)
	testing.expect(t, perr_eq == nil && len(p_eq.ops) == 0 && p_eq.arena == nil)
}

@(test)
diff_cbor_tag5_bigfloat_and_underflow_zero :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	defer free_all(context.temp_allocator)

	// CBOR Tag-5 bigfloat [1, tag2(5)] = 5 * 2^1 = 10 wrapped in an array vs JSON [10]:
	// exercises both `hash_number` and `numbers_equal` parity.
	cbytes := []u8{0x81, 0xC5, 0x82, 0x01, 0xC2, 0x41, 0x05}
	cdoc, ce := cbor.build(cbytes, .Cbor, {}, alloc)
	jdoc, je := json.build(transmute([]u8)string(`[10]`), .Json, {}, alloc)
	defer tape.destroy_document(&cdoc)
	defer tape.destroy_document(&jdoc)
	testing.expect(t, ce == nil && je == nil)

	r, err := diff.diff_documents(&cdoc, &jdoc, {}, alloc)
	defer diff.destroy_result(&r)
	testing.expect(t, err == nil && len(r.changes) == 0)

	// Underflowing wide negative decimal normalizes to `.Int(0)` via `float_num`.
	under := strings.concatenate({"[-0.", strings.repeat("0", 4100, context.temp_allocator), "1]"}, context.temp_allocator)
	ua, _ := build_json(t, under)
	ub, _ := build_json(t, `[0]`)
	defer tape.destroy_document(&ua)
	defer tape.destroy_document(&ub)
	ru, erru := diff.diff_documents(&ua, &ub, {}, alloc)
	defer diff.destroy_result(&ru)
	testing.expect(t, erru == nil && len(ru.changes) == 0)
}

@(test)
diff_stacked_cbor_tags_and_group_attributes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Stacked CBOR tags: tag(1004, tag(1, 0)) vs tag(1004, tag(100, 0)) and vs tag(1004, 0).
	c1 := []u8{0xD9, 0x03, 0xEC, 0xC1, 0x00}
	c2 := []u8{0xD9, 0x03, 0xEC, 0xD8, 0x64, 0x00}
	c3 := []u8{0xD9, 0x03, 0xEC, 0x00}
	d1, e1 := cbor.build(c1, .Cbor, {}, alloc)
	d2, e2 := cbor.build(c2, .Cbor, {}, alloc)
	d3, e3 := cbor.build(c3, .Cbor, {}, alloc)
	defer tape.destroy_document(&d1)
	defer tape.destroy_document(&d2)
	defer tape.destroy_document(&d3)
	testing.expect(t, e1 == nil && e2 == nil && e3 == nil)

	r12, _ := diff.diff_documents(&d1, &d2, {facts = true}, alloc)
	defer diff.destroy_result(&r12)
	testing.expect(t, len(r12.changes) == 1 && r12.changes[0].op == .Fact && r12.changes[0].fact_kind == .Tag)
	testing.expect_value(t, r12.changes[0].old_text, "1004\n1")
	testing.expect_value(t, r12.changes[0].new_text, "1004\n100")

	r13, _ := diff.diff_documents(&d1, &d3, {facts = true}, alloc)
	defer diff.destroy_result(&r13)
	testing.expect(t, len(r13.changes) == 1 && r13.changes[0].old_text == "1004\n1" && r13.changes[0].new_text == "1004")

	// XML `.Group` repeated elements with differing attributes must not be skipped as quiet.
	xa, xe1 := xml.build(transmute([]u8)string(`<r><a k="1">x</a><a k="2">y</a></r>`), .Xml, {}, alloc)
	xb, xe2 := xml.build(transmute([]u8)string(`<r><a k="1">x</a><a k="9">y</a></r>`), .Xml, {}, alloc)
	defer tape.destroy_document(&xa)
	defer tape.destroy_document(&xb)
	testing.expect(t, xe1 == nil && xe2 == nil)
	xr, _ := diff.diff_documents(&xa, &xb, {facts = true}, alloc)
	defer diff.destroy_result(&xr)
	testing.expect(t, len(xr.changes) == 1 && xr.changes[0].op == .Fact && xr.changes[0].fact_kind == .Attribute)
}

@(test)
diff_key_rules_and_exact_max_changes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Identical docs with nested `--key`, moved element with nested `--key`, and genuinely missing key path.
	for tc in ([?]struct { a, b: string, rule: diff.Key_Rule, want_unused: int }{
		{`{"rows":[{"id":1,"v":"a"},{"id":2,"v":"b"}]}`, `{"rows":[{"id":1,"v":"a"},{"id":2,"v":"b"}]}`, {at = {tape.Name("rows")}, member = "id"}, 0},
		{`[{"rows":[{"id":1}]},{"x":2}]`, `[{"x":2},{"rows":[{"id":1}]}]`, {at = {tape.All{}, tape.Name("rows")}, member = "id"}, 0},
		{`{"other":[1,2]}`, `{"other":[1,2]}`, {at = {tape.Name("rows")}, member = "id"}, 1},
	}) {
		a, _ := build_json(t, tc.a)
		b, _ := build_json(t, tc.b)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		rules := [1]diff.Key_Rule{tc.rule}
		r, err := diff.diff_documents(&a, &b, {keys = rules[:]}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.unused_keys) == tc.want_unused && (tc.want_unused == 0 || r.unused_keys[0] == 0))
	}

	// Exact `max_changes = 1` with trailing equal siblings must NOT set `truncated = true`.
	{
		a, _ := build_json(t, `{"a":1,"b":2,"c":3}`)
		b, _ := build_json(t, `{"a":9,"b":2,"c":3}`)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		r, err := diff.diff_documents(&a, &b, {max_changes = 1}, alloc)
		p, perr := diff.diff_to_patch(&a, &b, {max_changes = 1}, alloc)
		defer diff.destroy_result(&r)
		defer diff.destroy_patch(&p)
		testing.expect(t, err == nil && !r.truncated && len(r.changes) == 1 && perr == nil && !p.truncated && len(p.ops) == 1)
	}

	// `diff_to_patch` continues sibling diffs after a `max_edits` array fallback when `max_changes == 0`.
	{
		a, _ := build_json(t, `{"arr":[1,2,3,4],"x":1}`)
		b, _ := build_json(t, `{"arr":[5,6,7,8],"x":2}`)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		p, err := diff.diff_to_patch(&a, &b, {max_edits = 2}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, err == nil && p.truncated && len(p.ops) == 2)
	}
}

@(test)
diff_sequence_boundaries_and_too_deep_matched :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Exact `max_edits` boundaries (even delta, odd delta, and `max(int)` overflow guard).
	for tc in ([?]struct { a, b: string, max_edits: int, want_trunc: bool, want_changes: int }{
		{`[1,2]`, `[3,4]`, 4, false, 2},
		{`[1,2]`, `[3,4]`, 3, true, 1},
		{`[1,2]`, `[3,4,5]`, 5, false, -1},
		{`[1,2]`, `[3,4,5]`, 4, true, -1},
		{`[1,2,3]`, `[1,4,3]`, max(int), false, 1},
	}) {
		a, _ := build_json(t, tc.a)
		b, _ := build_json(t, tc.b)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		r, err := diff.diff_documents(&a, &b, {max_edits = tc.max_edits}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && r.truncated == tc.want_trunc && (tc.want_changes < 0 || len(r.changes) == tc.want_changes))
	}

	// `too_deep` in keyed and set arrays exits cleanly with `too_deep = true`.
	{
		a, _ := build_json(t, `[{"id":{"k":[1]}},{"id":{"k":[2]}}]`)
		b, _ := build_json(t, `[{"id":{"k":[2]}},{"id":{"k":[1]}}]`)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		rules := []diff.Key_Rule{{member = "id"}}
		r1, e1 := diff.diff_documents(&a, &b, {keys = rules, max_depth = 2}, alloc)
		r2, e2 := diff.diff_documents(&a, &b, {arrays = .Set, max_depth = 2}, alloc)
		defer diff.destroy_result(&r1)
		defer diff.destroy_result(&r2)
		testing.expect(t, e1 == nil && r1.too_deep && e2 == nil && r2.too_deep)
	}
}

@(test)
diff_oom_and_nil_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	defer free_all(context.temp_allocator)

	long_str := strings.concatenate({strings.repeat("x", 270, context.temp_allocator), `\n`}, context.temp_allocator)
	sa := fmt.tprintf(`{{"a":[1,2,3],"b":"%s","c":{{"d":1}}}}`, long_str)
	sb := fmt.tprintf(`{{"a":[1,9,3,4],"b":"%sy","c":{{"d":2}},"e":5}}`, long_str)
	a, a_ok := build_json(t, sa)
	b, b_ok := build_json(t, sb)
	defer tape.destroy_document(&a)
	defer tape.destroy_document(&b)
	if !a_ok || !b_ok {
		return
	}

	// `mem.nil_allocator()` and zero `runtime.Allocator{}` must return `.Out_Of_Memory` without crashing.
	for bad in ([2]runtime.Allocator{mem.nil_allocator(), {}}) {
		r, err := diff.diff_documents(&a, &b, {}, bad)
		testing.expect(t, err == .Out_Of_Memory && r.arena == nil)
		diff.destroy_result(&r)

		p, perr := diff.diff_to_patch(&a, &b, {}, bad)
		testing.expect(t, perr == .Out_Of_Memory && p.arena == nil)
		diff.destroy_patch(&p)
	}

	// OOM budget sweep 0..63: every failure returns `.Out_Of_Memory`, `arena == nil`, and leaks 0 bytes.
	for budget in 0 ..< 64 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, alloc)
		defer mem.tracking_allocator_destroy(&track)

		fa := testkit.Failing{backing = mem.tracking_allocator(&track), fail_at = budget, sticky = true}
		falloc := testkit.failing_allocator(&fa)

		r, err := diff.diff_documents(&a, &b, {}, falloc)
		if err != nil {
			testing.expect(t, err == .Out_Of_Memory && r.arena == nil)
		}
		diff.destroy_result(&r)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)

		fa.count = 0
		fa.failed = false
		p, perr := diff.diff_to_patch(&a, &b, {}, falloc)
		if perr != nil {
			testing.expect(t, perr == .Out_Of_Memory && p.arena == nil)
		}
		diff.destroy_patch(&p)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}

@(test)
diff_bytes_vs_string_across_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// CBOR h'616263' (`.Bytes`) vs CBOR "abc" (`.String`) must differ with `kind_changed = true`.
	c_bytes, e1 := cbor.build([]u8{0x43, 'a', 'b', 'c'}, .Cbor, {}, alloc)
	c_str, e2 := cbor.build([]u8{0x63, 'a', 'b', 'c'}, .Cbor, {}, alloc)
	j_str, e3 := json.build(transmute([]u8)string(`"abc"`), .Json, {}, alloc)
	y_bin, e4 := yaml.build(transmute([]u8)string("!!binary YWJj\n"), .Yaml_1_2, {}, alloc)
	y_str, e5 := yaml.build(transmute([]u8)string("\"abc\"\n"), .Yaml_1_2, {}, alloc)
	m_bin, e6 := msgpack.build([]u8{0xC4, 0x03, 'a', 'b', 'c'}, .Compact, {}, alloc)
	m_str, e7 := msgpack.build([]u8{0xA3, 'a', 'b', 'c'}, .Compact, {}, alloc)
	defer {
		tape.destroy_document(&c_bytes)
		tape.destroy_document(&c_str)
		tape.destroy_document(&j_str)
		tape.destroy_document(&y_bin)
		tape.destroy_document(&y_str)
		tape.destroy_document(&m_bin)
		tape.destroy_document(&m_str)
	}
	testing.expect(t, e1 == nil && e2 == nil && e3 == nil && e4 == nil && e5 == nil && e6 == nil && e7 == nil)

	// Same binary payload across CBOR, YAML !!binary, and MessagePack bin compare equal.
	for pair in ([?][2]^tape.Document{{&c_bytes, &y_bin}, {&c_bytes, &m_bin}, {&y_bin, &m_bin}}) {
		r, err := diff.diff_documents(pair[0], pair[1], {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) == 0)
	}

	// Binary `.Bytes` vs text `.String` with identical bytes must differ with `kind_changed = true` and emit a patch op.
	for pair in ([?][2]^tape.Document{{&c_bytes, &c_str}, {&c_bytes, &j_str}, {&y_bin, &y_str}, {&m_bin, &m_str}}) {
		r, err := diff.diff_documents(pair[0], pair[1], {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) == 1 && r.changes[0].op == .Changed && r.changes[0].kind_changed)

		p, perr := diff.diff_to_patch(pair[0], pair[1], {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, perr == nil && len(p.ops) == 1 && p.ops[0].op == .Replace)
	}

	// Array-wrapped `.Bytes` vs `.String` exercises `hash_scalar` domain separation.
	c_arr_b, eb1 := cbor.build([]u8{0x81, 0x43, 'a', 'b', 'c'}, .Cbor, {}, alloc)
	c_arr_s, eb2 := cbor.build([]u8{0x81, 0x63, 'a', 'b', 'c'}, .Cbor, {}, alloc)
	defer tape.destroy_document(&c_arr_b)
	defer tape.destroy_document(&c_arr_s)
	testing.expect(t, eb1 == nil && eb2 == nil)
	ra, erra := diff.diff_documents(&c_arr_b, &c_arr_s, {}, alloc)
	defer diff.destroy_result(&ra)
	testing.expect(t, erra == nil && len(ra.changes) == 1 && ra.changes[0].kind_changed)
}

@(test)
diff_yaml_and_json5_wide_numbers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	defer free_all(context.temp_allocator)

	// 1. YAML block/quoted `-1e400` must decode as `-Inf`, NOT `+Inf`!
	y_block_neg_inf, e1 := yaml.build(transmute([]u8)string("!!float |-\n  -1e400\n"), .Yaml_1_2, {}, alloc)
	y_quoted_neg_inf, e2 := yaml.build(transmute([]u8)string("!!float \"\\x2d1e400\"\n"), .Yaml_1_2, {}, alloc)
	y_neg_inf, e3 := yaml.build(transmute([]u8)string("-.inf\n"), .Yaml_1_2, {}, alloc)
	y_pos_inf, e4 := yaml.build(transmute([]u8)string("+.inf\n"), .Yaml_1_2, {}, alloc)
	y_nan1, e5 := yaml.build(transmute([]u8)string(".nan\n"), .Yaml_1_2, {}, alloc)
	y_nan2, e6 := yaml.build(transmute([]u8)string(".nan\n"), .Yaml_1_2, {}, alloc)
	defer {
		tape.destroy_document(&y_block_neg_inf)
		tape.destroy_document(&y_quoted_neg_inf)
		tape.destroy_document(&y_neg_inf)
		tape.destroy_document(&y_pos_inf)
		tape.destroy_document(&y_nan1)
		tape.destroy_document(&y_nan2)
	}
	testing.expectf(t, e1 == nil && e2 == nil && e3 == nil && e4 == nil && e5 == nil && e6 == nil, "errs: %v %v %v %v %v %v", e1, e2, e3, e4, e5, e6)

	for doc in ([2]^tape.Document{&y_block_neg_inf, &y_quoted_neg_inf}) {
		r_eq, err_eq := diff.diff_documents(doc, &y_neg_inf, {}, alloc)
		defer diff.destroy_result(&r_eq)
		testing.expect(t, err_eq == nil && len(r_eq.changes) == 0)

		r_ne, err_ne := diff.diff_documents(doc, &y_pos_inf, {}, alloc)
		defer diff.destroy_result(&r_ne)
		testing.expect(t, err_ne == nil && len(r_ne.changes) == 1)
	}
	// NaN != NaN.
	r_nan, err_nan := diff.diff_documents(&y_nan1, &y_nan2, {}, alloc)
	defer diff.destroy_result(&r_nan)
	testing.expect(t, err_nan == nil && len(r_nan.changes) == 1)

	// 2. JSON5 & YAML `+10^20+1` keep exact integer precision (equal to JSON `10^20+1`, unequal to `+10^20+2`).
	j5_p1, je1 := json.build(transmute([]u8)string(`[+100000000000000000001]`), .Json5, {}, alloc)
	j5_p2, je2 := json.build(transmute([]u8)string(`[+100000000000000000002]`), .Json5, {}, alloc)
	j_1, je3 := json.build(transmute([]u8)string(`[100000000000000000001]`), .Json, {}, alloc)
	y_p1, ye1 := yaml.build(transmute([]u8)string("[+100000000000000000001]\n"), .Yaml_1_2, {}, alloc)
	y_z1, ye2 := yaml.build(transmute([]u8)string("[00100000000000000000001]\n"), .Yaml_1_2, {}, alloc)
	y_q1, ye3 := yaml.build(transmute([]u8)string("[!!int \"100000000000000000001\"]\n"), .Yaml_1_2, {}, alloc)
	defer {
		tape.destroy_document(&j5_p1)
		tape.destroy_document(&j5_p2)
		tape.destroy_document(&j_1)
		tape.destroy_document(&y_p1)
		tape.destroy_document(&y_z1)
		tape.destroy_document(&y_q1)
	}
	testing.expect(t, je1 == nil && je2 == nil && je3 == nil && ye1 == nil && ye2 == nil && ye3 == nil)

	for doc in ([4]^tape.Document{&j5_p1, &y_p1, &y_z1, &y_q1}) {
		r_eq, _ := diff.diff_documents(doc, &j_1, {}, alloc)
		defer diff.destroy_result(&r_eq)
		testing.expect_value(t, len(r_eq.changes), 0)

		r_ne, _ := diff.diff_documents(doc, &j5_p2, {}, alloc)
		defer diff.destroy_result(&r_ne)
		testing.expect_value(t, len(r_ne.changes), 1)
	}

	// 3. Huge >309-digit YAML quoted int stays distinct from +Inf and from +1.
	zeros := strings.repeat("0", 310, context.temp_allocator)
	huge1 := strings.concatenate({"!!int \"1", zeros, "1\"\n"}, context.temp_allocator)
	huge2 := strings.concatenate({"!!int \"1", zeros, "2\"\n"}, context.temp_allocator)
	yh1, yh1e := yaml.build(transmute([]u8)huge1, .Yaml_1_2, {}, alloc)
	yh2, yh2e := yaml.build(transmute([]u8)huge2, .Yaml_1_2, {}, alloc)
	defer tape.destroy_document(&yh1)
	defer tape.destroy_document(&yh2)
	testing.expect(t, yh1e == nil && yh2e == nil)
	rh_ne, _ := diff.diff_documents(&yh1, &yh2, {}, alloc)
	defer diff.destroy_result(&rh_ne)
	testing.expect_value(t, len(rh_ne.changes), 1)
	rh_inf, _ := diff.diff_documents(&yh1, &y_pos_inf, {}, alloc)
	defer diff.destroy_result(&rh_inf)
	testing.expect_value(t, len(rh_inf.changes), 1)
}

@(test)
diff_facts_toml_tags_msgpack_and_html :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// TOML spelled `.Tag` difference (`2024-01-02` vs `"2024-01-02"`).
	{
		ta, e1 := toml.build(transmute([]u8)string("d = 2024-01-02\n"), .Toml_1_0, {}, alloc)
		tb, e2 := toml.build(transmute([]u8)string("d = \"2024-01-02\"\n"), .Toml_1_0, {}, alloc)
		defer tape.destroy_document(&ta)
		defer tape.destroy_document(&tb)
		testing.expect(t, e1 == nil && e2 == nil && .Tag in ta.present && .Tag not_in tb.present)
		r, err := diff.diff_documents(&ta, &tb, {facts = true}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) == 1 && r.changes[0].op == .Fact && r.changes[0].fact_kind == .Tag)
		testing.expect_value(t, r.changes[0].old_text, "date-local")
		testing.expect_value(t, r.changes[0].new_text, "")
	}

	// MessagePack signed negative `ext` tag (`i8`) and `STR_TIMESTAMP` (`ext -1`).
	{
		// fixext 1 with type -5 (0xFB) and type 7 (0x07), same 1-byte payload 0x41.
		m1, e1 := msgpack.build([]u8{0xD4, 0xFB, 0x41}, .Compact, {}, alloc)
		m2, e2 := msgpack.build([]u8{0xD4, 0x07, 0x41}, .Compact, {}, alloc)
		defer tape.destroy_document(&m1)
		defer tape.destroy_document(&m2)
		testing.expect(t, e1 == nil && e2 == nil && .Tag in m1.present && .Tag in m2.present)
		r, err := diff.diff_documents(&m1, &m2, {facts = true}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) == 1 && r.changes[0].op == .Fact && r.changes[0].fact_kind == .Tag)
		testing.expect_value(t, r.changes[0].old_text, "-5")
		testing.expect_value(t, r.changes[0].new_text, "7")

		// MessagePack Timestamp `ext -1` (`1970-01-01T00:00:00Z`) vs plain string `"1970-01-01T00:00:00Z"`.
		ts, et1 := msgpack.build([]u8{0xD6, 0xFF, 0x00, 0x00, 0x00, 0x00}, .Compact, {}, alloc)
		plain, et2 := msgpack.build(transmute([]u8)string("\xb41970-01-01T00:00:00Z"), .Compact, {}, alloc)
		defer tape.destroy_document(&ts)
		defer tape.destroy_document(&plain)
		testing.expect(t, et1 == nil && et2 == nil && .Tag in ts.present && .Tag not_in plain.present)
		rt, ert := diff.diff_documents(&ts, &plain, {facts = true}, alloc)
		defer diff.destroy_result(&rt)
		testing.expect(t, ert == nil && len(rt.changes) == 1 && rt.changes[0].op == .Fact && rt.changes[0].fact_kind == .Tag)
	}

	// HTML boolean attributes and `.Group` repeated elements.
	{
		ha, e1 := html.build(transmute([]u8)string(`<input disabled><p>1</p><p>2</p>`), .Html, {}, alloc)
		hb, e2 := html.build(transmute([]u8)string(`<input><p>1</p><p>3</p>`), .Html, {}, alloc)
		defer tape.destroy_document(&ha)
		defer tape.destroy_document(&hb)
		testing.expect(t, e1 == nil && e2 == nil)
		r, err := diff.diff_documents(&ha, &hb, {facts = true}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) >= 2)
	}
}

@(test)
diff_unused_keys_truncation_old_path_dsv_and_pointer_nil :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Truncated diff must NOT report false-positive `unused_keys`.
	{
		a, _ := build_json(t, `{"a":1,"b":2,"rows":[{"id":1}]}`)
		b, _ := build_json(t, `{"a":9,"b":9,"rows":[{"id":1}]}`)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		rules := []diff.Key_Rule{{at = {tape.Name("rows")}, member = "id"}}
		r, err := diff.diff_documents(&a, &b, {keys = rules, max_changes = 1}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && r.truncated && len(r.unused_keys) == 0)
	}

	// 2. `Change.old_path` tracks moved index on keyed array elements.
	{
		a, _ := build_json(t, `[{"id":1,"v":"a"},{"id":2,"v":"b"}]`)
		b, _ := build_json(t, `[{"id":2,"v":"B"},{"id":1,"v":"a"}]`)
		defer tape.destroy_document(&a)
		defer tape.destroy_document(&b)
		rules := []diff.Key_Rule{{member = "id"}}
		r, err := diff.diff_documents(&a, &b, {keys = rules}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) == 1)
		testing.expect(t, tape.steps_equal(r.changes[0].path, {tape.Index(0), tape.Name("v")}))
		testing.expect(t, tape.steps_equal(r.changes[0].old_path, {tape.Index(1), tape.Name("v")}))
	}

	// 3. DSV `Tabular_Ext` diff & patch.
	{
		da, e1 := dsv.build(transmute([]u8)string("id,name\n1,alice\n2,bob\n"), .Csv, {}, alloc)
		db, e2 := dsv.build(transmute([]u8)string("id,name\n1,alice\n2,carol\n"), .Csv, {}, alloc)
		defer tape.destroy_document(&da)
		defer tape.destroy_document(&db)
		testing.expect(t, e1 == nil && e2 == nil)
		r, err := diff.diff_documents(&da, &db, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) == 1 && tape.steps_equal(r.changes[0].path, {tape.Index(1), tape.Name("name")}))
		p, perr := diff.diff_to_patch(&da, &db, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, perr == nil && len(p.ops) == 1 && p.ops[0].path == "/1/name")
	}

	// 4. `decode_pointer` on `mem.nil_allocator()` and zero `runtime.Allocator{}` must return `.Out_Of_Memory`.
	for bad in ([2]runtime.Allocator{mem.nil_allocator(), {}}) {
		toks, perr := diff.decode_pointer("/a/b~1c", bad)
		testing.expect(t, perr == .Out_Of_Memory && toks == nil)
	}

	// 5. Empty-vs-non-empty Myers fast path and `edit_cap == 1` replacement truncation.
	{
		e_empty, _ := build_json(t, `[]`)
		e_three, _ := build_json(t, `[1,2,3]`)
		defer tape.destroy_document(&e_empty)
		defer tape.destroy_document(&e_three)
		r1, err1 := diff.diff_documents(&e_empty, &e_three, {max_edits = 3}, alloc)
		defer diff.destroy_result(&r1)
		testing.expect(t, err1 == nil && !r1.truncated && len(r1.changes) == 3)

		r2, err2 := diff.diff_documents(&e_three, &e_empty, {max_edits = 2}, alloc)
		defer diff.destroy_result(&r2)
		testing.expect(t, err2 == nil && r2.truncated && len(r2.changes) == 1)

		a1, _ := build_json(t, `[1,2,3]`)
		b1, _ := build_json(t, `[1,9,3]`)
		defer tape.destroy_document(&a1)
		defer tape.destroy_document(&b1)
		r3, err3 := diff.diff_documents(&a1, &b1, {max_edits = 1}, alloc)
		defer diff.destroy_result(&r3)
		testing.expect(t, err3 == nil && r3.truncated && len(r3.changes) == 1)
	}
}
