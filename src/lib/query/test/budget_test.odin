package query_test

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

@(private = "file")
wide_object_text :: proc(count: int, distinct_count := 0) -> string {
	sb := strings.builder_make()
	strings.write_byte(&sb, '{')
	for i in 0 ..< count {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, `"k%d":%d`, i % distinct_count if distinct_count > 0 else i, i)
	}
	strings.write_byte(&sb, '}')
	out := strings.clone(strings.to_string(sb))
	strings.builder_destroy(&sb)
	return out
}

// Wide-object reads fall back from the document index to `tape` scratch allocations; those must
// count against the heap budget and free through the same counted allocator.
@(test)
wide_document_tape_reads_count_against_heap_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	unique_text := wide_object_text(70)
	defer delete(unique_text)
	unique := read_text(t, h, unique_text)

	dupe_text := wide_object_text(70, distinct_count = 3)
	defer delete(dupe_text)
	dupe := read_text(t, h, dupe_text)

	h.limit = h.used
	n := query.length_of(h, unique)
	testing.expect_value(t, n, 70)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	c, cs := query.cursor_open(h, dupe)
	testing.expect_value(t, cs, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	if cs == .Ok {
		query.cursor_close(&c)
	}
	query.clear_error(h)

	h.limit = 0
	testing.expect_value(t, query.length_of(h, dupe), 3)
	testing.expect_value(t, h.err.kind, query.Error_Kind.None)
	c, cs = query.cursor_open(h, dupe)
	testing.expect_value(t, cs, query.Status.Ok)
	edges := 0
	for {
		k, v, more, ns := query.cursor_next(h, &c)
		testing.expect_value(t, ns, query.Status.Ok)
		if !more {
			break
		}
		edges += 1
		query.release(h, k)
		query.release(h, v)
	}
	query.cursor_close(&c)
	testing.expect_value(t, edges, 3)

	query.release(h, dupe)
	query.release(h, unique)
	testing.expect_value(t, query.heap_live(h), u64(0))
}

// Direct node JSON writing opens document containers through the counted heap allocator.
@(test)
write_json_node_children_count_against_heap_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	text := wide_object_text(70, distinct_count = 3)
	defer delete(text)
	v := read_text(t, h, text)

	out := make([dynamic]u8, 0, 8192, context.allocator)
	defer delete(out)

	h.limit = h.used
	st := query.write_json(h, &out, v)
	testing.expect_value(t, st, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
	testing.expect_value(t, len(out), 0)

	h.limit = 0
	st = query.write_json(h, &out, v)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, len(out) > 0)

	query.release(h, v)
	testing.expect_value(t, query.heap_live(h), u64(0))
}

// Structural origin paths allocate their segment/text buffers through the counted heap allocator.
@(test)
origin_path_allocations_count_against_heap_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	root := read_text(t, h, `{"a":{"b":[1,2]}}`)
	defer query.release(h, root)
	a, as := query.member(h, root, "a")
	testing.expect_value(t, as, query.Status.Ok)
	defer query.release(h, a)
	b, bs := query.member(h, a, "b")
	testing.expect_value(t, bs, query.Status.Ok)
	defer query.release(h, b)

	np: tape.Node_Path
	h.limit = h.used
	ok, err := query.value_origin_path(h, b, &np)
	testing.expect(t, !ok)
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
	tape.destroy_node_path(&np)

	h.limit = 0
	ok, err = query.value_origin_path(h, b, &np)
	testing.expect(t, ok && err == nil)
	testing.expect(t, len(np.segs) > 0)
	tape.destroy_node_path(&np)
}

// Object key-table allocations count against the budget and release exactly through the counted allocator.
@(test)
object_slot_table_counts_and_frees_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	obj, os := query.make_object(h, 16)
	testing.expect_value(t, os, query.Status.Ok)
	for i in 0 ..< 8 {
		kbuf: [32]u8
		key, ks := query.text_value(h, fmt.bprintf(kbuf[:], "key_%d", i))
		testing.expect_value(t, ks, query.Status.Ok)
		testing.expect_value(t, query.object_put(h, &obj, key, query.int_value(i64(i))), query.Status.Ok)
	}
	key9, ks9 := query.text_value(h, "key_8")
	testing.expect_value(t, ks9, query.Status.Ok)
	h.limit = h.used
	st := query.object_put(h, &obj, key9, query.int_value(8))
	testing.expect_value(t, st, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
	h.limit = 0

	query.release(h, obj)
	testing.expect_value(t, query.heap_live(h), u64(0))
}
