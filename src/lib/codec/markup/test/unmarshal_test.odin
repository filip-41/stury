package markup_test

import "base:runtime"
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
}

@(private = "file")
mock_doc_build :: proc(src: []u8, _: tape.Options, scratch: runtime.Allocator, ctx: rawptr) -> (doc: tape.Document, err: tape.Error) {
	spec := (^Mock_Doc_Spec)(ctx)
	nodes := make([]tape.Node, len(spec.nodes), scratch) or_return
	copy(nodes, spec.nodes)
	facts: []tape.Fact
	if len(spec.facts) > 0 {
		facts = make([]tape.Fact, len(spec.facts), scratch) or_return
		copy(facts, spec.facts)
	}
	return tape.Document{src = src, format = &MOCK_XML_FMT, nodes = nodes, facts = facts, present = spec.present, allocator = scratch}, nil
}

@(private = "file")
unmarshal_mock :: proc(src: []u8, spec: ^Mock_Doc_Spec, target: ^$T, read := typed.Unmarshal_Options{}, opts := tape.Options{}) -> tape.Error {
	cfg := markup.Unmarshal_Config{tag = "xml", rules = &MOCK_RULES}
	return markup.unmarshal_doc(src, target, T, &MOCK_XML_FMT, read, opts, cfg, mock_doc_build, spec, context.allocator)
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

		Attr_Ptr :: struct { a: ^Cyc_Maybe `xml:"a"` }
		ap: Attr_Ptr
		err := unmarshal_mock(src, &spec, &ap)
		testing.expect_value(t, err, tape.Error(tape.Bad_Option{"type"}))
		testing.expect_value(t, ap.a, nil)

		Attr_Maybe :: struct { a: Cyc_Maybe `xml:"a"` }
		am: Attr_Maybe
		err = unmarshal_mock(src, &spec, &am)
		testing.expect_value(t, err, tape.Error(tape.Bad_Option{"type"}))
		testing.expect_value(t, am.a, nil)

		Attr_Mut :: struct { a: Mut_A `xml:"a"` }
		amut: Attr_Mut
		err = unmarshal_mock(src, &spec, &amut)
		testing.expect_value(t, err, tape.Error(tape.Bad_Option{"type"}))
		testing.expect_value(t, amut.a, nil)

		// Legitimate double pointer `^^int` still works cleanly.
		Attr_Double :: struct { a: ^^int `xml:"a"` }
		ad: Attr_Double
		err = unmarshal_mock(src, &spec, &ad)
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

		S_I32 :: struct { v: []i32 `xml:"v"` }
		si32: S_I32
		e1 := unmarshal_mock(src, &spec, &si32)
		f1, ok1 := e1.(tape.Fault)
		testing.expectf(t, ok1 && f1.kind == .Refused && typed.Typed_Refusal(f1.detail) == .Expected_Integer, "S_I32 got %v", e1)

		S_I64 :: struct { v: []i64 `xml:"v"` }
		si64: S_I64
		e2 := unmarshal_mock(src, &spec, &si64)
		f2, ok2 := e2.(tape.Fault)
		testing.expectf(t, ok2 && f2.kind == .Refused && typed.Typed_Refusal(f2.detail) == .Expected_Integer, "S_I64 got %v", e2)

		S_U64 :: struct { v: []u64 `xml:"v"` }
		su64: S_U64
		e3 := unmarshal_mock(src, &spec, &su64)
		f3, ok3 := e3.(tape.Fault)
		testing.expectf(t, ok3 && f3.kind == .Refused && typed.Typed_Refusal(f3.detail) == .Expected_Integer, "S_U64 got %v", e3)

		S_F64 :: struct { v: []f64 `xml:"v"` }
		sf64: S_F64
		e4 := unmarshal_mock(src, &spec, &sf64)
		f4, ok4 := e4.(tape.Fault)
		testing.expectf(t, ok4 && f4.kind == .Refused && typed.Typed_Refusal(f4.detail) == .Expected_Number, "S_F64 got %v", e4)

		S_Bool :: struct { v: []bool `xml:"v"` }
		sbool: S_Bool
		e5 := unmarshal_mock(src, &spec, &sbool)
		f5, ok5 := e5.(tape.Fault)
		testing.expectf(t, ok5 && f5.kind == .Refused && typed.Typed_Refusal(f5.detail) == .Expected_Bool, "S_Bool got %v", e5)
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
}
