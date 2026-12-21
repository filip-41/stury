package markup_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import testkit "stury:testkit/util"

@(private = "file")
Mock_Doc_Spec :: struct {
	nodes:   []tape.Node,
	facts:   []tape.Fact,
	present: tape.Facts,
	flags:   tape.Doc_Flags,
}

@(private = "file")
mock_doc_build :: proc(src: []u8, spec: ^Mock_Doc_Spec, _: tape.Options, scratch: runtime.Allocator) -> (doc: tape.Document, err: tape.Error) {
	nodes := make([]tape.Node, len(spec.nodes), scratch) or_return
	copy(nodes, spec.nodes)
	facts: []tape.Fact
	if len(spec.facts) > 0 {
		facts = make([]tape.Fact, len(spec.facts), scratch) or_return
		copy(facts, spec.facts)
	}
	dsrc := src
	if .Owns_Src in spec.flags && len(src) > 0 {
		dsrc = make([]u8, len(src), scratch) or_return
		copy(dsrc, src)
	}
	return tape.Document{src = dsrc, format = &MOCK_XML_FMT, nodes = nodes, facts = facts, present = spec.present, flags = spec.flags, allocator = scratch}, nil
}

@(private = "file")
unmarshal_mock :: proc(src: []u8, spec: ^Mock_Doc_Spec, target: ^$T, read := typed.Unmarshal_Options{}, opts := tape.Options{}, allocator := context.allocator) -> tape.Error {
	cfg := markup.Unmarshal_Config{tag = "xml", rules = &MOCK_RULES}
	return markup.unmarshal_doc(src, target, T, &MOCK_XML_FMT, read, opts, cfg, spec, mock_doc_build, allocator)
}

@(private = "file")
expect_attr_bad :: proc(t: ^testing.T, src: []u8, spec: ^Mock_Doc_Spec, $T: typeid) {
	v: T
	testing.expect_value(t, unmarshal_mock(src, spec, &v), tape.Error(tape.Bad_Option{"type"}))
}

@(private = "file")
expect_slice_refusal :: proc(t: ^testing.T, src: []u8, spec: ^Mock_Doc_Spec, $T: typeid, want: typed.Typed_Refusal) {
	v: T
	err := unmarshal_mock(src, spec, &v)
	f, ok := err.(tape.Fault)
	testing.expectf(t, ok && f.kind == .Refused && typed.Typed_Refusal(f.detail) == want, "%v got %v", typeid_of(T), err)
}

// Cyclic pointer/union types must terminate cleanly in `can_be_list` and `fill_attr_value`.
@(test)
test_doc_unmarshal_cyclic_types_terminate :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Cyc_Union :: union { ^Cyc_Union, string }
	Cyc_Maybe :: union { ^Cyc_Maybe }
	Mut_A :: union { ^Mut_B }
	Mut_B :: union { ^Mut_A }
	Cyc_List_First :: union { []string, ^Cyc_List_First }

	// 1. `can_be_list` on struct fields with cyclic pointer-union types.
	{
		src := transmute([]u8)string("nameok")
		nodes := [?]tape.Node{
			{lo = 0, n = 3, kind = .Object, role = .Value, spelling = 1},
			{lo = 0, n = 4, kind = .String, role = .Key},
			{lo = 4, n = 2, kind = .String, role = .Value},
		}
		spec := Mock_Doc_Spec{nodes = nodes[:]}

		S_Maybe :: struct { cyc: ^Cyc_Maybe `xml:"cyc"`, name: string `xml:"name"` }
		sm: S_Maybe
		err := unmarshal_mock(src, &spec, &sm, {borrow_strings = true})
		testing.expectf(t, err == nil && sm.name == "ok", "S_Maybe failed: %v", err)

		S_Union :: struct { node: Cyc_Union `xml:"node"`, name: string `xml:"name"` }
		su: S_Union
		err = unmarshal_mock(src, &spec, &su, {borrow_strings = true})
		testing.expectf(t, err == nil && su.name == "ok", "S_Union failed: %v", err)

		S_Mut :: struct { a: Mut_A `xml:"a"`, name: string `xml:"name"` }
		smut: S_Mut
		err = unmarshal_mock(src, &spec, &smut, {borrow_strings = true})
		testing.expectf(t, err == nil && smut.name == "ok", "S_Mut failed: %v", err)
	}

	// 2. `can_be_list` still discovers list arms past a cyclic union arm (`[]string` alongside `^Cyc_List_First`).
	{
		src := transmute([]u8)string("itemab")
		nodes := [?]tape.Node{
			{lo = 0, n = 5, kind = .Object, role = .Value, spelling = 2},
			{lo = 0, n = 4, kind = .String, role = .Key},
			{lo = 4, n = 1, kind = .String, role = .Value},
			{lo = 0, n = 4, kind = .String, role = .Key},
			{lo = 5, n = 1, kind = .String, role = .Value},
		}
		spec := Mock_Doc_Spec{nodes = nodes[:]}

		S_List_First :: struct { item: Cyc_List_First `xml:"item"` }
		slf: S_List_First
		err := unmarshal_mock(src, &spec, &slf, {borrow_strings = true})
		testing.expectf(t, err == nil, "S_List_First failed: %v", err)
		if items, ok := slf.item.([]string); ok {
			testing.expect(t, len(items) == 2 && items[0] == "a" && items[1] == "b")
			delete(items)
		} else {
			testing.expect(t, false, "expected []string variant")
		}
	}

	// 3. `fill_attr_value` on cyclic nullable single-variant union/pointer attributes returns Bad_Option{"type"} without leaking.
	{
		src := transmute([]u8)string(`a="42"`)
		nodes := [?]tape.Node{
			{lo = 0, n = 1, kind = .Null, role = .Value},
		}
		facts := [?]tape.Fact{
			{lo = 0, n = u32(len(src)), node = 0, kind = .Attribute, spelling = 1},
		}
		spec := Mock_Doc_Spec{nodes = nodes[:], facts = facts[:], present = {.Attribute}}

		expect_attr_bad(t, src, &spec, struct { a: ^Cyc_Maybe `xml:"a"` })
		expect_attr_bad(t, src, &spec, struct { a: Cyc_Maybe `xml:"a"` })
		expect_attr_bad(t, src, &spec, struct { a: Mut_A `xml:"a"` })

		// Legitimate double pointer `^^int` still works cleanly.
		Attr_Double :: struct { a: ^^int `xml:"a"` }
		ad: Attr_Double
		err := unmarshal_mock(src, &spec, &ad)
		testing.expectf(t, err == nil && ad.a != nil && ad.a^ != nil && ad.a^^ == 42, "Attr_Double failed: %v", err)
		if ad.a != nil {
			free(ad.a^)
			free(ad.a)
		}
	}
}

// Regression tests: container tokens in scalar slices, bit_set signed overflow, and pre-populated map rollback.
@(test)
test_doc_unmarshal_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Container `.Object` node inside scalar slices (`[]i32`, `[]i64`, `[]u64`, `[]f64`, `[]bool`) must refuse
	//    instead of slicing `src[tok.lo:][:tok.n]` using the container's node count.
	{
		src := transmute([]u8)string("vx")
		// Inner `.Object` has `lo = 1, n = 9` (larger than `len(src) = 2`! Would panic if sliced as bytes).
		nodes := [?]tape.Node{
			{lo = 0, n = 11, kind = .Object, role = .Value, spelling = 1},
			{lo = 0, n = 1, kind = .String, role = .Key},
			{lo = 1, n = 9, kind = .Object, role = .Value, spelling = 4},
			{lo = 1, n = 1, kind = .String, role = .Key}, {lo = 1, n = 1, kind = .String, role = .Value},
			{lo = 1, n = 1, kind = .String, role = .Key}, {lo = 1, n = 1, kind = .String, role = .Value},
			{lo = 1, n = 1, kind = .String, role = .Key}, {lo = 1, n = 1, kind = .String, role = .Value},
			{lo = 1, n = 1, kind = .String, role = .Key}, {lo = 1, n = 1, kind = .String, role = .Value},
		}
		spec := Mock_Doc_Spec{nodes = nodes[:]}

		expect_slice_refusal(t, src, &spec, struct { v: []i32 `xml:"v"` }, .Expected_Integer)
		expect_slice_refusal(t, src, &spec, struct { v: []i64 `xml:"v"` }, .Expected_Integer)
		expect_slice_refusal(t, src, &spec, struct { v: []u64 `xml:"v"` }, .Expected_Integer)
		expect_slice_refusal(t, src, &spec, struct { v: []f64 `xml:"v"` }, .Expected_Number)
		expect_slice_refusal(t, src, &spec, struct { v: []bool `xml:"v"` }, .Expected_Bool)
	}

	// 2. `bit_set[-5..=5]` with `max(i64)` reports `.Above_Maximum` (not `.Below_Minimum` via signed wraparound).
	{
		src := transmute([]u8)string("b9223372036854775807")
		nodes := [?]tape.Node{
			{lo = 0, n = 3, kind = .Object, role = .Value, spelling = 1},
			{lo = 0, n = 1, kind = .String, role = .Key},
			{lo = 1, n = 19, kind = .String, role = .Value},
		}
		spec := Mock_Doc_Spec{nodes = nodes[:]}
		S_Bits :: struct { b: bit_set[-5 ..= 5] `xml:"b"` }
		sb: S_Bits
		err := unmarshal_mock(src, &spec, &sb)
		f, ok := err.(tape.Fault)
		testing.expectf(t, ok && f.kind == .Refused && typed.Typed_Refusal(f.detail) == .Above_Maximum, "bit_set overflow got %v", err)
	}

	// 3. Pre-populated caller `map[string]int` survives error rollback intact even after triggering rehash.
	{
		// 10 keys: k0..k8 valid ints (exceeds initial cap 8 -> forces rehash), k9 = "bad" (refuses).
		src := transmute([]u8)string("k0k1k2k3k4k5k6k7k8k91bad")
		nodes: [21]tape.Node
		nodes[0] = {lo = 0, n = 21, kind = .Object, role = .Value, spelling = 10}
		for i in 0 ..< 10 {
			nodes[1 + i * 2] = {lo = u64(i * 2), n = 2, kind = .String, role = .Key}
			if i < 9 {
				nodes[2 + i * 2] = {lo = 20, n = 1, kind = .String, role = .Value}
			} else {
				nodes[2 + i * 2] = {lo = 21, n = 3, kind = .String, role = .Value}
			}
		}
		spec := Mock_Doc_Spec{nodes = nodes[:]}

		m := make(map[string]int, 4)
		defer delete(m)
		m["keep"] = 777
		err := unmarshal_mock(src, &spec, &m)
		f, ok := err.(tape.Fault)
		testing.expectf(t, ok && f.kind == .Refused && typed.Typed_Refusal(f.detail) == .Expected_Integer, "map rollback got %v", err)
		testing.expect_value(t, len(m), 1)
		testing.expect_value(t, m["keep"], 777)
	}

	// 4. G174-F01: pre-populated non-nil pointer rolls back pointee contents without leaking or dangling.
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		ta := mem.tracking_allocator(&track)
		Inner :: struct { s: string `xml:"s"`, bad: int `xml:"bad"` }
		Outer :: struct { p: ^Inner `xml:"p"` }
		src := transmute([]u8)string("psbadnewx")
		nodes := [?]tape.Node{
			{lo = 0, n = 7, kind = .Object, role = .Value, spelling = 1},
			{lo = 0, n = 1, kind = .String, role = .Key},
			{lo = 1, n = 5, kind = .Object, role = .Value, spelling = 2},
			{lo = 1, n = 1, kind = .String, role = .Key}, {lo = 5, n = 3, kind = .String, role = .Value},
			{lo = 2, n = 3, kind = .String, role = .Key}, {lo = 8, n = 1, kind = .String, role = .Value},
		}
		spec := Mock_Doc_Spec{nodes = nodes[:]}
		inn := new(Inner, ta); inn.s = "orig"
		out := Outer{p = inn}
		err := unmarshal_mock(src, &spec, &out, {}, {}, ta)
		f, ok := err.(tape.Fault)
		testing.expect(t, ok && f.kind == .Refused && typed.Typed_Refusal(f.detail) == .Expected_Integer && out.p == inn && out.p.s == "orig")
		free(inn, ta)
		testing.expect(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0)
	}

	// 5. R1 C1 + C2: `.Owns_Src` overrides `borrow_strings` and scrubs `read.path`; `.Held` rejects safely; escaped tag scrubs.
	{
		src := transmute([]u8)string("srval")
		nodes_sr := [?]tape.Node{
			{lo = 0, n = 5, kind = .Object, role = .Value, spelling = 2},
			{lo = 0, n = 1, kind = .String, role = .Key}, {lo = 2, n = 3, kind = .String, role = .Value},
			{lo = 1, n = 1, kind = .String, role = .Key}, {lo = 2, n = 3, kind = .String, role = .Value},
		}
		spec_sr := Mock_Doc_Spec{nodes = nodes_sr[:], flags = {.Owns_Src}}
		dst: struct { s: string `xml:"s"`, r: typed.Raw `xml:"r"` }
		testing.expect(t, unmarshal_mock(src, &spec_sr, &dst, {borrow_strings = true}) == nil && dst.s == "val" && string(dst.r) == "val")
		delete(dst.s); delete(string(dst.r))
		path: [dynamic]tape.Step; defer delete(path)
		_ = unmarshal_mock(src, &spec_sr, &struct{}{}, {refuse_unknown = true, path = &path})
		testing.expect(t, len(path) == 1 && path[0] == tape.Step(tape.Name("")))
		spec_h := Mock_Doc_Spec{nodes = nodes_sr[:], flags = {.Held}}
		clear(&path)
		testing.expect(t, unmarshal_mock(src, &spec_h, &struct{}{}, {refuse_unknown = true, path = &path}) == tape.Bad_Option{"text"})
		nodes_esc := [?]tape.Node{
			{lo = 0, n = 3, kind = .Object, role = .Value, spelling = 1},
			{lo = 0, n = 3, kind = .String, role = .Key}, {lo = 3, n = 3, kind = .String, role = .Value},
		}
		spec_esc := Mock_Doc_Spec{nodes = nodes_esc[:]}
		clear(&path)
		_ = unmarshal_mock(transmute([]u8)string("a,bxyz"), &spec_esc, &struct { ab: int `xml:"a\,b"` }{}, {path = &path})
		testing.expect(t, len(path) == 1 && path[0] == tape.Step(tape.Name("")))
	}

	// 6. R1 C3: pre-populated `[dynamic]int` and `map[string]int` switch allocator to `cx.caller` after realloc.
	{
		trA, trB: mem.Tracking_Allocator
		mem.tracking_allocator_init(&trA, context.allocator); defer mem.tracking_allocator_destroy(&trA)
		mem.tracking_allocator_init(&trB, context.allocator); defer mem.tracking_allocator_destroy(&trB)
		aA, aB := mem.tracking_allocator(&trA), mem.tracking_allocator(&trB)
		d := make([dynamic]int, 0, 1, aA); append(&d, 1)
		m := make(map[string]int, 1, aA); m["old"] = 1
		nodes_d := [?]tape.Node{{lo = 0, n = 3, kind = .Array, role = .Value, spelling = 2}, {lo = 0, n = 1, kind = .String, role = .Value}, {lo = 1, n = 1, kind = .String, role = .Value}}
		spec_d := Mock_Doc_Spec{nodes = nodes_d[:]}
		testing.expect(t, unmarshal_mock(transmute([]u8)string("23"), &spec_d, &d, {}, {}, aB) == nil)
		nodes_m := [?]tape.Node{{lo = 0, n = 3, kind = .Object, role = .Value, spelling = 1}, {lo = 0, n = 1, kind = .String, role = .Key}, {lo = 1, n = 1, kind = .String, role = .Value}}
		spec_m := Mock_Doc_Spec{nodes = nodes_m[:]}
		testing.expect(t, unmarshal_mock(transmute([]u8)string("k2"), &spec_m, &m, {borrow_strings = true}, {}, aB) == nil)
		delete(d); delete(m)
		testing.expect(t, len(trA.allocation_map) == 0 && len(trA.bad_free_array) == 0 && len(trB.allocation_map) == 0 && len(trB.bad_free_array) == 0)
	}

	// 7. R1 C6: `opts.dups == .Refuse` catches attr+element collision and sets `read.path`.
	{
		src := transmute([]u8)string(`x="1"x2`)
		nodes := [?]tape.Node{
			{lo = 5, n = 3, kind = .Object, role = .Value, spelling = 1},
			{lo = 5, n = 1, kind = .String, role = .Key}, {lo = 6, n = 1, kind = .String, role = .Value},
		}
		facts := [?]tape.Fact{{lo = 0, n = 5, node = 0, kind = .Attribute, spelling = 1}}
		spec := Mock_Doc_Spec{nodes = nodes[:], facts = facts[:], present = {.Attribute}}
		path: [dynamic]tape.Step; defer delete(path)
		dst: struct { x: string `xml:"x"` }
		err := unmarshal_mock(src, &spec, &dst, {path = &path}, {dups = .Refuse})
		f, ok := err.(tape.Fault)
		testing.expect(t, ok && f.kind == .Duplicate_Key && len(path) == 1 && path[0] == tape.Step(tape.Name("x")))
	}
}
