package query_test

import "core:fmt"
import "core:strings"
import "core:testing"
import diff "stury:lib/ops/diff"
import "stury:lib/query"
import "stury:testkit/util"

// RFC 7396 cannot write a null member, so a difference that needs one is refused instead of returned wrong.
@(test)
diff_merge_patch_refuses_null_members_and_keeps_the_rest :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	refused := [?][2]string {
		{`{}`, `{"x":null}`},
		{`{"x":1}`, `{"x":null}`},
		{`{"x":1}`, `{"x":{"y":null}}`},
		{`{"x":{"y":2}}`, `{"x":{"y":null}}`},
		{`1`, `{"x":null}`},
	}
	for c in refused {
		a := read_text(t, h, c[0])
		b := read_text(t, h, c[1])
		got, s := query.diff_merge_patch(h, a, b)
		testing.expectf(t, s == .Error, "%s to %s: not refused", c[0], c[1])
		query.clear_error(h)
		query.release(h, got)
		query.release(h, a)
		query.release(h, b)
	}

	kept := [?][2]string {
		{`{"x":null}`, `{"x":null}`},
		{`{"x":null}`, `{"x":1}`},
		{`1`, `{"x":{"y":2}}`},
		{`{"x":1}`, `{"x":{"y":[null]}}`},
	}
	for c in kept {
		a := read_text(t, h, c[0])
		b := read_text(t, h, c[1])
		mp, s := query.diff_merge_patch(h, a, b)
		testing.expectf(t, s == .Ok, "%s to %s: refused", c[0], c[1])
		applied, as := query.apply_merge_patch(h, a, mp)
		testing.expect_value(t, as, query.Status.Ok)
		eq, _ := query.equal(h, applied, b)
		testing.expectf(t, eq, "%s to %s: patch does not reproduce b", c[0], c[1])
		query.release(h, applied)
		query.release(h, mp)
		query.release(h, a)
		query.release(h, b)
	}
}

// A heap tainted by an earlier unrelated read does not fail a patch of a complete document.
@(test)
patch_of_a_complete_document_ignores_an_earlier_taint :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	tgt := read_text(t, h, `{"a":1}`)
	defer query.release(h, tgt)
	patch := read_text(t, h, `[{"op":"add","path":"/b","value":2}]`)
	defer query.release(h, patch)

	h.tainted = true
	got, s := query.apply_patch(h, tgt, patch)
	testing.expect_value(t, s, query.Status.Ok)
	query.release(h, got)
	got2, s2 := query.apply_patch(h, tgt, []diff.Patch_Op{})
	testing.expect_value(t, s2, query.Status.Ok)
	query.release(h, got2)
}

// Repeated edits below one container keep the target and every copied value as they were.
@(test)
patch_nested_edits_leave_target_and_copies_alone :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	tgt := read_text(t, h, `{"a":{"l":[1]},"b":{"l":[1]}}`)
	defer query.release(h, tgt)
	patch := read_text(t, h, `[
		{"op":"add","path":"/a/l/-","value":2},
		{"op":"add","path":"/a/l/-","value":3},
		{"op":"replace","path":"/b/l/0","value":9},
		{"op":"copy","from":"/a/l","path":"/c"},
		{"op":"add","path":"/a/l/-","value":4},
		{"op":"remove","path":"/a/l/0"}
	]`)
	defer query.release(h, patch)
	want := read_text(t, h, `{"a":{"l":[2,3,4]},"b":{"l":[9]},"c":[1,2,3]}`)
	defer query.release(h, want)
	same := read_text(t, h, `{"a":{"l":[1]},"b":{"l":[1]}}`)
	defer query.release(h, same)

	got, s := query.apply_patch(h, tgt, patch)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, got)
	eq, _ := query.equal(h, got, want)
	testing.expectf(t, eq, "got %s", as_json(h, got))
	kept, _ := query.equal(h, tgt, same)
	testing.expect(t, kept)
}

// The merge walks accept the same nesting `write_json` does.
@(test)
merge_patch_walks_accept_the_depth_write_json_accepts :: proc(t: ^testing.T) {
	util.deadline(t)
	DEPTH :: 4
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	h.depth = DEPTH

	nested :: proc(leaf: string) -> string {
		return fmt.tprintf(
			"%s%s%s",
			strings.repeat(`{"k":`, DEPTH, context.temp_allocator),
			leaf,
			strings.repeat("}", DEPTH, context.temp_allocator),
		)
	}
	a := read_text(t, h, nested("1"))
	defer query.release(h, a)
	b := read_text(t, h, nested("2"))
	defer query.release(h, b)

	out := make([dynamic]u8, context.temp_allocator)
	testing.expect_value(t, query.write_json(h, &out, b), query.Status.Ok)

	mp, ds := query.diff_merge_patch(h, a, b)
	testing.expect_value(t, ds, query.Status.Ok)
	defer query.release(h, mp)
	applied, as := query.apply_merge_patch(h, a, mp)
	testing.expect_value(t, as, query.Status.Ok)
	defer query.release(h, applied)

	// B10: flatten_keys / unflatten_keys accept the same depth as write_json and merge_patch.
	flat, fs := query.flatten_keys(h, b, ".")
	testing.expect_value(t, fs, query.Status.Ok)
	defer query.release(h, flat)
	unflat, us := query.unflatten_keys(h, flat, ".")
	testing.expect_value(t, us, query.Status.Ok)
	defer query.release(h, unflat)
}
