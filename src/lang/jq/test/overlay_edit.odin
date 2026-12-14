package jq_tests

import "base:runtime"
import "core:bytes"
import "core:mem"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
Overlay_Format :: enum {
	Json,
	Jsonc,
	Toml,
	Cbor,
	Xml,
}

@(private = "file")
build_overlay_doc :: proc(t: ^testing.T, kind: Overlay_Format, src: []u8, alloc: runtime.Allocator, loc := #caller_location) -> tape.Document {
	doc: tape.Document
	err: tape.Error
	switch kind {
	case .Json:  doc, err = json.build(src, .Json, {}, alloc)
	case .Jsonc: doc, err = json.build(src, .Jsonc, {}, alloc)
	case .Toml:  doc, err = toml.build(src, .Toml_1_0, {}, alloc)
	case .Cbor:  doc, err = cbor.build(src, .Cbor, {}, alloc)
	case .Xml:   doc, err = mock_xml_build(src, alloc)
	}
	testing.expectf(t, err == nil, "build %v failed: %v", kind, err, loc = loc)
	return doc
}

@(private = "file")
expect_jq_overlay_commit :: proc(t: ^testing.T, kind: Overlay_Format, src: []u8, expr: string, want: []u8, reconcile := false, allocator := runtime.Allocator{}, loc := #caller_location) {
	alloc := allocator if allocator.procedure != nil else runtime.heap_allocator()
	doc := build_overlay_doc(t, kind, src, alloc, loc)
	prog, perrs := jq.compile(expr, {}, alloc)
	defer jq.destroy_program(prog)
	testing.expect_value(t, len(perrs), 0, loc = loc)

	h: query.Heap
	query.heap_init(&h, alloc)
	defer query.heap_destroy(&h)

	inp, ov, st := query.overlay_from_doc(&h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok, loc = loc)
	keep := query.retain(inp) if reconcile else query.NULL
	defer if reconcile { query.release(&h, keep) }

	run: jq.Run
	jq.run_init(&run, prog, &h, nil)
	defer jq.run_destroy(&run)
	outs := Outputs{h = &h}
	defer delete(outs.vals)

	testing.expect_value(t, jq.run_value(&run, inp, collect, &outs), jq.Run_End.Done, loc = loc)
	testing.expect_value(t, len(outs.vals), 1, loc = loc)
	defer for v in outs.vals { query.release(&h, v) }
	testing.expect(t, h.write_fact == nil && h.write_fact_data == nil, loc = loc)

	target_ov := ov
	if reconcile {
		testing.expect(t, query.reconcile_overlay(&h, ov, outs.vals[0]) == nil, loc = loc)
	} else {
		ok: bool
		target_ov, _, ok = query.overlay_handle(outs.vals[0])
		testing.expect(t, ok, loc = loc)
	}
	res: edit.Commit_Result
	cerr: edit.Error
	switch kind {
	case .Json:  res, cerr = json.commit(target_ov, .Json, {}, alloc)
	case .Jsonc: res, cerr = json.commit(target_ov, .Jsonc, {}, alloc)
	case .Toml:  res, cerr = toml.commit(target_ov, .Toml_1_0, {}, alloc)
	case .Cbor:  res, cerr = cbor.commit(target_ov, .Cbor, {}, alloc)
	case .Xml:   return
	}
	testing.expectf(t, cerr == nil, "commit %v %q failed: %v", kind, expr, cerr, loc = loc)
	defer edit.destroy_commit_result(&res)
	if kind == .Cbor {
		testing.expectf(t, bytes.equal(res.bytes, want), "got %x, want %x", res.bytes, want, loc = loc)
	} else {
		testing.expect_value(t, string(res.bytes), string(want), loc = loc)
	}
}

@(private = "file")
eval_jq_overlay_json :: proc(
	t: ^testing.T,
	kind: Overlay_Format,
	src: []u8,
	expr: string,
	hooks: ^jq.Hooks = nil,
	want_clean_ov := false,
	want_err_msg := "",
	loc := #caller_location,
) -> string {
	alloc := runtime.heap_allocator()
	doc := build_overlay_doc(t, kind, src, alloc, loc)
	prog, perrs := jq.compile(expr)
	defer jq.destroy_program(prog)
	testing.expectf(t, len(perrs) == 0, "compile %q errors: %d", expr, len(perrs), loc = loc)

	h: query.Heap
	query.heap_init(&h, alloc)
	defer query.heap_destroy(&h)

	inp, ov, st := query.overlay_from_doc(&h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok, loc = loc)
	keep := query.retain(inp) if want_clean_ov else query.NULL
	defer if want_clean_ov { query.release(&h, keep) }

	run: jq.Run
	jq.run_init(&run, prog, &h, nil, hooks)
	defer jq.run_destroy(&run)
	outs := Outputs{h = &h}
	defer delete(outs.vals)

	end := jq.run_value(&run, inp, collect, &outs)
	defer for v in outs.vals { query.release(&h, v) }
	if want_err_msg != "" {
		testing.expect_value(t, end, jq.Run_End.Failed, loc = loc)
		e := query.take_error(&h)
		msg := jq.error_message(&h, &e, alloc)
		defer delete(msg, alloc)
		query.destroy_error(&h, &e)
		testing.expect_value(t, msg, want_err_msg, loc = loc)
		return ""
	}
	testing.expect_value(t, end, jq.Run_End.Done, loc = loc)
	if want_clean_ov { testing.expect(t, !ov.dirty, loc = loc) }
	if len(outs.vals) == 0 { return "" }
	buf := make([dynamic]u8, alloc)
	testing.expect_value(t, query.write_json(&h, &buf, outs.vals[0]), query.Status.Ok, loc = loc)
	return string(buf[:])
}

@(test)
jq_fact_writes_and_reconcile_across_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Commit_Case :: struct {
		kind:      Overlay_Format,
		src:       []u8,
		expr:      string,
		want:      []u8,
		reconcile: bool,
	}
	for tc in ([?]Commit_Case{
		{.Jsonc, transmute([]u8)string("{\n  // old note\n  \"a\": 1,\n  \"b\": 2\n}\n"), `.a = 42 | .a.@comment = "new note" | .b.@comment_inline = "side"`, transmute([]u8)string("{\n  // new note\n  \"a\": 42,\n  \"b\": 2 // side\n}\n"), false},
		{.Toml, transmute([]u8)string("name = \"hello\"\ncount = 1\n"), `.name.@style = "single" | .name.@comment = "top" | .count = 7`, transmute([]u8)string("# top\nname = 'hello'\ncount = 7\n"), false},
		{.Cbor, []u8{0xa1, 0x61, 'a', 0x41, 0x05}, `.a.@tag = 24`, []u8{0xa1, 0x61, 'a', 0xd8, 0x18, 0x41, 0x05}, false},
		{.Cbor, []u8{0xa1, 0x61, 'a', 0x05}, `.a.@tag = 9223372036854775807`, []u8{0xa1, 0x61, 'a', 0xdb, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x05}, false},
		{.Jsonc, transmute([]u8)string("{\n  \"a\": 1\n}\n"), `.b = 99 | .b.@comment = "note"`, transmute([]u8)string("{\n  \"a\": 1,\n  // note\n  \"b\": 99\n}\n"), false},
		{.Json, transmute([]u8)string(`{"a":1,"b":2}`), `.a = .`, transmute([]u8)string(`{"a":{"a":1,"b":2},"b":2}`), false},
		{.Toml, transmute([]u8)string("a = 1\n"), `.b = 99 | .b.@comment = "note"`, transmute([]u8)string("a = 1\n# note\nb = 99\n"), false},
		// Reconcile arbitrary rebuilt object back into Overlay: `.a` keeps its exact `{ "x" :  1 }` spacing!
		{.Json, transmute([]u8)string("{\n  \"a\": { \"x\" :  1 },\n  \"b\": 2\n}\n"), `{a: .a, b: (.b + 10)}`, transmute([]u8)string("{\n  \"a\": { \"x\" :  1 },\n  \"b\": 12\n}\n"), true},
	}) {
		expect_jq_overlay_commit(t, tc.kind, tc.src, tc.expr, tc.want, reconcile = tc.reconcile)
	}
}

@(test)
jq_overlay_cow_aliasing_backtracking_css_u64_tag_and_group1 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. COW aliasing `[., (.a = 2)]` must not dirty the original overlay.
	{
		got := eval_jq_overlay_json(t, .Json, transmute([]u8)string(`{"a": 1}`), `[., (.a = 2)]`, want_clean_ov = true)
		defer delete(got, alloc)
		testing.expect_value(t, got, `[{"a":1},{"a":2}]`)
	}

	// 2. Out-of-range `u64` CBOR tag rejection.
	_ = eval_jq_overlay_json(
		t, .Cbor, []u8{0xa1, 0x61, 'a', 0x05}, `.a.@tag = 18446744073709551615`,
		want_err_msg = "a tag number is an integer from -9223372036854775808 to 9223372036854775807",
	)

	// 3. `css` on XML `.Overlay` and XML `.Group` after `.Container_Delta`!
	{
		hooks := jq.Hooks{markup = xml_markup}
		src := transmute([]u8)string(`<r><a class="hit">1</a><a class="hit">2</a><b>keep</b></r>`)
		got := eval_jq_overlay_json(t, .Xml, src, `[css(".hit")]`, &hooks)
		defer delete(got, alloc)
		testing.expect_value(t, got, `["1","2"]`)

		// Verify XML `.Group` on `.Container_Delta` (delete `<b>` -> `.r.a` still groups both `<a>` elements!)
		doc := build_overlay_doc(t, .Xml, src, alloc)
		defer tape.destroy_document(&doc)
		h: query.Heap; query.heap_init(&h, alloc); defer query.heap_destroy(&h)
		inp, ov, st := query.overlay_from_doc(&h, doc, doc_owned = false)
		testing.expect_value(t, st, query.Status.Ok)
		defer query.release(&h, inp)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
		rh, _ := edit.handle_for_base(ov, rn)
		testing.expect(t, edit.del_member(ov, rh, "b") == nil)
		r_v, r_st := query.member(&h, inp, "r"); testing.expect_value(t, r_st, query.Status.Ok); defer query.release(&h, r_v)
		a_v, a_st := query.member(&h, r_v, "a"); testing.expect_value(t, a_st, query.Status.Ok); defer query.release(&h, a_v)
		testing.expect_value(t, query.type_of(a_v), query.Type.Array)
		testing.expect_value(t, query.length_of(&h, a_v), 2)
	}
}

@(test)
jq_overlay_same_ov_cow_facts_decode_css_and_reconcile_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	hooks := jq.Hooks{markup = xml_markup}

	Eval_Case :: struct {
		kind:  Overlay_Format,
		src:   string,
		expr:  string,
		want:  string,
		hooks: ^jq.Hooks,
	}
	xml_src :: `<r><a>1</a><a>2</a><b>keep</b></r>`
	for c in ([?]Eval_Case{
		// Same-overlay assignments & COW del.
		{.Json, `{"a":{"x":1},"b":0}`, `.b = .a`, `{"a":{"x":1},"b":{"x":1}}`, nil},
		{.Json, `{"a":1,"b":0}`, `.a = 42 | .b = .a`, `{"a":42,"b":42}`, nil},
		{.Json, `[10,20]`, `.[1] = .[0]`, `[10,10]`, nil},
		{.Json, `{"a":{"x":1},"b":0}`, `setpath(["b"]; .a)`, `{"a":{"x":1},"b":{"x":1}}`, nil},
		{.Json, `{"a":{"x":1}}`, `.a = .a.x`, `{"a":1}`, nil},
		{.Json, `{"a":1,"b":2}`, `.a = .`, `{"a":{"a":1,"b":2},"b":2}`, nil},
		{.Json, `{"a":42}`, `.a = .a`, `{"a":42}`, nil},
		{.Json, `{"a":1,"b":2}`, `[., del(.a)]`, `[{"a":1,"b":2},{"b":2}]`, nil},
		// Fact writes COW isolation, backtracking, and scalar created fact write.
		{.Jsonc, `{"a":1}`, `[., (.a.@comment = "x")] | map(.a.@comment)`, `[null,["x"]]`, nil},
		{.Jsonc, `{"a":1}`, `[., (.x = 1)][1] | (.a |= (.@comment = "x")) | [.x, .a, .a.@comment]`, `[1,1,["x"]]`, nil},
		{.Jsonc, `{"a":"hi\nthere"}`, `[., (.x = 1)][1] | (.a |= (.@comment = "x")) | [.x, .a, .a.@comment]`, `[1,"hi\nthere",["x"]]`, nil},
		{.Jsonc, `{"a":1}`, `[., (.x = 1)][0] | (.a |= (.@comment = "x")) | [.x, .a, .a.@comment]`, `[null,1,["x"]]`, nil},
		{.Jsonc, `{"a":1}`, `(try (.x = 1 | error("boom")) catch empty) // . | (.a |= (.@comment = "x")) | [.a, .a.@comment]`, `[1,["x"]]`, nil},
		{.Jsonc, `{"a":1,"b":2}`, `.a |= (.@comment = "cx") | .b |= (.@comment = "cy") | [.a.@comment, .b.@comment]`, `[["cx"],["cy"]]`, nil},
		{.Jsonc, `{"a":1}`, `. as $orig | (.a.@comment = "x") | $orig.a.@comment`, `null`, nil},
		{.Jsonc, `{"a":1}`, `[., (.@comment = "x")] | map(.@comment)`, `[null,["x"]]`, nil},
		{.Jsonc, `{"a":1}`, `. as $orig | (.a | .@comment = "x") | $orig.a.@comment`, `null`, nil},
		{.Jsonc, `{"a":1}`, `(try (.a.@comment = "x" | error("boom")) catch empty) // . | .a.@comment`, `null`, nil},
		{.Jsonc, `{"a":1}`, `. as $orig | (try (.a.@comment = "x" | error("boom")) catch "err") | $orig.a.@comment`, `null`, nil},
		{.Jsonc, `{"a":1}`, `{w: .} | .w.a.@comment = "x" | .w.a.@comment`, `["x"]`, nil},
		{.Jsonc, `{"a":1}`, `.b = 99 | .b.@comment = "note" | [.b, .b.@comment]`, `[99,["note"]]`, nil},
		{.Jsonc, `{"a":{"x":1}}`, `(.b = .a | .b.x.@comment = "z") | [.a.x.@comment, .b.x.@comment]`, `[null,["z"]]`, nil},
		// `text_of` on `.Overlay` wrapping `SPELLING_DECODE` base scalar.
		{.Jsonc, `{"s": "a\nb"}`, `.s |= (.@comment = "note" | . + "!")`, `{"s":"a\nb!"}`, nil},
		{.Xml, `<r><a>hi &amp; bye</a></r>`, `.r.a |= (.@comment = "c" | . + "!")`, `{"r":{"a":"hi & bye!"}}`, nil},
		// `css()` over edited XML `.Overlay` and grouped XML `.Base_Ref` copy.
		{.Xml, xml_src, `.r.a[0].&class = "hit" | [css(".hit")]`, `["1"]`, &hooks},
		{.Xml, xml_src, `del(.r.a[0]) | [css("a")]`, `["2"]`, &hooks},
		{.Xml, xml_src, `.r.c = "new" | .r.c.&class = "hit" | [css(".hit")]`, `["new"]`, &hooks},
		{.Xml, xml_src, `.r.a[0].&class = "hit" | css(".hit") |= . + "!" | .r.a`, `["1!","2"]`, &hooks},
		{.Xml, xml_src, `(.copy = .r | .copy.a)`, `["1","2"]`, &hooks},
	}) {
		got := eval_jq_overlay_json(t, c.kind, transmute([]u8)c.src, c.expr, c.hooks)
		defer delete(got, alloc)
		testing.expectf(t, got == c.want, "%s on %s: got %s, want %s", c.expr, c.src, got, c.want)
	}
}

@(test)
css_over_overlay_dirtied_mid_iteration_is_safe_and_leak_free :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	{
		xdoc := build_overlay_doc(t, .Xml, transmute([]u8)string(`<r><a>1</a><a>2</a><a>3</a><b>keep</b></r>`), alloc)
		prog, perrs := jq.compile(`css("a")`, {}, alloc)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap; query.heap_init(&h, alloc); defer query.heap_destroy(&h)
		inp, ov, st := query.overlay_from_doc(&h, xdoc, doc_owned = true)
		testing.expect_value(t, st, query.Status.Ok)
		rn, rok := tape.member(tape.Reader{doc = &xdoc}, tape.ROOT, "r")
		testing.expect_value(t, rok, tape.Presence.Found)

		Sink :: struct { t: ^testing.T, ov: ^edit.Overlay, rn: tape.Node_Index, mutated: bool, got: [dynamic]string }
		sink := Sink{t = t, ov = ov, rn = rn, got = make([dynamic]string, alloc)}
		defer { for s in sink.got { delete(s, alloc) }; delete(sink.got) }

		on_out :: proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
			s := (^Sink)(data); defer query.release(h, v)
			buf := make([dynamic]u8, h.allocator); defer delete(buf)
			testing.expect_value(s.t, query.write_json(h, &buf, v), query.Status.Ok)
			cloned, cerr := make([]u8, len(buf), h.allocator); testing.expect(s.t, cerr == nil)
			copy(cloned, buf[:]); append(&s.got, string(cloned))
			if !s.mutated {
				s.mutated = true
				rh, herr := edit.handle_for_base(s.ov, s.rn); testing.expect(s.t, herr == nil)
				testing.expect(s.t, edit.del_member(s.ov, rh, "b") == nil)
				testing.expect(s.t, edit.del_member(s.ov, rh, "a") == nil)
				testing.expect(s.t, s.ov.dirty)
			}
			return true
		}

		hooks := jq.Hooks{markup = xml_markup}
		run: jq.Run; jq.run_init(&run, prog, &h, nil, &hooks); defer jq.run_destroy(&run)
		testing.expect_value(t, jq.run_value(&run, inp, on_out, &sink), jq.Run_End.Done)
		testing.expect_value(t, len(sink.got), 3)
		if len(sink.got) == 3 {
			testing.expect_value(t, sink.got[0], `"1"`)
			testing.expect_value(t, sink.got[1], `"2"`)
			testing.expect_value(t, sink.got[2], `"3"`)
		}
	}

	testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "leaks=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
}

@(test)
multiple_simultaneous_overlays_do_not_clobber_each_other :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	{
		// 1. Two independent overlays live on one Heap (`$other` global + input `.`).
		in_doc := build_overlay_doc(t, .Jsonc, transmute([]u8)string("{\n  // in note\n  \"a\": 1,\n  \"b\": 2\n}\n"), alloc)
		other_doc := build_overlay_doc(t, .Jsonc, transmute([]u8)string("{\n  // other note\n  \"x\": 10,\n  \"y\": 20\n}\n"), alloc)

		prog, perrs := jq.compile(`($other | .x = 99 | .x.@comment = "other edit") as $m | .a = $m.x | .a.@comment = "in edit" | .b = $other.y`, {variables = {"other"}}, alloc)
		defer jq.destroy_program(prog); testing.expect_value(t, len(perrs), 0)

		h: query.Heap; query.heap_init(&h, alloc); defer query.heap_destroy(&h)
		in_val, _, in_st := query.overlay_from_doc(&h, in_doc, doc_owned = true); testing.expect_value(t, in_st, query.Status.Ok)
		other_val, other_ov, other_st := query.overlay_from_doc(&h, other_doc, doc_owned = true); testing.expect_value(t, other_st, query.Status.Ok)
		defer query.release(&h, other_val)
		testing.expect(t, h.write_fact == nil && h.write_fact_data == nil)

		globals := [3]query.Value{query.NULL, query.NULL, other_val}
		run: jq.Run; jq.run_init(&run, prog, &h, globals[:]); defer jq.run_destroy(&run)
		outs := Outputs{h = &h}; defer delete(outs.vals)
		testing.expect_value(t, jq.run_value(&run, in_val, collect, &outs), jq.Run_End.Done)
		testing.expect_value(t, len(outs.vals), 1)
		defer for v in outs.vals { query.release(&h, v) }
		testing.expect(t, h.write_fact == nil && h.write_fact_data == nil && !other_ov.dirty)

		out_ov, ok := query.value_overlay(outs.vals[0]); testing.expect(t, ok)
		res, cerr := json.commit(out_ov, .Jsonc, {}, alloc); testing.expect(t, cerr == nil); defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  // in edit\n  \"a\": 99,\n  \"b\": 20\n}\n")

		ox, oxs := query.member(&h, other_val, "x"); testing.expect_value(t, oxs, query.Status.Ok); defer query.release(&h, ox)
		oxc, oxcs := query.fact_read(&h, ox, .Comment); testing.expect_value(t, oxcs, query.Status.Ok); defer query.release(&h, oxc)
		buf := make([dynamic]u8, alloc); defer delete(buf)
		testing.expect_value(t, query.write_json(&h, &buf, oxc), query.Status.Ok)
		testing.expect_value(t, string(buf[:]), `["other note"]`)
	}

	{
		// 2. Fact write on a constructed object (`{x: 1} | .@style = "flow"`) alongside an input overlay.
		in_doc := build_overlay_doc(t, .Jsonc, transmute([]u8)string("{\n  // keep me\n  \"a\": 1\n}\n"), alloc)
		prog, perrs := jq.compile(`[({x: 1} | .@style = "flow"), (.a.@comment = "updated")]`, {}, alloc)
		defer jq.destroy_program(prog); testing.expect_value(t, len(perrs), 0)

		h: query.Heap; query.heap_init(&h, alloc); defer query.heap_destroy(&h)
		in_val, _, in_st := query.overlay_from_doc(&h, in_doc, doc_owned = true); testing.expect_value(t, in_st, query.Status.Ok)
		run: jq.Run; jq.run_init(&run, prog, &h, nil); defer jq.run_destroy(&run)
		outs := Outputs{h = &h}; defer delete(outs.vals)
		testing.expect_value(t, jq.run_value(&run, in_val, collect, &outs), jq.Run_End.Done)
		testing.expect_value(t, len(outs.vals), 1)
		defer for v in outs.vals { query.release(&h, v) }
		testing.expect(t, h.write_fact == nil && h.write_fact_data == nil)

		built_el, s0 := query.element(&h, outs.vals[0], 0); testing.expect_value(t, s0, query.Status.Ok); defer query.release(&h, built_el)
		st_fact, sfs := query.fact_read(&h, built_el, .Style); testing.expect_value(t, sfs, query.Status.Ok); defer query.release(&h, st_fact)
		testing.expect_value(t, query.text_of(st_fact), "flow")

		in_el, s1 := query.element(&h, outs.vals[0], 1); testing.expect_value(t, s1, query.Status.Ok); defer query.release(&h, in_el)
		out_ov, ok := query.value_overlay(in_el); testing.expect(t, ok)
		res, cerr := json.commit(out_ov, .Jsonc, {}, alloc); testing.expect(t, cerr == nil); defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  // updated\n  \"a\": 1\n}\n")
	}

	// 3. Comment-free overlay edits (`reverse`, `del(.[0])`) keep provenance intact for reconcile splices.
	for c in ([?][2]string{{`reverse`, "[\n  3,\n  2,\n  1\n]\n"}, {`del(.[0])`, "[\n  2,\n  3\n]\n"}}) {
		expect_jq_overlay_commit(t, .Json, transmute([]u8)string("[\n  1,\n  2,\n  3\n]\n"), c[0], transmute([]u8)c[1], reconcile = true, allocator = alloc)
	}

	testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "leaks=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
}
