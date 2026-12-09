package query_test

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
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
	obj, so := query.make_object(h, 32)
	testing.expect_value(t, so, query.Status.Ok)
	defer query.release(h, obj)
	for i in 0 ..< 32 {
		buf: [16]u8
		ks := fmt.bprintf(buf[:], "k%d", i)
		kv, ks_s := query.text_value(h, ks)
		testing.expect_value(t, ks_s, query.Status.Ok)
		testing.expect_value(t, query.object_put(h, &obj, kv, query.int_value(i64(i))), query.Status.Ok)
	}
	del_list := make([]query.Value, 16)
	defer {
		for k in del_list {
			query.release(h, k)
		}
		delete(del_list)
	}
	for i in 0 ..< 16 {
		buf: [16]u8
		ks := fmt.bprintf(buf[:], "k%d", i * 2)
		kv, ks_s := query.text_value(h, ks)
		testing.expect_value(t, ks_s, query.Status.Ok)
		del_list[i] = kv
	}
	testing.expect_value(t, query.object_delete_many(h, &obj, del_list), query.Status.Ok)
	testing.expect_value(t, query.length_of(h, obj), 16)
	for i in 0 ..< 32 {
		buf: [16]u8
		ks := fmt.bprintf(buf[:], "k%d", i)
		testing.expect_value(t, query.has_member(h, obj, ks), i % 2 == 1)
	}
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
partial_array_slice_element_and_object_hash_paths :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Partial array slice [0:32] exercises indexed `tape.element` on `CONTAINER_PARTIAL` arrays (> INDEX_ELEMENTS).
	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, `{"items":[`)
	for i in 0 ..< 48 {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, `{{"id":%d,"status":%d,"pad":"item_%d"}}`, i, 200 + (i % 5), i)
	}
	strings.write_string(&b, `]}`)
	src := strings.to_string(b)

	demand, derr := tape.demand_of({
		{tape.Name("items"), tape.Slice{lo = 0, hi = 32}, tape.Name("id")},
		{tape.Name("items"), tape.Slice{lo = 0, hi = 32}, tape.Name("status")},
	})
	testing.expect(t, derr == nil)
	defer tape.destroy_demand(&demand)

	doc, serr := scan_text(src, &demand, allocator = h.allocator)
	testing.expectf(t, serr == nil, "scan failed: %v src=%q", serr, src[:min(len(src), 60)])
	if serr != nil {
		return
	}
	// Exercise both unindexed and indexed `tape.element` directly on the partial array (crossing INDEX_ELEMENTS = 16).
	{
		idx: tape.Doc_Index
		idx.allocator = context.allocator
		defer tape.destroy_index(&idx)
		items_node, mp := tape.member({&doc, nil}, tape.ROOT, "items")
		testing.expect_value(t, mp, tape.Presence.Found)
		for indexed in ([]bool{false, true}) {
			r := tape.Reader{&doc, &idx if indexed else nil}
			for i in 0 ..< 48 {
				_, ep := tape.element(r, items_node, i)
				testing.expect_value(t, ep, tape.Presence.Found if i < 32 else tape.Presence.Not_Loaded)
			}
			_, p_neg_miss := tape.element(r, items_node, -1)
			testing.expect_value(t, p_neg_miss, tape.Presence.Not_Loaded)
			_, p_neg_hit := tape.element(r, items_node, -48)
			testing.expect_value(t, p_neg_hit, tape.Presence.Found)
			_, p_oob := tape.element(r, items_node, 48)
			testing.expect_value(t, p_oob, tape.Presence.Missing)
		}
	}
	root, rs := query.document_value(h, doc, true)
	testing.expect_value(t, rs, query.Status.Ok)
	defer query.release(h, root)

	items, ms := query.member(h, root, "items")
	testing.expect_value(t, ms, query.Status.Ok)
	defer query.release(h, items)

	for i in 0 ..< 32 {
		el, es := query.element(h, items, i)
		testing.expect_value(t, es, query.Status.Ok)
		idv, is := query.member(h, el, "id")
		testing.expect_value(t, is, query.Status.Ok)
		id_i, ok := query.as_i64(idv)
		testing.expect(t, ok && id_i == i64(i))
		query.release(h, idv)
		query.release(h, el)
	}
	testing.expect(t, !h.tainted)

	// Sparse partial array (even indices 0,2,...,38 out of 48) exercises binary search in `kept_lookup`.
	{
		paths := make([][]tape.Step, 20, context.allocator)
		defer {
			for p in paths {
				delete(p)
			}
			delete(paths)
		}
		for i in 0 ..< 20 {
			p := make([]tape.Step, 3, context.allocator)
			p[0], p[1], p[2] = tape.Name("items"), tape.Index(i * 2), tape.Name("id")
			paths[i] = p
		}
		sdem, sderr := tape.demand_of(paths)
		testing.expect(t, sderr == nil)
		defer tape.destroy_demand(&sdem)
		sdoc, sserr := scan_text(src, &sdem, allocator = context.allocator)
		testing.expect(t, sserr == nil)
		defer tape.destroy_document(&sdoc)
		sidx: tape.Doc_Index
		sidx.allocator = context.allocator
		defer tape.destroy_index(&sidx)
		sitems, smp := tape.member({&sdoc, nil}, tape.ROOT, "items")
		testing.expect_value(t, smp, tape.Presence.Found)
		for indexed in ([]bool{false, true}) {
			r := tape.Reader{&sdoc, &sidx if indexed else nil}
			for i in 0 ..< 48 {
				_, ep := tape.element(r, sitems, i)
				want := tape.Presence.Found if (i < 40 && i % 2 == 0) else tape.Presence.Not_Loaded
				testing.expect_value(t, ep, want)
			}
		}
	}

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
