package query_test

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import diff "stury:lib/ops/diff"
import "stury:lib/query"
import "stury:testkit/util"

@(test)
value_place_doc_scalars_partial_and_binary :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	alloc := h.allocator

	doc, err := build_text("{\n  \"flag\": true,\n  \"nil\": null,\n  \"esc\": \"a\\nb\",\n  \"arr\": [10, 20]\n}\n", allocator = alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	root, rs := query.document_value(h, doc, false)
	testing.expect_value(t, rs, query.Status.Ok)
	defer query.release(h, root)

	// Root object.
	rp, rok := query.value_place(root)
	testing.expect(t, rok && rp.line == 1 && rp.col == 1 && rp.byte == 0)

	// Boolean scalar.
	fv, _ := query.member(h, root, "flag")
	defer query.release(h, fv)
	fp, fok := query.value_place(fv)
	testing.expect(t, fok && fp.line == 2 && fp.col == 11)

	// Null scalar.
	nv, _ := query.member(h, root, "nil")
	defer query.release(h, nv)
	np, nok := query.value_place(nv)
	testing.expect(t, nok && np.line == 3 && np.col == 10)

	// Escaped string (`BLOCK_HAS_DOC`).
	ev, _ := query.member(h, root, "esc")
	defer query.release(h, ev)
	ep, eok := query.value_place(ev)
	testing.expect(t, eok && ep.line == 4 && ep.col == 10)

	// Constructed values return ok = false.
	built_obj, _ := query.make_object(h, 1)
	defer query.release(h, built_obj)
	_, bok := query.value_place(built_obj)
	testing.expect(t, !bok)
	_, iok := query.value_place(query.int_value(7))
	testing.expect(t, !iok)

	// Synthetic document (`fromjson`) returns ok = false.
	syn, _ := query.document_value(h, doc, false, synthetic = true)
	defer query.release(h, syn)
	_, sok := query.value_place(syn)
	testing.expect(t, !sok)

	// A binary format's document reports the byte offset with line = 0, col = 0.
	binary_text := `{"a": 1, "b": [1, 2]}`
	cdoc, cerr := build_text(binary_text, &MOCK_BINARY, allocator = alloc)
	testing.expect(t, cerr == nil)
	defer tape.destroy_document(&cdoc)
	croot, _ := query.document_value(h, cdoc, false)
	defer query.release(h, croot)
	cb, _ := query.member(h, croot, "b")
	defer query.release(h, cb)
	ce1, _ := query.element(h, cb, 1)
	defer query.release(h, ce1)
	cp, cok := query.value_place(ce1)
	testing.expect(t, cok && cp.line == 0 && cp.col == 0 && cp.byte == u64(strings.index(binary_text, "2]")))
}

@(test)
rfc6902_apply_patch_all_ops_errors_and_atomic_rollback :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// 1. All 6 ops: add (object, array insert, `-` append), remove, replace, move, copy, test (1 == 1.0).
	{
		tgt := read_text(t, h, `{"a":1,"arr":[10,30],"obj":{"x":"hi","y":"drop"},"a/b":"slash","m~n":"tilde"}`)
		defer query.release(h, tgt)
		patch := read_text(t, h, `[
			{"op":"test","path":"/a","value":1.0},
			{"op":"add","path":"/arr/1","value":20},
			{"op":"add","path":"/arr/-","value":40},
			{"op":"remove","path":"/obj/y"},
			{"op":"replace","path":"/a~1b","value":"updated"},
			{"op":"move","from":"/m~0n","path":"/moved"},
			{"op":"copy","from":"/obj/x","path":"/copied"},
			{"op":"test","path":"/arr","value":[10,20,30,40]}
		]`)
		defer query.release(h, patch)
		want := read_text(t, h, `{"a":1,"arr":[10,20,30,40],"obj":{"x":"hi"},"a/b":"updated","moved":"tilde","copied":"hi"}`)
		defer query.release(h, want)

		got, s := query.apply_patch(h, tgt, patch)
		testing.expect_value(t, s, query.Status.Ok)
		defer query.release(h, got)
		eq, _ := query.equal(h, got, want)
		testing.expect(t, eq)

		for ec in ([?][2]string{
			{`[{"op":"add","path":"","value":{"n":1}}]`, `{"n":1}`},
			{`[{"op":"replace","path":"","value":[1]}]`, `[1]`},
			{`[{"op":"add","path":"/arr/3","value":9}]`, `{"a":{"b":1},"arr":[1,2,3,9]}`},
			{`[{"op":"remove","path":"/arr/2"}]`, `{"a":{"b":1},"arr":[1,2]}`},
			{`[{"op":"add","path":"/a/b","value":2}]`, `{"a":{"b":2},"arr":[1,2,3]}`},
			{`[{"op":"copy","from":"/a","path":"/c"},{"op":"replace","path":"/c/b","value":5}]`, `{"a":{"b":1},"arr":[1,2,3],"c":{"b":5}}`},
		}) {
			et := read_text(t, h, `{"a":{"b":1},"arr":[1,2,3]}`)
			ep := read_text(t, h, ec[0])
			eg, es := query.apply_patch(h, et, ep)
			testing.expectf(t, es == .Ok, "%s refused", ec[0])
			testing.expect_value(t, as_json(h, eg), ec[1])
			query.release(h, eg)
			query.release(h, ep)
			query.release(h, et)
		}
		// B2: fast_split_ptr path must enforce depth_limit(h) unconditionally.
		old_depth := h.depth
		h.depth = 2
		dt := read_text(t, h, `{"a":{"b":{"c":1}}}`)
		dp := read_text(t, h, `[{"op":"replace","path":"/a/b/c","value":2}]`)
		_, ds := query.apply_patch(h, dt, dp)
		h.depth = old_depth
		testing.expect(t, ds == .Error && h.err.kind == .Depth && h.err.op == .Pointer)
		query.clear_error(h)
		query.release(h, dp)
		query.release(h, dt)
	}

	// 2. Atomic rollback on failed `test` after prior mutating ops: shared `tgt` MUST remain completely untouched.
	{
		tgt := read_text(t, h, `{"a":1,"nested":{"k":[1,2,3]}}`)
		defer query.release(h, tgt)
		// Convert to built mutable object so we also prove COW rollback on heap-owned containers.
		built_tgt, _ := query.built(h, tgt)
		defer query.release(h, built_tgt)
		snap := read_text(t, h, `{"a":1,"nested":{"k":[1,2,3]}}`)
		defer query.release(h, snap)

		patch := read_text(t, h, `[
			{"op":"replace","path":"/a","value":99},
			{"op":"add","path":"/nested/k/-","value":4},
			{"op":"remove","path":"/nested/k/0"},
			{"op":"test","path":"/a","value":1}
		]`)
		defer query.release(h, patch)

		got, s := query.apply_patch(h, built_tgt, patch)
		testing.expect_value(t, s, query.Status.Error)
		query.clear_error(h)
		query.release(h, got)

		still_same, _ := query.equal(h, built_tgt, snap)
		testing.expect(t, still_same)
		source_same, _ := query.equal(h, tgt, snap)
		testing.expect(t, source_same)
	}

	// 3. Move cycle rejection (proper prefix), self-move identical path, and strict pointer errors.
	{
		tgt := read_text(t, h, `{"a":{"b":{"c":1}},"arr":[1,2]}`)
		defer query.release(h, tgt)

		Bad :: struct {
			patch:  string,
			kind:   query.Error_Kind,
			detail: string,
		}
		bad_patches := [?]Bad{
			{`[{"op":"move","from":"/a","path":"/a/b"}]`, .Range, "move 'from' cannot be a proper prefix of 'path'"},
			{`[{"op":"move","from":"","path":"/a"}]`, .Range, "move 'from' cannot be a proper prefix of 'path'"},
			{`[{"op":"move","from":"/missing","path":"/x"}]`, .Range, "pointer target member not found"},
			{`[{"op":"remove","path":"/arr/-"}]`, .Range, "array index out of bounds"},
			{`[{"op":"replace","path":"/arr/-","value":9}]`, .Range, "array index out of bounds"},
			{`[{"op":"add","path":"/arr/01","value":9}]`, .Parse, "invalid array index in JSON Pointer"},
			{`[{"op":"add","path":"/arr/5","value":9}]`, .Range, "add array index out of bounds"},
			{`[{"op":"remove","path":"/nope"}]`, .Range, "target object member does not exist"},
			{`[{"op":"replace","path":"/nope","value":1}]`, .Range, "target object member does not exist"},
			{`[{"op":"add","path":"no-slash","value":1}]`, .Parse, "JSON Pointer must be empty or start with '/'"},
			{`[{"op":"add","path":"/bad~2","value":1}]`, .Parse, "invalid JSON Pointer '~' escape"},
			{`[{"op":"remove","path":""}]`, .Range, "cannot remove root document"},
			{`{"op":"add"}`, .Types, "JSON Patch must be an array"},
			{`[1]`, .Types, "patch operation must be an object"},
			{`[{"path":"/a"}]`, .Parse, "patch operation missing string 'op'"},
			{`[{"op":"frob","path":"/a"}]`, .Parse, "unknown patch op"},
			{`[{"op":"add","path":5,"value":1}]`, .Parse, "patch operation missing string 'path'"},
			{`[{"op":"add","path":"/x"}]`, .Parse, "patch operation missing 'value'"},
			{`[{"op":"copy","path":"/x"}]`, .Parse, "move/copy operation missing string 'from'"},
			{`[{"op":"test","path":"/arr","value":[1,3]}]`, .Raised, "patch test failed"},
			{`[{"op":"test","path":"/a","value":{"b":{"c":2}}}]`, .Raised, "patch test failed"},
		}
		for bp in bad_patches {
			pv := read_text(t, h, bp.patch)
			got, s := query.apply_patch(h, tgt, pv)
			testing.expectf(t, s == .Error, "expected error for %s", bp.patch)
			testing.expect_value(t, h.err.kind, bp.kind)
			testing.expect_value(t, h.err.op, query.Op.Pointer)
			testing.expect_value(t, h.err.detail, bp.detail)
			query.clear_error(h)
			query.release(h, got)
			query.release(h, pv)
		}

		// Identical path move `/a/b` -> `/a/b` succeeds as no-op.
		noop := read_text(t, h, `[{"op":"move","from":"/a/b","path":"/a/b"}]`)
		defer query.release(h, noop)
		got, s := query.apply_patch(h, tgt, noop)
		testing.expect_value(t, s, query.Status.Ok)
		defer query.release(h, got)
		eq, _ := query.equal(h, got, tgt)
		testing.expect(t, eq)

		// Non-prefix `/a` -> `/ab` succeeds!
		non_prefix := read_text(t, h, `[{"op":"move","from":"/a","path":"/ab"}]`)
		defer query.release(h, non_prefix)
		got2, s2 := query.apply_patch(h, tgt, non_prefix)
		testing.expect_value(t, s2, query.Status.Ok)
		defer query.release(h, got2)
		testing.expect(t, query.has_member(h, got2, "ab") && !query.has_member(h, got2, "a"))
	}
}

// Randomized roundtrip proof: `apply_patch(a, diff_to_patch(a, b)) == b` across 200 random mutated trees,
// destroying `doc_b` BEFORE checking equality to prove zero dangling pointers!
@(test)
rfc6902_diff_to_patch_roundtrip :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	alloc := h.allocator

	keys := [?]string{"a", "b/c", "d~e", "f", ""}
	gen_json :: proc(sb: ^strings.Builder, r: rand.Generator, keys: []string, depth: int) {
		if depth >= 3 || rand.int_max(3, r) == 0 {
			switch rand.int_max(4, r) {
			case 0:
				strings.write_string(sb, "null")
			case 1:
				strings.write_string(sb, "true" if rand.int_max(2, r) == 0 else "false")
			case 2:
				fmt.sbprintf(sb, "%d", rand.int_max(12, r) - 3)
			case 3:
				fmt.sbprintf(sb, `"s%d"`, rand.int_max(8, r))
			}
			return
		}
		if rand.int_max(2, r) == 0 {
			strings.write_byte(sb, '[')
			n := rand.int_max(8, r)
			for i in 0 ..< n {
				if i > 0 {
					strings.write_byte(sb, ',')
				}
				gen_json(sb, r, keys, depth + 1)
			}
			strings.write_byte(sb, ']')
		} else {
			strings.write_byte(sb, '{')
			wrote := 0
			for k in keys {
				if rand.int_max(2, r) == 0 {
					if wrote > 0 {
						strings.write_byte(sb, ',')
					}
					fmt.sbprintf(sb, `"%s":`, k)
					gen_json(sb, r, keys, depth + 1)
					wrote += 1
				}
			}
			strings.write_byte(sb, '}')
		}
	}

	for seed in 0 ..< 200 {
		state := rand.create(u64(seed) + 101)
		r := rand.default_random_generator(&state)
		sa := strings.builder_make(context.temp_allocator)
		sb := strings.builder_make(context.temp_allocator)
		gen_json(&sa, r, keys[:], 0)
		gen_json(&sb, r, keys[:], 0)
		str_a, str_b := strings.to_string(sa), strings.to_string(sb)

		doc_a, ea := build_text(str_a, allocator = alloc)
		doc_b, eb := build_text(str_b, allocator = alloc)
		testing.expect(t, ea == nil && eb == nil)

		patch, perr := diff.diff_to_patch(&doc_a, &doc_b, {}, alloc)
		testing.expect(t, perr == nil)

		va, _ := query.document_value(h, doc_a, false)
		patched, ps := query.apply_patch(h, va, patch.ops)
		testing.expectf(t, ps == .Ok, "seed %d apply failed: %s -> %s", seed, str_a, str_b)

		// Destroy `patch` and `doc_b` BEFORE checking equality against a fresh parse of `str_b` (no dangling pointers!).
		diff.destroy_patch(&patch)
		tape.destroy_document(&doc_b)

		vb_fresh := read_text(t, h, str_b)
		eq, _ := query.equal(h, patched, vb_fresh)
		testing.expectf(t, eq, "seed %d roundtrip mismatch: %s -> %s", seed, str_a, str_b)

		query.release(h, patched)
		query.release(h, vb_fresh)
		query.release(h, va)
		tape.destroy_document(&doc_a)
		free_all(context.temp_allocator)
	}
}

// All 15 official RFC 7396 Appendix A test vectors + deep nesting + diff_merge_patch roundtrips.
@(test)
rfc7396_merge_patch_appendix_a_and_diff :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	Case :: struct {
		target, patch, want: string,
	}
	vectors := [?]Case{
		{`{"a":"b"}`, `{"a":"c"}`, `{"a":"c"}`},
		{`{"a":"b"}`, `{"b":"c"}`, `{"a":"b","b":"c"}`},
		{`{"a":"b"}`, `{"a":null}`, `{}`},
		{`{"a":"b","b":"c"}`, `{"a":null}`, `{"b":"c"}`},
		{`{"a":["b"]}`, `{"a":"c"}`, `{"a":"c"}`},
		{`{"a":"c"}`, `{"a":["b"]}`, `{"a":["b"]}`},
		{`{"a":{"b":"c"}}`, `{"a":{"b":"d","c":null}}`, `{"a":{"b":"d"}}`},
		{`{"a":[{"b":"c"}]}`, `{"a":[1]}`, `{"a":[1]}`},
		{`["a","b"]`, `["c","d"]`, `["c","d"]`},
		{`{"a":"b"}`, `["c"]`, `["c"]`},
		{`{"a":"foo"}`, `null`, `null`},
		{`{"a":"foo"}`, `"bar"`, `"bar"`},
		{`{"e":null}`, `{"a":1}`, `{"e":null,"a":1}`},
		{`[1,2]`, `{"a":"b","c":null}`, `{"a":"b"}`},
		{`{}`, `{"a":{"bb":{"ccc":null}}}`, `{"a":{"bb":{}}}`},
	}

	for tc, i in vectors {
		tgt := read_text(t, h, tc.target)
		pat := read_text(t, h, tc.patch)
		want := read_text(t, h, tc.want)
		got, s := query.apply_merge_patch(h, tgt, pat)
		testing.expectf(t, s == .Ok, "vector %d status %v", i, s)
		eq, _ := query.equal(h, got, want)
		testing.expectf(t, eq, "vector %d failed: %s + %s", i, tc.target, tc.patch)
		query.release(h, got)
		query.release(h, tgt)
		query.release(h, pat)
		query.release(h, want)
	}

	// diff_merge_patch -> apply_merge_patch roundtrip.
	{
		a := read_text(t, h, `{"title":"Goodbye!","author":{"givenName":"John","familyName":"Doe"},"tags":["example","sample"],"content":"This will be unchanged"}`)
		b := read_text(t, h, `{"title":"Hello!","phoneNumber":"+01-123-456-7890","author":{"givenName":"John"},"tags":["example"],"content":"This will be unchanged"}`)
		defer query.release(h, a)
		defer query.release(h, b)

		mp, ds := query.diff_merge_patch(h, a, b)
		testing.expect_value(t, ds, query.Status.Ok)
		defer query.release(h, mp)

		applied, as := query.apply_merge_patch(h, a, mp)
		testing.expect_value(t, as, query.Status.Ok)
		defer query.release(h, applied)

		eq, _ := query.equal(h, applied, b)
		testing.expect(t, eq)
	}

	// Deep nesting proof (2,000 levels of nested objects) with explicit heap stack.
	{
		h_deep: query.Heap
		query.heap_init(&h_deep, h.allocator, depth = 3000)
		defer query.heap_destroy(&h_deep)

		build_deep_obj :: proc(h: ^query.Heap, depth: int, leaf: query.Value) -> query.Value {
			cur := leaf
			for _ in 0 ..< depth {
				o, _ := query.make_object(h, 1)
				_ = query.object_put(h, &o, query.text_borrowed("k"), cur)
				cur = o
			}
			return cur
		}
		a := build_deep_obj(&h_deep, 2000, query.int_value(1))
		b := build_deep_obj(&h_deep, 2000, query.int_value(2))
		defer query.release(&h_deep, a)
		defer query.release(&h_deep, b)

		mp, ds := query.diff_merge_patch(&h_deep, a, b)
		testing.expect_value(t, ds, query.Status.Ok)
		defer query.release(&h_deep, mp)

		applied, as := query.apply_merge_patch(&h_deep, a, mp)
		testing.expect_value(t, as, query.Status.Ok)
		defer query.release(&h_deep, applied)

		eq, es := query.equal(&h_deep, applied, b)
		testing.expect(t, es == .Ok && eq)
	}
}

// A `.Group` document roundtrip through `diff_to_patch` + `apply_patch` (`built_deep`), and partial-doc taint guard.
@(test)
patch_group_roundtrip_and_partial_doc_taint :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	alloc := h.allocator

	// `.Group` scalar->group and nested group materialization via `built_deep`.
	for tc in ([?][3]string{
		{`{"r": {"a": "1"}}`, `{"r": {"a": "1", "a": "2"}}`, `{"r":{"a":["1","2"]}}`},
		{`{"r": null}`, `{"r": {"x": {"a": "1", "a": "2"}}}`, `{"r":{"x":{"a":["1","2"]}}}`},
		{`{"r": {"a": "1", "a": "1"}}`, `{"r": {"a": "1", "a": "2"}}`, `{"r":{"a":["1","2"]}}`},
	}) {
		xa, ea := build_text(tc[0], &MOCK_MARKUP, allocator = alloc)
		xb, eb := build_text(tc[1], &MOCK_MARKUP, allocator = alloc)
		testing.expect(t, ea == nil && eb == nil)

		p, perr := diff.diff_to_patch(&xa, &xb, {}, alloc)
		testing.expect(t, perr == nil)

		va, _ := query.document_value(h, xa, false)
		patched, ps := query.apply_patch(h, va, p.ops)
		testing.expect_value(t, ps, query.Status.Ok)

		diff.destroy_patch(&p)
		tape.destroy_document(&xb)

		want := read_text(t, h, tc[2])
		eq, _ := query.equal(h, patched, want)
		testing.expectf(t, eq, "Group patch roundtrip failed for %s -> %s", tc[0], tc[1])

		query.release(h, patched)
		query.release(h, want)
		query.release(h, va)
		tape.destroy_document(&xa)
	}

	// M3: Partial documents must fail and set `h.tainted = true` in `apply_patch`, `apply_merge_patch`, `diff_merge_patch`.
	{
		demand, derr := tape.demand_of({{tape.Name("a")}}, allocator = alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_demand(&demand)
		pdoc, perr := scan_text(`{"a":1,"b":2}`, &demand, allocator = alloc)
		testing.expect(t, perr == nil)
		defer tape.destroy_document(&pdoc)

		pv, _ := query.document_value(h, pdoc, false)
		defer query.release(h, pv)
		full := read_text(t, h, `{"a":1}`)
		defer query.release(h, full)
		empty_patch := read_text(t, h, `[]`)
		defer query.release(h, empty_patch)
		merge_obj := read_text(t, h, `{"a":2}`)
		defer query.release(h, merge_obj)

		h.tainted = false
		r1, s1 := query.apply_patch(h, pv, []diff.Patch_Op{})
		testing.expect(t, s1 == .Error && h.tainted)
		query.clear_error(h)
		query.release(h, r1)

		h.tainted = false
		r2, s2 := query.apply_patch(h, pv, empty_patch)
		testing.expect(t, s2 == .Error && h.tainted)
		query.clear_error(h)
		query.release(h, r2)

		h.tainted = false
		r3, s3 := query.apply_merge_patch(h, pv, merge_obj)
		testing.expect(t, s3 == .Error && h.tainted)
		query.clear_error(h)
		query.release(h, r3)

		h.tainted = false
		r4, s4 := query.diff_merge_patch(h, pv, full)
		testing.expect(t, s4 == .Error && h.tainted)
		query.clear_error(h)
		query.release(h, r4)
	}
}

@(test)
rfc7396_merge_patch_leaves_its_inputs_alone :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	tgt := read_text(t, h, `{"a":{"b":1,"c":2},"d":[1]}`)
	defer query.release(h, tgt)
	pat := read_text(t, h, `{"a":{"b":null,"e":{"f":null}},"d":null,"g":null}`)
	defer query.release(h, pat)
	got, s := query.apply_merge_patch(h, tgt, pat)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, got)
	testing.expect_value(t, as_json(h, got), `{"a":{"c":2,"e":{}}}`)
	testing.expect_value(t, as_json(h, tgt), `{"a":{"b":1,"c":2},"d":[1]}`)
	testing.expect_value(t, as_json(h, pat), `{"a":{"b":null,"e":{"f":null}},"d":null,"g":null}`)

	same, ds := query.diff_merge_patch(h, tgt, tgt)
	testing.expect_value(t, ds, query.Status.Ok)
	defer query.release(h, same)
	testing.expect_value(t, as_json(h, same), `{}`)
}

@(test)
value_place_columns_count_characters_after_multibyte_text_tabs_and_crlf :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	text := "{\n  \"é\": \"ü\", \"k\":\tnull,\r\n  \"z\": [1,\r\n\t 2]\r\n}\n"
	root := read_text(t, h, text)
	defer query.release(h, root)

	Case :: struct {
		key:    string,
		needle: string,
		line:   u64,
		col:    u64,
	}
	for c in ([]Case{
		{"é", `"ü"`, 2, 8},
		{"k", "null", 2, 18},
		{"z", "[1", 3, 8},
	}) {
		v, s := query.member(h, root, c.key)
		testing.expect_value(t, s, query.Status.Ok)
		place, ok := query.value_place(v)
		testing.expect_value(t, place, tape.Place{byte = u64(strings.index(text, c.needle)), line = c.line, col = c.col, ok = true})
		testing.expect(t, ok, c.key)
		query.release(h, v)
	}

	z, _ := query.member(h, root, "z")
	defer query.release(h, z)
	two, _ := query.element(h, z, 1)
	defer query.release(h, two)
	place, ok := query.value_place(two)
	testing.expect(t, ok)
	testing.expect_value(t, place, tape.Place{byte = u64(strings.index(text, "2]")), line = 4, col = 3, ok = true})
}

@(test)
value_place_attribute_fact_and_no_parent_fact_leak :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	alloc := h.allocator

	src := "<root>\n  <!-- note -->\n  <a href=\"/about\" title=\"hi\">About</a>\n</root>\n"
	doc, err := build_text(`{"a":"About"}`, allocator = alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	// Attach synthetic attribute and comment facts referencing spans in `src`.
	doc.src = transmute([]u8)src
	href_lo := u64(strings.index(src, `href="/about"`))
	href_hi := href_lo + u64(len(`href="/about"`))
	title_lo := u64(strings.index(src, `title="hi"`))
	title_hi := title_lo + u64(len(`title="hi"`))
	com_lo := u64(strings.index(src, `<!-- note -->`))

	f_com := tape.Fact{kind = .Comment, node = tape.ROOT, lo = com_lo, n = u32(len(`<!-- note -->`))}
	f_href, ok1 := tape.attribute_fact(tape.ROOT, href_lo, 4, href_hi)
	f_title, ok2 := tape.attribute_fact(tape.ROOT, title_lo, 5, title_hi)
	testing.expect(t, ok1 && ok2)
	facts := make([]tape.Fact, 3, alloc)
	facts[0], facts[1], facts[2] = f_com, f_href, f_title
	doc.facts = facts
	doc.present = {.Comment, .Attribute}

	root, rs := query.document_value(h, doc, false)
	testing.expect_value(t, rs, query.Status.Ok)
	defer query.release(h, root)

	// Single attribute read (`read_attributes` with `one = true`).
	href_val, hs := query.fact_read(h, root, .Attribute, "href", is_attr = true)
	testing.expect_value(t, hs, query.Status.Ok)
	defer query.release(h, href_val)
	testing.expect_value(t, query.text_of(href_val), "/about")
	testing.expect(t, query.has_doc_origin(href_val))

	hp, hok := query.value_place(href_val)
	testing.expect(t, hok)
	testing.expect_value(t, hp, tape.Place{byte = u64(strings.index(src, `/about`)), line = 3, col = 12, ok = true})

	// Parent element facts must NOT leak onto the returned attribute string.
	leaked_com, lcs := query.fact_read(h, href_val, .Comment)
	testing.expect_value(t, lcs, query.Status.Ok)
	testing.expect_value(t, leaked_com.kind, query.Kind.Null)
	leaked_attrs, las := query.fact_read(h, href_val, .Attribute)
	testing.expect_value(t, las, query.Status.Ok)
	testing.expect_value(t, leaked_attrs.kind, query.Kind.Null)

	// Full attributes object (`read_attributes` with `one = false`).
	attrs_obj, as := query.fact_read(h, root, .Attribute)
	testing.expect_value(t, as, query.Status.Ok)
	defer query.release(h, attrs_obj)
	title_val, ts := query.member(h, attrs_obj, "title")
	testing.expect_value(t, ts, query.Status.Ok)
	defer query.release(h, title_val)
	tp, tok := query.value_place(title_val)
	testing.expect(t, tok)
	testing.expect_value(t, tp, tape.Place{byte = u64(strings.index(src, `hi"`)), line = 3, col = 27, ok = true})

	// Detach borrowed doc cleanly drops the fact origin without leaking.
	det, dts := query.detach_borrowed(h, href_val)
	testing.expect_value(t, dts, query.Status.Ok)
	defer query.release(h, det)
	testing.expect_value(t, query.text_of(det), "/about")
	_, dok := query.value_place(det)
	testing.expect(t, !dok)

	// In-place append on a `BLOCK_HAS_FACT` string must copy into a fresh block rather than overwriting the tail slot.
	acc := query.retain(href_val)
	defer query.release(h, acc)
	testing.expect_value(t, query.text_append(h, &acc, "/more"), query.Status.Ok)
	testing.expect_value(t, query.text_of(acc), "/about/more")

	// `value_origin_path` clears `out` even when fact index is out of bounds.
	np: tape.Node_Path
	defer tape.destroy_node_path(&np)
	pok, _ := query.value_origin_path(h, href_val, &np)
	testing.expect(t, pok && len(np.segs) > 0)
	d_fact, _, dfok := query.value_origin_fact(href_val)
	testing.expect(t, dfok)
	orig_facts := d_fact.facts
	d_fact.facts = nil
	pok2, _ := query.value_origin_path(h, href_val, &np)
	d_fact.facts = orig_facts
	testing.expect(t, !pok2 && len(np.segs) == 0 && len(np.text) == 0)
}
