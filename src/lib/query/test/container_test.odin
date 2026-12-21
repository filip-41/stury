package query_test

import "base:runtime"
import "core:fmt"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

@(test)
built_deep_copies_what_write_json_prints :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	h.depth = 3

	fits := read_text(t, h, "[[[]]]")
	defer query.release(h, fits)
	out: [dynamic]u8
	defer delete(out)
	testing.expect_value(t, query.write_json(h, &out, fits), query.Status.Ok)
	copied, s := query.built_deep(h, fits)
	testing.expect_value(t, s, query.Status.Ok)
	query.release(h, copied)
	query.clear_error(h)

	too_deep := read_text(t, h, "[[[[]]]]")
	defer query.release(h, too_deep)
	clear(&out)
	testing.expect(t, query.write_json(h, &out, too_deep) != .Ok)
	query.clear_error(h)
	copied, s = query.built_deep(h, too_deep)
	testing.expect(t, s != .Ok)
	query.clear_error(h)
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

	// C2: OOM during Small_Stack(Value, 32) spill leaves tree untouched with original rc/held intact.
	deep, _ := query.make_array(h, 1)
	for _ in 0 ..< 34 {
		outer, _ := query.make_array(h, 1)
		_ = query.append_owned(h, &outer, deep)
		deep = outer
	}
	orig_rc := (^query.Block)(deep.p).rc
	h.limit = h.used
	fbad, fbs := query.freeze(h, deep)
	h.limit = 0
	testing.expect(t, fbs == .Error && h.err.kind == .Memory && fbad.held && (^query.Block)(deep.p).rc == orig_rc)
	query.clear_error(h)
	query.release(h, deep)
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

@(test)
table_row_iteration_keeps_column_keys :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	doc, err := table_text({"name", "age"}, {{"alice", "30"}, {"bob", "40"}}, h.allocator)
	testing.expectf(t, err == nil, "table build failed: %v", err)
	root, rs := query.document_value(h, doc, true)
	testing.expect_value(t, rs, query.Status.Ok)
	defer query.release(h, root)

	row0, es := query.element(h, root, 0)
	testing.expect_value(t, es, query.Status.Ok)
	defer query.release(h, row0)

	c, cs := query.cursor_open(h, row0)
	testing.expect_value(t, cs, query.Status.Ok)
	defer query.cursor_close(&c)

	k0, v0, m0, s0 := query.cursor_next(h, &c)
	testing.expect_value(t, s0, query.Status.Ok)
	testing.expect(t, m0)
	testing.expect_value(t, query.text_of(k0), "name")
	testing.expect_value(t, query.text_of(v0), "alice")
	query.release(h, k0)
	query.release(h, v0)

	k1, v1, m1, s1 := query.cursor_next(h, &c)
	testing.expect_value(t, s1, query.Status.Ok)
	testing.expect(t, m1)
	testing.expect_value(t, query.text_of(k1), "age")
	testing.expect_value(t, query.text_of(v1), "30")
	query.release(h, k1)
	query.release(h, v1)

	_, _, m2, s2 := query.cursor_next(h, &c)
	testing.expect_value(t, s2, query.Status.Ok)
	testing.expect(t, !m2)
}

@(test)
array_without_hash_path_and_batch_object_delete :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// array_without with len(b) > 16 (hash path).
	arr_a, sa := query.make_array(h, 64)
	testing.expect_value(t, sa, query.Status.Ok)
	defer query.release(h, arr_a)
	arr_b, sb := query.make_array(h, 32)
	testing.expect_value(t, sb, query.Status.Ok)
	defer query.release(h, arr_b)
	for i in 0 ..< 64 {
		testing.expect_value(t, query.append_owned(h, &arr_a, query.int_value(i64(i))), query.Status.Ok)
	}
	for i in 0 ..< 32 {
		testing.expect_value(t, query.append_owned(h, &arr_b, query.int_value(i64(i * 2))), query.Status.Ok)
	}
	diff, sd := query.array_without(h, arr_a, arr_b)
	testing.expect_value(t, sd, query.Status.Ok)
	defer query.release(h, diff)
	testing.expect_value(t, len(query.items_of(diff)), 32)
	for item, idx in query.items_of(diff) {
		testing.expect_value(t, item.i, i64(idx * 2 + 1))
	}

	// Batch object delete (> SMALL_ENTRIES) keeps remaining keys searchable.
	obj, _ := query.make_object(h, 32)
	defer query.release(h, obj)
	for i in 0 ..< 32 {
		buf: [16]u8
		kv, _ := query.text_value(h, fmt.bprintf(buf[:], "k%d", i))
		testing.expect_value(t, query.object_put(h, &obj, kv, query.int_value(i64(i))), query.Status.Ok)
	}
	del_paths, _ := query.make_array(h, 16)
	defer query.release(h, del_paths)
	for i in 0 ..< 16 {
		buf: [16]u8
		kv, _ := query.text_value(h, fmt.bprintf(buf[:], "k%d", i * 2))
		seg, _ := query.make_array(h, 1)
		_ = query.append_owned(h, &seg, kv)
		_ = query.append_owned(h, &del_paths, seg)
	}
	obj_del, ds := query.del_paths(h, obj, del_paths)
	testing.expect_value(t, ds, query.Status.Ok)
	obj = obj_del
	testing.expect_value(t, query.length_of(h, obj), 16)
	for i in 0 ..< 32 {
		buf: [16]u8
		testing.expect_value(t, query.has_member(h, obj, fmt.bprintf(buf[:], "k%d", i)), i % 2 == 1)
	}
	// C4: detach_sole_node_text_slow must preserve a prior error sitting in h.err.
	sdoc := read_text(t, h, `["hello_world_padding_for_doc_size"]`)
	sval, _ := query.element(h, sdoc, 0)
	query.release(h, sdoc)
	h.detach_scalars = true
	_ = query.raise_text(h, "prior")
	saved_alloc := h.allocator
	h.allocator = util.refusing_allocator()
	_ = query.append_owned(h, &arr_a, sval)
	h.allocator = saved_alloc
	testing.expect_value(t, h.err.kind, query.Error_Kind.Raised)
	query.clear_error(h)

	// C3: array_without with >16 NaNs keeps all NaNs from `a` without quadratic probing.
	nan := query.double_value(transmute(f64)u64(0x7FF8000000000000))
	na, _ := query.make_array(h, 24)
	defer query.release(h, na)
	nb, _ := query.make_array(h, 24)
	defer query.release(h, nb)
	for _ in 0 ..< 24 {
		_ = query.append_owned(h, &na, nan)
		_ = query.append_owned(h, &nb, nan)
	}
	nd, nds := query.array_without(h, na, nb)
	testing.expect(t, nds == .Ok && len(query.items_of(nd)) == 24)
	query.release(h, nd)
}

@(test)
guard_empty_partial_document_taints_heap :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Partial document with no root node sets h.tainted = true via tape.root.
	demand, derr := tape.demand_of({{tape.Name("missing")}})
	testing.expect(t, derr == nil)
	defer tape.destroy_demand(&demand)
	doc, err := scan_text(`{"other":1}`, &demand, allocator = h.allocator)
	testing.expect(t, err == nil)
	v, s := query.document_value(h, doc, true)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, v)
	// equal(v, v) must not take the pointer shortcut on a partial document; touching its unloaded members taints h.
	testing.expect(t, !h.tainted)
	_, _ = query.equal(h, v, v)
	query.clear_error(h)
	testing.expect(t, h.tainted)
}

@(test)
object_hash_growth_and_overwrites :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Built object with short (0..8B) and long (>16B) keys across slot table growth and overwrites.
	obj, os := query.make_object(h, 4)
	testing.expect_value(t, os, query.Status.Ok)
	defer query.release(h, obj)
	for i in 0 ..< 40 {
		buf: [48]u8
		ks := ""
		if i == 0 {
			ks = ""
		} else if i < 20 {
			ks = fmt.bprintf(buf[:], "k%d", i)
		} else {
			ks = fmt.bprintf(buf[:], "long_object_key_prefix_%02d_suffix", i)
		}
		kv, kvs := query.text_value(h, ks)
		testing.expect_value(t, kvs, query.Status.Ok)
		testing.expect_value(t, query.object_put(h, &obj, kv, query.int_value(i64(i))), query.Status.Ok)
	}
	// Overwrite existing short and long keys.
	for ks in ([]string{"", "k7", "long_object_key_prefix_25_suffix"}) {
		kv, kvs := query.text_value(h, ks)
		testing.expect_value(t, kvs, query.Status.Ok)
		testing.expect_value(t, query.object_put(h, &obj, kv, query.int_value(999)), query.Status.Ok)
		got, gs := query.member(h, obj, ks)
		testing.expect_value(t, gs, query.Status.Ok)
		v_i, ok := query.as_i64(got)
		testing.expect(t, ok && v_i == 999)
		query.release(h, got)
	}
	testing.expect_value(t, query.length_of(h, obj), 40)
}

@(test)
flatten_enforces_depth_limit :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	h.depth = 20

	deep := query.int_value(1)
	for _ in 0 ..< 50 {
		a, s := query.make_array(h, 1)
		testing.expect_value(t, s, query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &a, deep), query.Status.Ok)
		deep = a
	}
	defer query.release(h, deep)

	// Unbounded flatten (`depth = -1`) must fail cleanly with .Depth instead of walking past depth_limit(h).
	_, fs := query.flatten(h, deep, -1)
	testing.expect_value(t, fs, query.Status.Error)
	e := query.take_error(h)
	testing.expect_value(t, e.kind, query.Error_Kind.Depth)
	query.destroy_error(h, &e)

	// Bounded flatten within depth_limit(h) succeeds.
	shallow, fs2 := query.flatten(h, deep, 5)
	testing.expect_value(t, fs2, query.Status.Ok)
	query.release(h, shallow)
}

@(test)
slice_key_oom_does_not_leak_start :: proc(t: ^testing.T) {
	util.deadline(t)
	// Slice object where `"start"` is an escaped string (decoded/allocated on `member`) and `"end"` also allocates.
	// Sweeping allocator failures must leave `heap_live == 0` and zero leaked blocks.
	run_slice :: proc(data: rawptr, alloc: runtime.Allocator) {
		leaked := (^int)(data)
		fh: query.Heap
		query.heap_init(&fh, alloc)
		defer query.heap_destroy(&fh)

		adoc, aerr := build_text(`[1, 2, 3, 4]`, allocator = alloc)
		if aerr != nil {
			return
		}
		arr, as := query.document_value(&fh, adoc, true)
		if as != .Ok {
			tape.destroy_document(&adoc)
			query.clear_error(&fh)
			return
		}
		kdoc, kerr := build_text(`{"start":"a\nb","end":"c\nd"}`, allocator = alloc)
		if kerr != nil {
			query.release(&fh, arr)
			return
		}
		key, ks := query.document_value(&fh, kdoc, true)
		if ks != .Ok {
			tape.destroy_document(&kdoc)
			query.release(&fh, arr)
			query.clear_error(&fh)
			return
		}
		v, s := query.get(&fh, arr, key)
		if s == .Ok {
			query.release(&fh, v)
		} else {
			query.clear_error(&fh)
		}
		query.release(&fh, key)
		query.release(&fh, arr)
		leaked^ += int(query.heap_live(&fh))
	}
	leaked: int
	sweep := util.sweep_failures(run_slice, &leaked)
	testing.expect(t, sweep.runs > 5)
	testing.expect_value(t, sweep.bad, 0)
	testing.expect_value(t, leaked, 0)
}
