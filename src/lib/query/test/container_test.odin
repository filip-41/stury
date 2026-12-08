package query_test

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/query"
import "stury:testkit/util"

@(private = "file")
refuse_all :: proc(_: rawptr, _: runtime.Allocator_Mode, _: int, _: int, _: rawptr, _: int, _: runtime.Source_Code_Location) -> ([]byte, runtime.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
length_of_wide_object_without_a_table_is_never_zero :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	text := strings.builder_make()
	defer strings.builder_destroy(&text)
	strings.write_byte(&text, '{')
	for i in 0 ..< 200 {
		if i > 0 {
			strings.write_byte(&text, ',')
		}
		fmt.sbprintf(&text, `"k%d":%d`, i, i)
	}
	strings.write_byte(&text, '}')
	v := read_text(t, h, strings.to_string(text))
	defer query.release(h, v)

	good := h.allocator
	h.allocator = {procedure = refuse_all}
	n := query.length_of(h, v)
	failed := h.err.kind == .Memory
	h.allocator = good
	query.clear_error(h)
	testing.expectf(t, n == 200 || failed, "length %d with no error", n)
}

@(test)
built_deep_copies_what_write_json_prints :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	h.depth = 3

	fits := read_text(t, h, "[[[[]]]]")
	defer query.release(h, fits)
	out: [dynamic]u8
	defer delete(out)
	testing.expect_value(t, query.write_json(h, &out, fits), query.Status.Ok)
	copied, s := query.built_deep(h, fits)
	testing.expect_value(t, s, query.Status.Ok)
	query.release(h, copied)
	query.clear_error(h)

	too_deep := read_text(t, h, "[[[[[]]]]]")
	defer query.release(h, too_deep)
	clear(&out)
	testing.expect(t, query.write_json(h, &out, too_deep) != .Ok)
	query.clear_error(h)
	copied, s = query.built_deep(h, too_deep)
	testing.expect(t, s != .Ok)
	query.clear_error(h)
}

@(test)
built_deep_keeps_each_object_key_order :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	v := read_text(t, h, `[{"a":1,"b":2},{"b":3,"a":4}]`)
	defer query.release(h, v)
	copied, s := query.built_deep(h, v)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, copied)
	testing.expect_value(t, as_json(h, copied), `[{"a":1,"b":2},{"b":3,"a":4}]`)
}

@(test)
freeze_leaves_the_count_of_a_document_node_alone :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	v := read_text(t, h, `{"a":1}`)
	arr, s := query.make_array(h, 1)
	testing.expect_value(t, s, query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &arr, query.retain(v)), query.Status.Ok)
	frozen, fs := query.freeze(h, arr)
	testing.expect_value(t, fs, query.Status.Ok)
	testing.expect_value(t, (^query.Block)(v.p).rc, 2)
	testing.expect_value(t, as_json(h, frozen), `[{"a":1}]`)
	// The frozen array never releases its share of the document.
	query.release(h, v)
	query.release(h, v)
}

@(test)
object_merge_replaces_or_merges_members :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	a := read_text(t, h, `{"a":{"x":1},"b":2}`)
	defer query.release(h, a)
	b := read_text(t, h, `{"a":{"y":2},"c":3}`)
	defer query.release(h, b)
	flat, fs := query.object_merge(h, a, b, false)
	testing.expect_value(t, fs, query.Status.Ok)
	defer query.release(h, flat)
	testing.expect_value(t, as_json(h, flat), `{"a":{"y":2},"b":2,"c":3}`)
	deep, ds := query.object_merge(h, a, b, true)
	testing.expect_value(t, ds, query.Status.Ok)
	defer query.release(h, deep)
	testing.expect_value(t, as_json(h, deep), `{"a":{"x":1,"y":2},"b":2,"c":3}`)
}
