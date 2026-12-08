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
	same_text = docbuf.plain_same_text,
	key_hash  = docbuf.plain_key_hash,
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
}

// `place_facts` shifts pre-key comments/instructions/doctypes onto their value node (including past container keys),
// turns trailing comments/instructions into root foots, and stably sorts out-of-order facts by node.
@(test)
place_and_trim_facts :: proc(t: ^testing.T) {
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
	docbuf.place_facts(&doc, len(nodes))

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

	// `trim_trailing_facts` drops dangling facts past `node_count` and refreshes `present`.
	dyn := make([dynamic]tape.Fact, context.allocator)
	defer delete(dyn)
	append(&dyn, tape.Fact{node = 0, kind = .Comment}, tape.Fact{node = 2, kind = .Tag})
	present := tape.Facts{.Comment, .Tag}
	docbuf.trim_trailing_facts(&dyn, &present, 2)
	testing.expect_value(t, len(dyn), 1)
	testing.expect_value(t, present, tape.Facts{.Comment})
}

// `resolve_doc_wide_tags` resolves `.Wide` tag numbers into `Doc_Ext.tag_numbers`, preserves existing `Doc_Ext`
// fields (e.g. `held`), and marks out-of-range spans with `max(u32)`.
@(test)
resolve_wide_tags_preserves_ext :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator
	src := transmute([]u8)string("18446744073709551615")
	facts := [?]tape.Fact{
		{lo = 0, n = u32(len(src)), node = 0, kind = .Tag_Number, marks = {.Wide}},
		{lo = 999, n = 4, node = 0, kind = .Tag_Number, marks = {.Wide}},
	}
	held := [?]tape.Held_Span{{lo = 0, at = 0}}
	ext, eerr := tape.ext_make({held = held[:]}, alloc)
	testing.expect_value(t, eerr, nil)

	doc := tape.Document{
		src       = src,
		facts     = facts[:],
		format    = &TEST_FMT,
		ext       = ext,
		allocator = alloc,
	}
	defer free(doc.ext, alloc)

	testing.expect_value(t, docbuf.resolve_doc_wide_tags(&doc), nil)
	testing.expect(t, doc.ext != nil)
	testing.expect_value(t, len(doc.ext.held), 1)
	testing.expect_value(t, len(doc.ext.tag_numbers), 1)
	testing.expect_value(t, doc.ext.tag_numbers[0], spell.Number{bits = max(u64), kind = .Uint})
	testing.expect_value(t, doc.facts[0].value_at, u32(0))
	testing.expect_value(t, doc.facts[1].value_at, max(u32))
}

// `remap_facts` and `remap_ext` translate reordered node and fact indices for `Markup_Ext` (recomputing scope parent
// links and URI fact indices) and `Html_Ext` (`ends`).
@(test)
remap_facts_and_ext :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	// Markup_Ext: root(0) -> childA(1..2) -> childB(2..3), swapped in new tree to root(0), childB(1), childA(2).
	old_nodes := [?]tape.Node{
		{kind = .Object, role = .Value, n = 3},
		{kind = .Object, role = .Value, n = 1},
		{kind = .Object, role = .Value, n = 1},
	}
	new_nodes := [?]tape.Node{
		{kind = .Object, role = .Value, n = 3},
		{kind = .Object, role = .Value, n = 1},
		{kind = .Object, role = .Value, n = 1},
	}
	old_to_new := [?]tape.Node_Index{0, 2, 1}
	old_facts := [?]tape.Fact{
		{node = 1, kind = .Attribute, lo = 10},
		{node = 2, kind = .Attribute, lo = 20},
	}
	scopes := [?]tape.Markup_Scope{
		{node = 0, end = 3, parent = tape.NO_SCOPE},
		{node = 1, end = 2, parent = 0},
		{node = 2, end = 3, parent = 0},
	}
	uris := [?]tape.Markup_Uri{
		{fact = 0, lo = 0, n = 3},
		{fact = 1, lo = 3, n = 3},
	}
	uri_text := transmute([]u8)string("u1\x00u2\x00")
	mext, merr := tape.ext_make({format = tape.Markup_Ext{scopes = scopes[:], uris = uris[:], uri_text = uri_text, whole = true}}, alloc)
	testing.expect_value(t, merr, nil)
	defer free(mext, alloc)

	doc := tape.Document{nodes = old_nodes[:], facts = old_facts[:], present = {.Attribute}, ext = mext}
	entries: [dynamic]docbuf.Remapped_Fact
	entries.allocator = alloc
	defer delete(entries)

	rfacts, rpresent, rferr := docbuf.remap_facts(&doc, 0, 3, old_to_new[:], &entries, alloc)
	testing.expect_value(t, rferr, nil)
	defer delete(rfacts, alloc)
	testing.expect_value(t, rpresent, tape.Facts{.Attribute})
	testing.expect_value(t, len(rfacts), 2)
	// Fact from old node 2 moved to new node 1 -> sorted before old node 1's fact at new node 2.
	testing.expect_value(t, rfacts[0].node, tape.Node_Index(1))
	testing.expect_value(t, rfacts[0].lo, u64(20))
	testing.expect_value(t, rfacts[1].node, tape.Node_Index(2))
	testing.expect_value(t, rfacts[1].lo, u64(10))

	rext, reerr := docbuf.remap_ext(&doc, 0, 3, old_to_new[:], new_nodes[:], entries[:], alloc, alloc)
	testing.expect_value(t, reerr, nil)
	defer free(rext, alloc)
	mf := rext.format.(tape.Markup_Ext)
	testing.expect_value(t, len(mf.scopes), 3)
	testing.expect_value(t, mf.scopes[0], tape.Markup_Scope{node = 0, end = 3, parent = tape.NO_SCOPE})
	testing.expect_value(t, mf.scopes[1], tape.Markup_Scope{node = 1, end = 2, parent = 0})
	testing.expect_value(t, mf.scopes[2], tape.Markup_Scope{node = 2, end = 3, parent = 0})
	testing.expect_value(t, len(mf.uris), 2)
	testing.expect_value(t, mf.uris[0], tape.Markup_Uri{fact = 0, lo = 3, n = 3})
	testing.expect_value(t, mf.uris[1], tape.Markup_Uri{fact = 1, lo = 0, n = 3})
	testing.expect(t, mf.whole)

	// Html_Ext: ends are remapped and sorted by new node index.
	ends := [?]tape.Html_End{{node = 1, end = 50}, {node = 2, end = 80}}
	hext, herr := tape.ext_make({format = tape.Html_Ext{ends = ends[:], infer = true}}, alloc)
	testing.expect_value(t, herr, nil)
	defer free(hext, alloc)
	hdoc := tape.Document{nodes = old_nodes[:], ext = hext}
	hrext, hreerr := docbuf.remap_ext(&hdoc, 0, 3, old_to_new[:], new_nodes[:], nil, alloc, alloc)
	testing.expect_value(t, hreerr, nil)
	defer free(hrext, alloc)
	hf := hrext.format.(tape.Html_Ext)
	testing.expect(t, hf.infer)
	testing.expect_value(t, len(hf.ends), 2)
	testing.expect_value(t, hf.ends[0], tape.Html_End{node = 1, end = 80})
	testing.expect_value(t, hf.ends[1], tape.Html_End{node = 2, end = 50})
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

	// Restore allocator, append facts out of node order, and verify `finish` sorts them stably and zeroes `b`.
	b.nodes.allocator, b.facts.allocator = alloc, alloc
	testing.expect_value(t, docbuf.append_text_node(&b, "a", .String, .Value), nil)
	testing.expect_value(t, docbuf.append_text_node(&b, "b", .String, .Value), nil)
	testing.expect_value(t, docbuf.append_fact(&b, 1, .Comment, transmute([]u8)string("c1")), nil)
	testing.expect_value(t, docbuf.append_fact(&b, 0, .Comment, transmute([]u8)string("c0a")), nil)
	testing.expect_value(t, docbuf.append_fact(&b, 0, .Tag, transmute([]u8)string("c0b")), nil)
	doc, ferr := docbuf.finish(&b, &TEST_FMT)
	testing.expect_value(t, ferr, nil)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, b.present, tape.Facts{})
	testing.expect_value(t, len(doc.facts), 3)
	testing.expect(t, doc.facts[0].node == 0 && doc.facts[0].kind == .Comment)
	testing.expect(t, doc.facts[1].node == 0 && doc.facts[1].kind == .Tag)
	testing.expect(t, doc.facts[2].node == 1 && doc.facts[2].kind == .Comment)

	// `extended_number` handles out-of-bounds and `u64`-wrapping spans without panicking.
	src := transmute([]u8)string("123")
	testing.expect_value(t, docbuf.extended_number(src, {lo = 10, n = 2}), spell.Number{kind = .Wide})
	testing.expect_value(t, docbuf.extended_number(src, {lo = max(u64) - 1, n = 4}), spell.Number{kind = .Wide})
}

// `facts.odin` edge cases: `place_comments` wraparound & negative count, `trim_trailing_facts` with `NO_NODE`,
// and `resolve_wide_tags` with >16 wide tags (heap path), `u64` wraparound, and OOM non-mutation.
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

	// `trim_trailing_facts` trims `tape.NO_NODE` and negative `node_count` cleanly.
	dyn := make([dynamic]tape.Fact, alloc)
	defer delete(dyn)
	append(&dyn, tape.Fact{node = 0, kind = .Comment}, tape.Fact{node = tape.NO_NODE, kind = .Tag})
	present := tape.Facts{.Comment, .Tag}
	docbuf.trim_trailing_facts(&dyn, &present, 1)
	testing.expect_value(t, len(dyn), 1)
	testing.expect_value(t, present, tape.Facts{.Comment})
	docbuf.trim_trailing_facts(&dyn, &present, -1)
	testing.expect_value(t, len(dyn), 0)
	testing.expect_value(t, present, tape.Facts{})

	// `resolve_wide_tags` OOM leaves `facts` and `ext` untouched, and `u64` wraparound marks `max(u32)`.
	src := transmute([]u8)string("18446744073709551615")
	oom_facts := [2]tape.Fact{
		{lo = 0, n = u32(len(src)), node = 0, kind = .Tag_Number, value_at = 77, marks = {.Wide}},
		{lo = max(u64) - 1, n = 4, node = 0, kind = .Tag_Number, value_at = 88, marks = {.Wide}},
	}
	oom_doc := tape.Document{src = src, facts = oom_facts[:], format = &TEST_FMT, allocator = mem.nil_allocator()}
	testing.expect_value(t, docbuf.resolve_doc_wide_tags(&oom_doc), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, oom_doc.ext, nil)
	testing.expect_value(t, oom_doc.facts[0].value_at, u32(77))
	testing.expect_value(t, oom_doc.facts[1].value_at, u32(88))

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
	testing.expect_value(t, docbuf.resolve_doc_wide_tags(&many_doc), nil)
	testing.expect(t, many_doc.ext != nil && len(many_doc.ext.tag_numbers) == 19)
	testing.expect_value(t, many_doc.facts[18].value_at, u32(18))
	testing.expect_value(t, many_doc.facts[19].value_at, max(u32))
}

// `remap_facts` and `remap_ext` edge cases: dropped-node `present` isolation, XML subtree `.Namespace`, and `nil_allocator` OOM.
@(test)
remap_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	nodes := [?]tape.Node{
		{kind = .Object, role = .Value, n = 4},
		{kind = .Object, role = .Value, n = 3},
		{kind = .String, role = .Value, n = 1, spelling = tape.date_bits(.Datetime)},
		{kind = .String, role = .Value, n = 1},
	}
	// Subtree rooted at node 1 (`[1, 4)`): drop node 2 (`NO_NODE`), keep nodes 1->0 and 3->1.
	old_to_new := [?]tape.Node_Index{0, tape.NO_NODE, 1}
	new_nodes := [?]tape.Node{
		{kind = .Object, role = .Value, n = 2},
		{kind = .String, role = .Value, n = 1},
	}
	facts := [?]tape.Fact{
		{node = 2, kind = .Comment, lo = 1},   // on dropped node -> must NOT pollute `present`
		{node = 3, kind = .Attribute, lo = 2}, // on kept node -> kept
	}
	scopes := [?]tape.Markup_Scope{{node = 1, end = 4, parent = tape.NO_SCOPE}}
	uris := [?]tape.Markup_Uri{{fact = 1, lo = 0, n = 2}}
	uri_text := transmute([]u8)string("u1")
	mext, merr := tape.ext_make({format = tape.Markup_Ext{scopes = scopes[:], uris = uris[:], uri_text = uri_text, whole = true}}, alloc)
	testing.expect_value(t, merr, nil)
	defer free(mext, alloc)

	doc := tape.Document{
		nodes   = nodes[:],
		facts   = facts[:],
		present = {.Comment, .Attribute, .Tag, .Namespace},
		flags   = {.Dates},
		ext     = mext,
	}

	entries: [dynamic]docbuf.Remapped_Fact
	entries.allocator = alloc
	defer delete(entries)

	rfacts, rpresent, rerr := docbuf.remap_facts(&doc, 1, 4, old_to_new[:], &entries, alloc)
	testing.expect_value(t, rerr, nil)
	defer delete(rfacts, alloc)
	testing.expect_value(t, len(rfacts), 1)
	testing.expect_value(t, rfacts[0].node, tape.Node_Index(1))
	// `.Comment` and spelled `.Tag` (from dropped node 2) are absent; `.Attribute` and XML `.Namespace` are kept.
	testing.expect_value(t, rpresent, tape.Facts{.Attribute, .Namespace})

	// `remap_facts` and `remap_ext` return `.Out_Of_Memory` under `nil_allocator` instead of silently dropping entries.
	nil_entries: [dynamic]docbuf.Remapped_Fact
	nil_entries.allocator = mem.nil_allocator()
	_, _, nerr := docbuf.remap_facts(&doc, 1, 4, old_to_new[:], &nil_entries, alloc)
	testing.expect_value(t, nerr, runtime.Allocator_Error.Out_Of_Memory)

	_, mnil_err := docbuf.remap_ext(&doc, 1, 4, old_to_new[:], new_nodes[:], entries[:], alloc, mem.nil_allocator())
	testing.expect_value(t, mnil_err, runtime.Allocator_Error.Out_Of_Memory)

	ends := [?]tape.Html_End{{node = 1, end = 10}}
	hext, herr := tape.ext_make({format = tape.Html_Ext{ends = ends[:]}}, alloc)
	testing.expect_value(t, herr, nil)
	defer free(hext, alloc)
	hdoc := tape.Document{nodes = nodes[:], ext = hext}
	_, hnil_err := docbuf.remap_ext(&hdoc, 1, 4, old_to_new[:], new_nodes[:], nil, alloc, mem.nil_allocator())
	testing.expect_value(t, hnil_err, runtime.Allocator_Error.Out_Of_Memory)
}
