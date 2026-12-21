package docbuf_test

import "base:runtime"
import "core:math"
import "core:mem"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

@(private = "file", rodata)
TEST_FMT := tape.Format{
	name      = "test",
	facts     = tape.COMMENTS + {.Tag, .Tag_Number, .Style, .Attribute, .Instruction, .Instruction_Foot, .Doctype},
	dups      = .All,
	number    = docbuf.extended_number,
	same_text = tape.plain_same_text,
	key_hash  = tape.plain_key_hash,
}

// `Buffer` builds an owning `tape.Document` with text nodes, facts, styles, attributes, wide tag numbers,
// and saturated sorted child counts, and rejects oversized attribute names cleanly.
@(test)
buffer_build_and_finish :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	b: docbuf.Buffer
	testing.expect_value(t, docbuf.init(&b, 64, 16, 8, 4, alloc), nil)
	defer docbuf.destroy(&b)

	// Root object containing a style, wide tag, small negative tag, attribute, and saturated inner array.
	_, err0 := append(&b.nodes, tape.Node{kind = .Object, role = .Value, spelling = tape.CONTAINER_STYLE})
	testing.expect_value(t, err0, nil)
	testing.expect_value(t, docbuf.append_style(&b, 0, .Flow), nil)
	testing.expect_value(t, docbuf.append_tag_number(&b, 0, {bits = u64(max(u64)), kind = .Uint}), nil)
	testing.expect_value(t, docbuf.append_tag_number(&b, 0, {bits = transmute(u64)i64(-5), kind = .Int}), nil)

	ok, aerr := docbuf.append_attribute(&b, 0, "id", transmute([]u8)string("v1"))
	testing.expect_value(t, aerr, nil)
	testing.expect(t, ok)

	too_long := make([]u8, int(tape.ATTRIBUTE_NAME_MAX) + 1, alloc)
	defer delete(too_long, alloc)
	for &c in too_long {
		c = 'a'
	}
	ok2, aerr2 := docbuf.append_attribute(&b, 0, string(too_long), nil)
	testing.expect_value(t, aerr2, nil)
	testing.expect(t, !ok2)

	testing.expect_value(t, docbuf.append_text_node(&b, "items", .String, .Key), nil)
	_, err2 := append(&b.nodes, tape.Node{kind = .Array, role = .Value, spelling = tape.CONTAINER_PARTIAL})
	testing.expect_value(t, err2, nil)
	testing.expect_value(t, docbuf.append_text_node(&b, "Infinity", .Number, .Value), nil)
	testing.expect_value(t, docbuf.append_fact(&b, 3, .Comment, transmute([]u8)string("hi")), nil)

	// Close inner container (node 2) with saturated count, then outer container (node 0) with saturated count
	// so `counts` arrives out of node order `[2, 0]` and must be sorted by `finish`.
	testing.expect_value(t, docbuf.close_container(b.nodes[:], &b.counts, 2, u32(tape.MAX_CHILDREN) + 5), nil)
	testing.expect_value(t, docbuf.close_container(b.nodes[:], &b.counts, 0, u32(tape.MAX_CHILDREN) + 1), nil)

	doc, ferr := docbuf.finish(&b, &TEST_FMT)
	testing.expect_value(t, ferr, nil)
	defer tape.destroy_document(&doc)

	testing.expect_value(t, len(doc.nodes), 4)
	testing.expect_value(t, doc.nodes[0].n, u32(4))
	testing.expect_value(t, doc.nodes[0].spelling, tape.CONTAINER_STYLE | tape.MAX_CHILDREN)
	testing.expect_value(t, doc.nodes[2].n, u32(2))
	testing.expect_value(t, doc.nodes[2].spelling, tape.CONTAINER_PARTIAL | tape.MAX_CHILDREN)
	testing.expect_value(t, len(doc.counts), 2)
	testing.expect_value(t, doc.counts[0], tape.Child_Count{node = 0, count = u32(tape.MAX_CHILDREN) + 1})
	testing.expect_value(t, doc.counts[1], tape.Child_Count{node = 2, count = u32(tape.MAX_CHILDREN) + 5})
	testing.expect(t, doc.ext != nil && len(doc.ext.tag_numbers) == 1 && doc.ext.tag_numbers[0].bits == max(u64))
	testing.expect_value(t, tape.style(&doc, 0), tape.Style.Flow)

	num, nok := tape.node_number(&doc, 3)
	testing.expect(t, nok && num.kind == .Float && math.is_inf(transmute(f64)num.bits, 1))
	// `extended_number` handles `±NaN` parity, out-of-bounds, and `u64`-wrapping spans.
	testing.expect_value(t, docbuf.extended_number(transmute([]u8)string("+NaN"), {lo = 0, n = 4}), spell.Number{bits = 0x7FF8_0000_0000_0000, kind = .Float})
	testing.expect_value(t, docbuf.extended_number(transmute([]u8)string("-NaN"), {lo = 0, n = 4}), spell.Number{bits = 0xFFF8_0000_0000_0000, kind = .Float})
	src := transmute([]u8)string("123")
	testing.expect_value(t, docbuf.extended_number(src, {lo = 10, n = 2}), spell.Number{kind = .Wide})
	testing.expect_value(t, docbuf.extended_number(src, {lo = max(u64) - 1, n = 4}), spell.Number{kind = .Wide})
	// Out-of-order facts appended to `Buffer` are stably sorted by `finish` and `b` is zeroed.
	testing.expect_value(t, docbuf.init(&b, 32, 8, 4, 0, alloc), nil)
	testing.expect_value(t, docbuf.append_text_node(&b, "a", .String, .Value), nil)
	testing.expect_value(t, docbuf.append_text_node(&b, "b", .String, .Value), nil)
	testing.expect_value(t, docbuf.append_fact(&b, 1, .Comment, transmute([]u8)string("c1")), nil)
	testing.expect_value(t, docbuf.append_fact(&b, 0, .Comment, transmute([]u8)string("c0a")), nil)
	testing.expect_value(t, docbuf.append_fact(&b, 0, .Tag, transmute([]u8)string("c0b")), nil)
	doc2, ferr2 := docbuf.finish(&b, &TEST_FMT)
	testing.expect_value(t, ferr2, nil)
	defer tape.destroy_document(&doc2)
	testing.expect(t, b.present == {} && len(doc2.facts) == 3 && doc2.facts[0].node == 0 && doc2.facts[0].kind == .Comment && doc2.facts[1].node == 0 && doc2.facts[1].kind == .Tag && doc2.facts[2].node == 1)
}

// `place_comments` + `sort_by_node` shift pre-key comments/instructions/doctypes onto their value node (including past
// container keys), turn trailing comments/instructions into root foots, and stably sort out-of-order facts by node.
@(test)
place_and_sort_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	nodes := [?]tape.Node{
		{kind = .Object, role = .Value, n = 6, spelling = 2},
		{kind = .String, role = .Key, n = 1},
		{kind = .Number, role = .Value, n = 1},
		{kind = .Array, role = .Key, n = 2, spelling = 1},
		{kind = .String, role = .Value, n = 1},
		{kind = .True, role = .Value, n = 1},
	}
	facts := [?]tape.Fact{
		{node = 3, kind = .Comment, lo = 10},      // before container key [3..5) -> moves to value node 5
		{node = 1, kind = .Comment, lo = 1},       // before scalar key 1 -> moves to value node 2
		{node = 1, kind = .Instruction, lo = 2},   // preserves relative order with lo=1 on node 2
		{node = 6, kind = .Comment, lo = 20},      // trailing -> root .Comment_Foot
		{node = 6, kind = .Instruction, lo = 21},  // trailing -> root .Instruction_Foot
		{node = 6, kind = .Doctype, lo = 22},      // trailing -> root .Doctype
	}
	doc := tape.Document{nodes = nodes[:], facts = facts[:]}
	doc.present += docbuf.place_comments(doc.nodes, doc.facts, len(nodes))
	docbuf.sort_by_node(doc.facts, true)

	testing.expect_value(t, doc.facts[0].node, tape.Node_Index(0))
	testing.expect_value(t, doc.facts[0].kind, tape.Fact_Kind.Comment_Foot)
	testing.expect_value(t, doc.facts[1].node, tape.Node_Index(0))
	testing.expect_value(t, doc.facts[1].kind, tape.Fact_Kind.Instruction_Foot)
	testing.expect_value(t, doc.facts[2].node, tape.Node_Index(0))
	testing.expect_value(t, doc.facts[2].kind, tape.Fact_Kind.Doctype)
	testing.expect_value(t, doc.facts[3].node, tape.Node_Index(2))
	testing.expect_value(t, doc.facts[3].lo, u64(1))
	testing.expect_value(t, doc.facts[4].node, tape.Node_Index(2))
	testing.expect_value(t, doc.facts[4].lo, u64(2))
	testing.expect_value(t, doc.facts[5].node, tape.Node_Index(5))
	testing.expect_value(t, doc.present, tape.Facts{.Comment, .Comment_Foot, .Instruction, .Instruction_Foot, .Doctype})
}

// `grow_for`, `take_slice`, and `close_container` behave cleanly on OOM and empty buffers.
@(test)
grow_take_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arr: [dynamic]u8
	arr.allocator = context.allocator
	testing.expect_value(t, docbuf.grow_for(&arr, 10), nil)
	testing.expect(t, cap(arr) >= 64)
	// Empty dynamic array transferred via `take_slice` frees backing and returns nil.
	empty := docbuf.take_slice(&arr)
	testing.expect(t, empty == nil && cap(arr) == 0)

	// Nil-allocator OOM on `close_container` leaves node untouched and returns `.Out_Of_Memory`.
	nodes := [1]tape.Node{{kind = .Array, role = .Value}}
	counts: [dynamic]tape.Child_Count
	counts.allocator = mem.nil_allocator()
	testing.expect_value(t, docbuf.close_container(nodes[:], &counts, 0, u32(tape.MAX_CHILDREN)), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, nodes[0].n, u32(0))

	// `grow_for` rejects `nil_allocator` cleanly and treats `extra <= 0` as a no-op.
	nil_arr: [dynamic]u8
	nil_arr.allocator = mem.nil_allocator()
	testing.expect_value(t, docbuf.grow_for(&nil_arr, 0), nil)
	testing.expect_value(t, docbuf.grow_for(&nil_arr, -5), nil)
	testing.expect_value(t, docbuf.grow_for(&nil_arr, 8), runtime.Allocator_Error.Out_Of_Memory)
}

// `Buffer` init, appends, partial-failure rollback, out-of-order fact sorting in `finish`, and `extended_number` OOB bounds.
@(test)
buffer_oom_rollback_and_bounds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	// `init` fails cleanly under `nil_allocator`.
	nb: docbuf.Buffer
	testing.expect_value(t, docbuf.init(&nb, 16, 8, 4, 4, mem.nil_allocator()), runtime.Allocator_Error.Out_Of_Memory)

	// Partial-failure rollback: `b.src` has room, `b.nodes`/`b.facts` have `nil_allocator` -> `b.src`/`b.wide_tags`/`b.present` stay clean.
	b: docbuf.Buffer
	testing.expect_value(t, docbuf.init(&b, 64, 0, 0, 0, alloc), nil)
	defer docbuf.destroy(&b)
	b.nodes.allocator = mem.nil_allocator()
	b.facts.allocator = mem.nil_allocator()

	testing.expect_value(t, docbuf.append_text_node(&b, "hello", .String, .Value), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, len(b.src), 0)
	testing.expect_value(t, len(b.nodes), 0)

	testing.expect_value(t, docbuf.append_fact(&b, 0, .Comment, transmute([]u8)string("note")), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, len(b.src), 0)
	testing.expect_value(t, b.present, tape.Facts{})

	testing.expect_value(t, docbuf.append_style(&b, 0, .Flow), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, b.present, tape.Facts{})

	testing.expect_value(t, docbuf.append_tag_number(&b, 0, {bits = max(u64), kind = .Uint}), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, len(b.wide_tags), 0)
	testing.expect_value(t, b.present, tape.Facts{})

	ok, aerr := docbuf.append_attribute(&b, 0, "k", transmute([]u8)string("v"))
	testing.expect(t, !ok && aerr == .Out_Of_Memory)
	testing.expect_value(t, len(b.src), 0)
	testing.expect_value(t, b.present, tape.Facts{})
}

// `facts.odin` edge cases: `place_comments` wraparound & negative count, and `resolve_wide_tags` with >16 wide tags
// (heap path), existing `Doc_Ext` preservation, spanless `.Wide` facts, `u64` wraparound, and OOM non-mutation.
@(test)
facts_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	// Negative `count` and container key `u32` wraparound both turn into root foots safely.
	nodes := [2]tape.Node{
		{kind = .Object, role = .Key, n = max(u32)},
		{kind = .Null, role = .Value, n = 1},
	}
	wrap_facts := [1]tape.Fact{{node = 0, kind = .Comment}}
	p_neg := docbuf.place_comments(nodes[:], wrap_facts[:], -1)
	testing.expect_value(t, wrap_facts[0].kind, tape.Fact_Kind.Comment_Foot)
	testing.expect_value(t, p_neg, tape.Facts{.Comment_Foot})

	wrap_facts[0] = {node = 0, kind = .Comment}
	p_wrap := docbuf.place_comments(nodes[:], wrap_facts[:], len(nodes))
	testing.expect_value(t, wrap_facts[0].node, tape.ROOT)
	testing.expect_value(t, wrap_facts[0].kind, tape.Fact_Kind.Comment_Foot)
	testing.expect_value(t, p_wrap, tape.Facts{.Comment_Foot})

	// `resolve_wide_tags` preserves existing `Doc_Ext` fields (e.g. `held`), leaves `facts`/`ext` untouched on OOM,
	// skips spanless `.Wide` facts (`n == 0`), and marks out-of-range / `u64`-wrapping spans with `max(u32)`.
	src := transmute([]u8)string("18446744073709551615")
	held := [?]tape.Held_Span{{lo = 0, at = 0}}
	ext, eerr := tape.ext_make({held = held[:]}, alloc)
	testing.expect_value(t, eerr, nil)
	pres_facts := [?]tape.Fact{
		{lo = 0, n = u32(len(src)), node = 0, kind = .Tag_Number, marks = {.Wide}},
		{lo = 999, n = 4, node = 0, kind = .Tag_Number, marks = {.Wide}},
	}
	pres_doc := tape.Document{src = src, facts = pres_facts[:], format = &TEST_FMT, ext = ext, allocator = alloc}
	defer free(pres_doc.ext, alloc)
	testing.expect_value(t, docbuf.resolve_wide_tags(pres_doc.src, pres_doc.format, pres_doc.facts, &pres_doc.ext, pres_doc.allocator), nil)
	testing.expect(t, pres_doc.ext != nil && len(pres_doc.ext.held) == 1 && len(pres_doc.ext.tag_numbers) == 1 && pres_doc.ext.tag_numbers[0] == {bits = max(u64), kind = .Uint})
	testing.expect(t, pres_doc.facts[0].value_at == 0 && pres_doc.facts[1].value_at == max(u32))

	spanless_ext, serr := tape.ext_make({tag_numbers = []spell.Number{{bits = 42, kind = .Uint}}}, alloc)
	testing.expect_value(t, serr, nil)
	defer free(spanless_ext, alloc)
	sl_facts := [1]tape.Fact{{lo = 0, n = 0, node = 0, kind = .Tag_Number, value_at = 0, marks = {.Wide}}}
	testing.expect_value(t, docbuf.resolve_wide_tags(src, &TEST_FMT, sl_facts[:], &spanless_ext, alloc), nil)
	testing.expect(t, sl_facts[0].value_at == 0 && spanless_ext.tag_numbers[0].bits == 42)

	oom_facts := [2]tape.Fact{
		{lo = 0, n = u32(len(src)), node = 0, kind = .Tag_Number, value_at = 77, marks = {.Wide}},
		{lo = max(u64) - 1, n = 4, node = 0, kind = .Tag_Number, value_at = 88, marks = {.Wide}},
	}
	oom_doc := tape.Document{src = src, facts = oom_facts[:], format = &TEST_FMT, allocator = mem.nil_allocator()}
	testing.expect_value(t, docbuf.resolve_wide_tags(oom_doc.src, oom_doc.format, oom_doc.facts, &oom_doc.ext, oom_doc.allocator), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, oom_doc.ext == nil && oom_doc.facts[0].value_at == 77 && oom_doc.facts[1].value_at == 88)

	// >16 wide tags exercises heap spill path and `u64` wraparound span yields `max(u32)`.
	many: [20]tape.Fact
	for &mf, i in many {
		mf = {lo = 0, n = u32(len(src)), node = 0, kind = .Tag_Number, marks = {.Wide}}
		if i == 19 {
			mf.lo = max(u64) - 1
			mf.n = 4
		}
	}
	many_doc := tape.Document{src = src, facts = many[:], format = &TEST_FMT, allocator = alloc}
	defer free(many_doc.ext, alloc)
	testing.expect_value(t, docbuf.resolve_wide_tags(many_doc.src, many_doc.format, many_doc.facts, &many_doc.ext, many_doc.allocator), nil)
	testing.expect(t, many_doc.ext != nil && len(many_doc.ext.tag_numbers) == 19)
	testing.expect_value(t, many_doc.facts[18].value_at, u32(18))
	testing.expect_value(t, many_doc.facts[19].value_at, max(u32))
}
