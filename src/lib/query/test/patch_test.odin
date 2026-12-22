package query_test

import "core:fmt"
import "core:strings"
import "core:testing"
import diff "stury:lib/ops/diff"
import "stury:lib/query"
import mt "stury:testkit/mock_tape"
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

@(test)
merge_and_json_patch_roundtrip_clashing_key_kinds :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	make_clashing :: proc(extra_keys: int, num_first: bool) -> (ds: mt.Doc_Builder) {
		r := mt.open(&ds, .Object, write_delim = true)
		for i in 0 ..< extra_keys {
			k := fmt.tprintf("k%d", i)
			mt.str(&ds, .Key, k)
			mt.num(&ds, "0")
		}
		if num_first {
			nk := mt.num(&ds, "1")
			ds.nodes[nk].role = .Key
			mt.str(&ds, .Value, "j")
			mt.str(&ds, .Key, "1")
			mt.num(&ds, "2")
		} else {
			mt.str(&ds, .Key, "1")
			mt.num(&ds, "2")
			nk := mt.num(&ds, "1")
			ds.nodes[nk].role = .Key
			mt.str(&ds, .Value, "j")
		}
		mt.close(&ds, r, extra_keys + 2, write_delim = true)
		mt.finalize(&ds, &MOCK)
		return ds
	}
	defer free_all(context.temp_allocator)

	// Test both small (<= 8 members) and wide (> 8 members) objects with clashing `"1"` and `1` keys.
	for extra in ([2]int{0, 8}) {
		// Case 1: clashing object as source A -> target B without `"1"`.
		da := make_clashing(extra, num_first = false)
		defer mt.destroy(&da)
		va, sa := query.document_value(h, da.doc, owned = false)
		testing.expect_value(t, sa, query.Status.Ok)
		defer query.release(h, va)

		vb := read_text(t, h, `{"e":3,"C":true}`)
		defer query.release(h, vb)

		mp, ms := query.diff_merge_patch(h, va, vb)
		testing.expect_value(t, ms, query.Status.Ok)
		defer query.release(h, mp)
		applied, as := query.apply_merge_patch(h, va, mp)
		testing.expect_value(t, as, query.Status.Ok)
		defer query.release(h, applied)
		eq, _ := query.equal(h, applied, vb)
		testing.expectf(t, eq, "extra=%d merge patch A->B: got %s", extra, as_json(h, applied))

		// Case 2: target B has clashing `"1":2, 1:"j"` while A already has `"1":"j"`.
		va2 := read_text(t, h, `{"1":"j"}`)
		defer query.release(h, va2)
		vb2_norm, bs := query.built_deep(h, va)
		testing.expect_value(t, bs, query.Status.Ok)
		defer query.release(h, vb2_norm)

		mp2, ms2 := query.diff_merge_patch(h, va2, va)
		testing.expect_value(t, ms2, query.Status.Ok)
		defer query.release(h, mp2)
		app2, as2 := query.apply_merge_patch(h, va2, mp2)
		testing.expect_value(t, as2, query.Status.Ok)
		defer query.release(h, app2)
		eq2, _ := query.equal(h, app2, vb2_norm)
		testing.expectf(t, eq2, "extra=%d merge patch A2->B: got %s want %s", extra, as_json(h, app2), as_json(h, vb2_norm))

		// Case 3: RFC 6902 diff_to_patch + apply_patch_ops round-trip on clashing B (`1:"j", "1":2`).
		db3 := make_clashing(extra, num_first = true)
		defer mt.destroy(&db3)
		vb3, sb3 := query.document_value(h, db3.doc, owned = false)
		testing.expect_value(t, sb3, query.Status.Ok)
		defer query.release(h, vb3)
		vb3_norm, bn3 := query.built_deep(h, vb3)
		testing.expect_value(t, bn3, query.Status.Ok)
		defer query.release(h, vb3_norm)

		patch, perr := diff.diff_to_patch(&da.doc, &db3.doc, {}, context.allocator)
		testing.expect_value(t, perr, nil)
		defer diff.destroy_patch(&patch)
		p3, ps3 := query.apply_patch_ops(h, va, patch.ops)
		testing.expect_value(t, ps3, query.Status.Ok)
		defer query.release(h, p3)
		eq3, _ := query.equal(h, p3, vb3_norm)
		testing.expectf(t, eq3, "extra=%d rfc6902 A->B3: got %s want %s", extra, as_json(h, p3), as_json(h, vb3_norm))
	}
}
