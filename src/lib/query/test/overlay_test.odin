package query_test

import "base:runtime"
import "core:testing"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:testkit/util"

@(test)
overlay_value_size_and_reads :: proc(t: ^testing.T) {
	util.deadline(t)
	#assert(size_of(query.Value) == 16)

	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	root, _ := overlay_of(t, h, "{\n  /* note on a */\n  \"a\": 1,\n  /* note on b */\n  \"b\": [10, 20, 30],\n  \"c\": {\"nested\": \"ok\"}\n}\n")
	defer query.release(h, root)
	testing.expect_value(t, root.kind, query.Kind.Overlay)

	// Read unchanged fields through the same Value API.
	testing.expect_value(t, query.type_of(root), query.Type.Object)
	testing.expect_value(t, query.length_of(h, root), 3)

	a_val, as := query.member(h, root, "a")
	testing.expect_value(t, as, query.Status.Ok)
	defer query.release(h, a_val)
	ai, _ := query.as_i64(a_val)
	testing.expect_value(t, ai, i64(1))
	testing.expect_value(t, fact_json(t, h, a_val, .Comment), `["note on a"]`)

	// Mutate through Overlay via query.set_path (`set_path` consumes `root`!) and read back through Overlay_Ref.
	p_arr := make_path(h, "a")
	defer query.release(h, p_arr)

	new_root, ss := query.set_path(h, root, p_arr, query.int_value(999))
	root = query.ABSENT
	testing.expect_value(t, ss, query.Status.Ok)
	defer query.release(h, new_root)

	a2, a2s := query.member(h, new_root, "a")
	testing.expect_value(t, a2s, query.Status.Ok)
	defer query.release(h, a2)
	ai2, _ := query.as_i64(a2)
	testing.expect_value(t, ai2, i64(999))

	// The edit lands, and the untouched values and their comments stay.
	testing.expect_value(t, as_json(h, new_root), `{"a":999,"b":[10,20,30],"c":{"nested":"ok"}}`)
	b_after, _ := query.member(h, new_root, "b")
	defer query.release(h, b_after)
	testing.expect_value(t, fact_json(t, h, b_after, .Comment), `["note on b"]`)
}

@(test)
overlay_reconcile_preserves_provenance :: proc(t: ^testing.T) {
	util.deadline(t)
	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	text :: "{\n  \"keep\": { \"weird\" :  [ 1,  2 ] },\n  \"change\": 10\n}\n"
	doc, err := build_text(text, allocator = runtime.heap_allocator())
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)
	doc_val, ds := query.document_value(h, doc, owned = false)
	testing.expect_value(t, ds, query.Status.Ok)
	defer query.release(h, doc_val)
	keep_val, _ := query.member(h, doc_val, "keep")
	rebuilt, _ := query.make_object(h, 2)
	defer query.release(h, rebuilt)
	testing.expect_value(t, query.object_put(h, &rebuilt, query.text_borrowed("keep"), keep_val), query.Status.Ok)
	testing.expect_value(t, query.object_put(h, &rebuilt, query.text_borrowed("change"), query.int_value(20)), query.Status.Ok)
	doc_root, ov, ovs := query.overlay_from_doc(h, doc, doc_owned = false)
	testing.expect_value(t, ovs, query.Status.Ok)
	defer query.release(h, doc_root)
	testing.expect(t, query.reconcile_overlay(h, ov, rebuilt) == nil)
	testing.expect_value(t, as_json(h, doc_root), `{"keep":{"weird":[1,2]},"change":20}`)
	root, ov2 := overlay_of(t, h, text)
	defer query.release(h, root)
	kept, _ := query.member(h, root, "keep")
	again, _ := query.make_object(h, 2)
	defer query.release(h, again)
	testing.expect_value(t, query.object_put(h, &again, query.text_borrowed("keep"), kept), query.Status.Ok)
	testing.expect_value(t, query.object_put(h, &again, query.text_borrowed("change"), query.int_value(20)), query.Status.Ok)
	testing.expect(t, query.reconcile_overlay(h, ov2, again) == nil)
	root_h, _ := edit.ensure_root(ov2)
	keep_h, _, found := edit.lookup_member(ov2, root_h, "keep")
	testing.expect(t, found)
	if keep_node, has := edit.get_node(ov2, keep_h); has {
		testing.expect(t, !keep_node.has_edits)
	}
	change_h, _, change_found := edit.lookup_member(ov2, root_h, "change")
	testing.expect(t, change_found)
	if change_node, has := edit.get_node(ov2, change_h); has {
		testing.expect(t, change_node.has_edits)
	}
	testing.expect_value(t, as_json(h, root), `{"keep":{"weird":[1,2]},"change":20}`)
}

@(test)
overlay_big_int_escaped_strings_patch_cow_and_lifetime :: proc(t: ^testing.T) {
	util.deadline(t)
	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	// 1. Escaped base string read via `.Overlay` MUST decode (`"hi\n\"there\""`), never raw escaped bytes!
	//    Plus `.Big` (>64-bit integer) written into `.Overlay` must NOT UAF and must round-trip cleanly!
	{
		root, _ := overlay_of(t, h, `{"s": "hi\n\"there\"", "n": 1}`)

		sv, ss := query.member(h, root, "s")
		testing.expect_value(t, ss, query.Status.Ok)
		testing.expect_value(t, query.text_of(sv), "hi\n\"there\"")
		query.release(h, sv)

		// Write a >64-bit integer `.Big` into `.n` via `set_one`!
		big_node := read_text(t, h, "123456789012345678901234567890")
		big_v, bs := query.number_of(h, big_node)
		testing.expect_value(t, bs, query.Status.Ok)
		query.release(h, big_node)
		kn, _ := query.text_value(h, "n")
		defer query.release(h, kn)
		st: query.Status
		root, st = query.set_one(h, root, kn, query.retain(big_v))
		testing.expect_value(t, st, query.Status.Ok)

		// Read back `.n` from `.Overlay` and verify exact `write_json` + `compare`!
		nv, ns := query.member(h, root, "n")
		testing.expect_value(t, ns, query.Status.Ok)
		buf := make([dynamic]u8, runtime.heap_allocator())
		defer delete(buf)
		testing.expect_value(t, query.write_json(h, &buf, nv), query.Status.Ok)
		testing.expect_value(t, string(buf[:]), "123456789012345678901234567890")
		cmp, cs := query.compare(h, nv, big_v)
		testing.expect_value(t, cs, query.Status.Ok)
		testing.expect_value(t, cmp, 0)
		query.release(h, big_v)
		query.release(h, nv)

		// The overlay's document holds the exact big integer and the escaped string.
		testing.expect_value(t, as_json(h, root), `{"s":"hi\n\"there\"","n":123456789012345678901234567890}`)
		query.release(h, root)
	}

	// 2. `.Overlay` COW aliasing: holding an extra ref prevents in-place mutation of the original overlay!
	{
		root, ov := overlay_of(t, h, `{"a": 1}`)
		alias := query.retain(root)
		defer query.release(h, alias)

		ka, _ := query.text_value(h, "a")
		defer query.release(h, ka)
		mutated, ms := query.set_one(h, root, ka, query.int_value(99))
		testing.expect_value(t, ms, query.Status.Ok)
		defer query.release(h, mutated)

		// `mutated` has `a = 99`, while `alias` AND `ov` remain untouched (`a = 1`, `!ov.dirty`)!
		mv, _ := query.member(h, mutated, "a")
		av, _ := query.member(h, alias, "a")
		defer query.release(h, mv)
		defer query.release(h, av)
		testing.expect_value(t, query.as_f64(mv), f64(99))
		testing.expect_value(t, query.as_f64(av), f64(1))
		testing.expect(t, !ov.dirty)
	}

	// 3. `apply_patch` on `.Overlay` materializes safely without casting `.Overlay` to `^Object_Block`!
	{
		root, _ := overlay_of(t, h, `{"a": 1, "b": [10, 20]}`)
		defer query.release(h, root)
		patch_v := read_text(t, h, `[{"op":"replace","path":"/a","value":7},{"op":"add","path":"/b/1","value":15}]`)
		defer query.release(h, patch_v)
		patched, as := query.apply_patch(h, root, patch_v)
		testing.expect_value(t, as, query.Status.Ok)
		defer query.release(h, patched)
		testing.expect_value(t, as_json(h, patched), `{"a":7,"b":[10,15,20]}`)
	}
}

@(test)
overlay_same_ov_assign_cow_facts_decode_and_provenance :: proc(t: ^testing.T) {
	util.deadline(t)
	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	// 1. Bug #1: Same-overlay assignments (`.b = .a`, `.a = 42 | .b = .a`, `.[1] = .[0]`, `.a = .a.b`, `.a = .`)
	//    must NOT silently drop as no-ops!
	{
		root, _ := overlay_of(t, h, `{"a": {"x": 1}, "b": 0, "arr": [10, 20]}`)
		defer query.release(h, root)

		// .b = .a (base subtree -> .Base_Ref)
		av, _ := query.member(h, root, "a")
		kb, _ := query.text_value(h, "b")
		defer query.release(h, kb)
		st: query.Status
		root, st = query.set_one(h, root, kb, av)
		testing.expect_value(t, st, query.Status.Ok)

		// .[1] = .[0] on array
		arr_v, _ := query.member(h, root, "arr")
		e0, _ := query.element(h, arr_v, 0)
		p_arr1 := read_text(t, h, `["arr", 1]`)
		defer query.release(h, p_arr1)
		query.release(h, arr_v)
		root, st = query.set_path(h, root, p_arr1, e0)
		testing.expect_value(t, st, query.Status.Ok)

		// Both copies land, while unedited `a.x` stays untouched.
		testing.expect_value(t, as_json(h, root), `{"a":{"x":1},"b":{"x":1},"arr":[10,10]}`)
	}

	// 2. Bug #2 + Bug #5: Scalar fact write COW isolation + `text_of` on `SPELLING_DECODE` `.Overlay`!
	{
		root, ov := overlay_of(t, h, "{\n  \"s\": \"a\\nb\"\n}\n")
		alias := query.retain(root)
		defer query.release(h, alias)

		// Write comment onto aliased root -> must COW-clone without mutating `alias` or `ov`!
		p_cmt, _ := query.make_array(h, 2)
		kf, _ := query.fact_key(h, .Comment)
		_ = query.append_owned(h, &p_cmt, query.text_borrowed("s"))
		_ = query.append_owned(h, &p_cmt, kf)
		defer query.release(h, p_cmt)
		cval, _ := query.text_value(h, "note")
		mutated, ms := query.set_path(h, root, p_cmt, cval)
		testing.expect_value(t, ms, query.Status.Ok)
		defer query.release(h, mutated)

		// Unedited `alias.s` comment must STILL be null (`!ov.dirty`)!
		testing.expect(t, !ov.dirty)
		a_s, _ := query.member(h, alias, "s")
		defer query.release(h, a_s)
		testing.expect_value(t, fact_json(t, h, a_s, .Comment), "null")

		// `mutated.s` is an `.Overlay` wrapping `"a\nb"` with fact `"note"`: `text_of` MUST decode `\n`!
		m_s, _ := query.member(h, mutated, "s")
		defer query.release(h, m_s)
		testing.expect_value(t, m_s.kind, query.Kind.Overlay)
		testing.expect_value(t, query.text_of(m_s), "a\nb")

		// Scalar root `.Overlay` wrapping `"a\nb"` directly must also decode `\n`!
		rs_v, _ := overlay_of(t, h, `"a\nb"`)
		defer query.release(h, rs_v)
		testing.expect_value(t, query.text_of(rs_v), "a\nb")
	}

	// 3. Bug #9: `overlay_wrap_child` preserves `unlinked_parents == false` when traversing `.Overlay`!
	{
		root, ov := overlay_of(t, h, `{"a": {"b": {"c": 1}}}`)
		defer query.release(h, root)
		a_v, _ := query.member(h, root, "a")
		defer query.release(h, a_v)
		b_v, _ := query.member(h, a_v, "b")
		defer query.release(h, b_v)
		testing.expect(t, !ov.unlinked_parents)
	}
}

@(test)
fact_read_of_a_base_value_ignores_which_overlay_was_read_last :: proc(t: ^testing.T) {
	util.deadline(t)
	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	root_a, _ := overlay_of(t, h, "{\"s\": \"a\\nb\"}")
	defer query.release(h, root_a)
	root_b, _ := overlay_of(t, h, "{\"s\": \"x\"}")
	defer query.release(h, root_b)

	before, _ := query.member(h, root_a, "s")
	defer query.release(h, before)
	path, _ := query.make_array(h, 2)
	defer query.release(h, path)
	step, _ := query.fact_key(h, .Comment)
	_ = query.append_owned(h, &path, query.text_borrowed("s"))
	_ = query.append_owned(h, &path, step)
	note, _ := query.text_value(h, "note")
	written, ws := query.set_path(h, query.retain(root_a), path, note)
	testing.expect_value(t, ws, query.Status.Ok)
	defer query.release(h, written)

	testing.expect_value(t, fact_json(t, h, before, .Comment), "null")
	other, _ := query.member(h, root_b, "s")
	defer query.release(h, other)
	testing.expect_value(t, fact_json(t, h, before, .Comment), "null")
}

// A fresh overlay of `text` over `format` (default mock), owned by the heap's tracking allocator.
@(private = "file")
overlay_of :: proc(t: ^testing.T, h: ^query.Heap, text: string, format: ^tape.Format = nil) -> (query.Value, ^edit.Overlay) {
	doc, err := build_text(text, format, allocator = h.allocator)
	testing.expect(t, err == nil)
	root, ov, st := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)
	return root, ov
}

@(private = "file")
make_path :: proc(h: ^query.Heap, keys: ..string) -> query.Value {
	arr, _ := query.make_array(h, len(keys))
	for k in keys {
		kv, _ := query.text_value(h, k)
		_ = query.append_owned(h, &arr, kv)
	}
	return arr
}

@(test)
paths_delete_from_an_overlay_and_keep_the_rest :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	root, _ := overlay_of(t, h, `{"a": 1, "b": [10, 20, 30], "c": {"n": "ok", "m": 2}}`)
	paths := read_text(t, h, `[["a"], ["b", 1], ["c", "m"], ["zz"]]`)
	defer query.release(h, paths)
	got, s := query.del_paths(h, root, paths)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, got)
	testing.expect_value(t, as_json(h, got), `{"b":[10,30],"c":{"n":"ok"}}`)
}

@(test)
set_path_creates_missing_members_and_refuses_a_scalar_parent :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	root, _ := overlay_of(t, h, `{"a": 1, "c": {"n": "ok"}}`)
	deep := read_text(t, h, `["c", "d", "e"]`)
	defer query.release(h, deep)
	made, s := query.set_path(h, root, deep, query.int_value(5))
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, made)
	testing.expect_value(t, as_json(h, made), `{"a":1,"c":{"n":"ok","d":{"e":5}}}`)

	through := read_text(t, h, `["a", "x"]`)
	defer query.release(h, through)
	kept := query.retain(made)
	_, s = query.set_path(h, kept, through, query.int_value(1))
	testing.expect_value(t, s, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Types)
	query.clear_error(h)
	testing.expect_value(t, as_json(h, made), `{"a":1,"c":{"n":"ok","d":{"e":5}}}`)
}

@(test)
a_fact_written_on_an_overlay_reads_back_and_leaves_the_values :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	root, _ := overlay_of(t, h, `{"a": 1, "b": 2}`)
	defer query.release(h, root)
	a, _ := query.member(h, root, "a")
	note, _ := query.text_value(h, "kept")
	written, s := query.fact_write_any(h, a, .Comment, "", false, note)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, written)
	testing.expect_value(t, fact_json(t, h, written, .Comment), `["kept"]`)
	testing.expect_value(t, as_json(h, written), "1")
	b, _ := query.member(h, root, "b")
	defer query.release(h, b)
	testing.expect_value(t, fact_json(t, h, b, .Comment), "null")
}

@(test)
reconcile_overlay_applies_removed_reordered_and_resized_members :: proc(t: ^testing.T) {
	util.deadline(t)
	base :: `{"a": 1, "b": [1, 2, 3], "c": {"x": 1, "y": 2}}`
	for result in ([]string{
		`{"a":1,"c":{"x":1}}`,
		`{"c":{"y":2,"x":1},"b":[1,2,3],"a":1}`,
		`{"a":1,"b":[1],"c":{"x":1,"y":2}}`,
		`{"a":1,"b":[1,2,3,4,5],"c":{"x":1,"y":2}}`,
		`{"a":1,"b":[],"c":{}}`,
		`{"a":1,"b":"s","c":[1]}`,
		`{"z":0,"a":1,"b":[1,2,3],"c":{"x":1,"y":2}}`,
		`{"z":0,"c":{"y":2,"x":1},"a":1}`,
		`{"q":1,"z":0,"c":{"x":1,"y":2},"b":[3],"a":1}`,
		`7`,
		`[1,2]`,
	}) {
		x: Test_Heap
		heap_start(&x)
		h := &x.h
		doc, err := build_text(base, allocator = h.allocator)
		testing.expect(t, err == nil)
		root, ov, st := query.overlay_from_doc(h, doc, doc_owned = true)
		testing.expect_value(t, st, query.Status.Ok)
		want := read_text(t, h, result)
		testing.expect(t, query.reconcile_overlay(h, ov, want) == nil, result)
		testing.expect_value(t, as_json(h, root), result)
		query.release(h, want)
		query.release(h, root)
		heap_done(t, &x)
	}
}

@(test)
set_path_out_of_memory_sweep_gives_back_every_block :: proc(t: ^testing.T) {
	util.deadline(t)
	run_set_paths :: proc(data: rawptr, alloc: runtime.Allocator) {
		leaked := (^int)(data)
		h: query.Heap
		query.heap_init(&h, alloc)
		defer query.heap_destroy(&h)

		for path_text, i in ([]string{
			`["c","d","e"]`,
			`["b",1]`,
			`["a",{"fact":"comment"}]`,
			`["a","x"]`,
			`["k0","k1","k2","k3","k4","k5","k6","k7","k8","k9","k10","k11","k12","k13","k14","k15","k16","k17","k18","k19"]`,
		}) {
			doc, err := build_text(`{"a": 1, "b": [10, 20], "c": {"n": "ok"}}`, allocator = alloc)
			if err != nil {
				return
			}
			root, _, st := query.overlay_from_doc(&h, doc, doc_owned = true)
			if st != .Ok {
				tape.destroy(&doc)
				query.clear_error(&h)
				continue
			}
			pdoc, perr := build_text(path_text, allocator = alloc)
			if perr != nil {
				query.release(&h, root)
				continue
			}
			path, ps := query.document_value(&h, pdoc, true)
			if ps != .Ok {
				tape.destroy(&pdoc)
				query.release(&h, root)
				query.clear_error(&h)
				continue
			}
			value := query.text_borrowed("note") if i == 2 else query.int_value(5)
			made, s := query.set_path(&h, root, path, value)
			if s == .Ok {
				query.release(&h, made)
			} else {
				query.clear_error(&h)
			}
			query.release(&h, path)
		}
		leaked^ += int(query.heap_live(&h))
	}
	leaked: int
	sweep := util.sweep_failures(run_set_paths, &leaked)
	testing.expect(t, sweep.runs > 20)
	testing.expect_value(t, sweep.bad, 0)
	testing.expect_value(t, leaked, 0)
}

@(test)
document_and_overlay_values_leave_a_refused_document_to_the_caller :: proc(t: ^testing.T) {
	util.deadline(t)
	run :: proc(data: rawptr, alloc: runtime.Allocator) {
		h: query.Heap
		query.heap_init(&h, alloc)
		defer query.heap_destroy(&h)
		for text in ([]string{`{"a": 1}`, `"a\nb"`, `7`}) {
			for as_overlay in ([]bool{false, true}) {
				doc, err := build_text(text, allocator = alloc)
				if err != nil {
					continue
				}
				v: query.Value
				s: query.Status
				if as_overlay {
					v, _, s = query.overlay_from_doc(&h, doc, doc_owned = true)
				} else {
					v, s = query.document_value(&h, doc, true)
				}
				if s == .Ok {
					query.release(&h, v)
				} else {
					tape.destroy(&doc)
					query.clear_error(&h)
				}
			}
		}
	}
	sweep := util.sweep_failures(run, nil)
	testing.expect(t, sweep.runs > 10)
	testing.expect_value(t, sweep.bad, 0)
}

@(test)
reconcile_overlay_with_escaped_doc_keys_and_overlay_keys :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Reconcile against a parsed document whose keys need unescaping (cursor yields rc == 1 key values).
	root, ov := overlay_of(t, h, `{"a\nb": 1, "k\"1": 2, "drop\tme": 3, "nested": {"x\ny": 10, "z\\w": 20}}`)
	defer query.release(h, root)

	want_doc := read_text(t, h, `{"k\"1": 20, "add\nkey": 4, "a\nb": 1, "nested": {"z\\w": 20, "x\ny": 11}}`)
	defer query.release(h, want_doc)
	testing.expect_value(t, query.reconcile_overlay(h, ov, want_doc), edit.Error(nil))
	testing.expect_value(t, as_json(h, root), `{"k\"1":20,"add\nkey":4,"a\nb":1,"nested":{"z\\w":20,"x\ny":11}}`)

	// Reconcile against another overlay value with inserted/reordered escaped keys.
	ov2_root, ov2 := overlay_of(t, h, `{"a\nb": 99, "k\"1": 20}`)
	defer query.release(h, ov2_root)
	ov2_root_h, herr := edit.ensure_root(ov2)
	testing.expect_value(t, herr, edit.Error(nil))
	_, serr := edit.set_member(ov2, ov2_root_h, "fresh\noverlay", edit.val_int(7))
	testing.expect_value(t, serr, edit.Error(nil))

	testing.expect_value(t, query.reconcile_overlay(h, ov, ov2_root), edit.Error(nil))
	testing.expect_value(t, as_json(h, root), `{"a\nb":99,"k\"1":20,"fresh\noverlay":7}`)
}

@(test)
reconcile_overlay_out_of_memory_sweep_gives_back_every_block :: proc(t: ^testing.T) {
	util.deadline(t)
	run_checked :: proc(data: rawptr, alloc: runtime.Allocator) {
		leaked := (^int)(data)
		h: query.Heap
		query.heap_init(&h, alloc)
		defer query.heap_destroy(&h)
		{
			base_doc, berr := build_text(`{"a\nb": 1, "b": [1, 2, 3], "c": {"x": 1, "y": 2}, "drop": 9}`, allocator = alloc)
			if berr != nil {
				return
			}
			root, ov, st := query.overlay_from_doc(&h, base_doc, doc_owned = true)
			if st != .Ok {
				tape.destroy(&base_doc)
				query.clear_error(&h)
				return
			}
			defer query.release(&h, root)

			want_doc, werr := build_text(`{"c": {"y": 2, "x": 10}, "z\tnew": 5, "b": [1, 4], "a\nb": 1}`, allocator = alloc)
			if werr != nil {
				return
			}
			want, ws := query.document_value(&h, want_doc, true)
			if ws != .Ok {
				tape.destroy(&want_doc)
				query.clear_error(&h)
				return
			}
			defer query.release(&h, want)

			if rerr := query.reconcile_overlay(&h, ov, want); rerr != nil {
				query.clear_error(&h)
			}
		}
		leaked^ += int(query.heap_live(&h))
	}
	leaked: int
	sweep := util.sweep_failures(run_checked, &leaked)
	testing.expect(t, sweep.runs > 20)
	testing.expect_value(t, sweep.bad, 0)
	testing.expect_value(t, leaked, 0)
}

@(test)
reconcile_array_preserves_provenance_on_delete_prepend_and_reorder :: proc(t: ^testing.T) {
	util.deadline(t)
	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	// Deleting index 0 of `["a", "b", "c"]` must issue `del_element(0)` and leave `"b"` and `"c"` untouched
	// (preserving their comments instead of overwriting indices 0 and 1 and deleting index 2).
	{
		root, ov := overlay_of(t, h, "{\n  \"list\": [\n    /* first */ \"a\",\n    /* second */ \"b\",\n    /* third */ \"c\"\n  ]\n}\n")
		defer query.release(h, root)

		list_val, ls := query.member(h, root, "list")
		testing.expect_value(t, ls, query.Status.Ok)
		defer query.release(h, list_val)
		e1, _ := query.element(h, list_val, 1)
		e2, _ := query.element(h, list_val, 2)
		new_arr, _ := query.make_array(h, 2)
		_ = query.append_owned(h, &new_arr, e1)
		_ = query.append_owned(h, &new_arr, e2)
		new_root, _ := query.make_object(h, 1)
		k_list, _ := query.text_value(h, "list")
		_ = query.object_put(h, &new_root, k_list, new_arr)
		defer query.release(h, new_root)

		testing.expect_value(t, query.reconcile_overlay(h, ov, new_root), edit.Error(nil))
		testing.expect_value(t, as_json(h, root), `{"list":["b","c"]}`)

		// Inspect overlay delta on `list`: only index 0 deleted, surviving base elements not replaced.
		list_node, lp := tape.member(tape.Reader{doc = ov.base}, tape.ROOT, "list")
		testing.expect_value(t, lp, tape.Presence.Found)
		lh, has_lh := ov.by_base[list_node]
		testing.expect(t, has_lh)
		ln, lok := edit.get_node(ov, lh)
		testing.expect(t, lok && ln.state == .Container_Delta && ln.delta != nil)
		testing.expect_value(t, len(ln.delta.deleted_indices), 1)
		testing.expect_value(t, ln.delta.deleted_indices[0], u32(0))
		testing.expect_value(t, len(ln.delta.inserted_elems), 0)

		// Verify comments stayed attached to `"b"` and `"c"`.
		l_after, _ := query.member(h, root, "list")
		defer query.release(h, l_after)
		b_val, _ := query.element(h, l_after, 0)
		defer query.release(h, b_val)
		testing.expect_value(t, fact_json(t, h, b_val, .Comment), `["second"]`)
		c_val, _ := query.element(h, l_after, 1)
		defer query.release(h, c_val)
		testing.expect_value(t, fact_json(t, h, c_val, .Comment), `["third"]`)
	}

	// Prepending `"z"` to `["a", "b"]` inserts at index 0 without replacing `"a"` or `"b"`.
	{
		root, ov := overlay_of(t, h, `["a", "b"]`)
		defer query.release(h, root)

		e0, _ := query.element(h, root, 0)
		e1, _ := query.element(h, root, 1)
		z_val, _ := query.text_value(h, "z")
		want, _ := query.make_array(h, 3)
		_ = query.append_owned(h, &want, z_val)
		_ = query.append_owned(h, &want, e0)
		_ = query.append_owned(h, &want, e1)
		defer query.release(h, want)

		testing.expect_value(t, query.reconcile_overlay(h, ov, want), edit.Error(nil))
		testing.expect_value(t, as_json(h, root), `["z","a","b"]`)
		rn, rok := edit.get_node(ov, ov.root)
		testing.expect(t, rok && rn.delta != nil && len(rn.delta.deleted_indices) == 0 && len(rn.delta.inserted_elems) == 1 && rn.delta.inserted_elems[0].at == 0)
	}

	// Pure permutation `["c", "a", "b"]` records a reorder without replacing elements.
	{
		root, ov := overlay_of(t, h, `["a", "b", "c"]`)
		defer query.release(h, root)

		e0, _ := query.element(h, root, 0)
		e1, _ := query.element(h, root, 1)
		e2, _ := query.element(h, root, 2)
		want, _ := query.make_array(h, 3)
		_ = query.append_owned(h, &want, e2)
		_ = query.append_owned(h, &want, e0)
		_ = query.append_owned(h, &want, e1)
		defer query.release(h, want)

		testing.expect_value(t, query.reconcile_overlay(h, ov, want), edit.Error(nil))
		testing.expect_value(t, as_json(h, root), `["c","a","b"]`)
		rn, rok := edit.get_node(ov, ov.root)
		testing.expect(t, rok && rn.delta != nil && len(rn.delta.order) == 3 && rn.delta.order[0] == 2 && rn.delta.order[1] == 0 && rn.delta.order[2] == 1)
	}

	// B106-2: out-of-order move combined with insert/delete keeps every comment on its surviving element.
	for pc in ([]struct { idxs: []int, ins: int, want: string, cmts: []string }{
		{{2, 0, 1, -1}, 4, `["c","a","b",4]`, {`["c2"]`, `["c0"]`, `["c1"]`, "null"}},
		{{-1, 2, 0, 1}, 4, `[4,"c","a","b"]`, {"null", `["c2"]`, `["c0"]`, `["c1"]`}},
		{{2, 1, -1}, 99, `["c","b",99]`, {`["c2"]`, `["c1"]`, "null"}},
	}) {
		root, ov := overlay_of(t, h, `[/* c0 */ "a", /* c1 */ "b", /* c2 */ "c"]`)
		want, _ := query.make_array(h, len(pc.idxs))
		for idx in pc.idxs {
			el := query.int_value(i64(pc.ins))
			if idx >= 0 { el, _ = query.element(h, root, idx) }
			_ = query.append_owned(h, &want, el)
		}
		testing.expect_value(t, query.reconcile_overlay(h, ov, want), edit.Error(nil))
		testing.expect_value(t, as_json(h, root), pc.want)
		for want_c, i in pc.cmts {
			el, _ := query.element(h, root, i)
			testing.expect_value(t, fact_json(t, h, el, .Comment), want_c)
			query.release(h, el)
		}
		query.release(h, want)
		query.release(h, root)
	}
}

@(test)
overlay_grouped_container_preserves_facts :: proc(t: ^testing.T) {
	util.deadline(t)
	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	// Repeated grouped markup elements with child containers (simulating `<r><e><c>a</c></e><e><c>b</c></e></r>`).
	doc, err := build_text(`{"r": {"e": {"c": "a"}, "e": {"c": "b"}}}`, &MOCK_MARKUP, allocator = runtime.heap_allocator())
	testing.expect(t, err == nil)
	root, _, st := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)

	// Set `.r.e[1].&id = "3"` via `set_path` and verify the attribute survives `write_container_to_handle`.
	attr_k, aks := query.attribute_key(h, "id")
	testing.expect_value(t, aks, query.Status.Ok)
	defer query.release(h, attr_k)

	path, ps := query.make_array(h, 4)
	testing.expect_value(t, ps, query.Status.Ok)
	defer query.release(h, path)
	testing.expect_value(t, query.append_owned(h, &path, query.text_borrowed("r")), query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &path, query.text_borrowed("e")), query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &path, query.int_value(1)), query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &path, query.retain(attr_k)), query.Status.Ok)

	val3, v3s := query.text_value(h, "3")
	testing.expect_value(t, v3s, query.Status.Ok)
	updated, us := query.set_path(h, root, path, val3)
	testing.expect_value(t, us, query.Status.Ok)
	defer query.release(h, updated)

	got_id, gs := query.get_path(h, updated, path)
	testing.expect_value(t, gs, query.Status.Ok)
	defer query.release(h, got_id)
	testing.expect_value(t, as_json(h, got_id), `"3"`)

	// Child content is intact too.
	cpath, cps := query.make_array(h, 4)
	testing.expect_value(t, cps, query.Status.Ok)
	defer query.release(h, cpath)
	testing.expect_value(t, query.append_owned(h, &cpath, query.text_borrowed("r")), query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &cpath, query.text_borrowed("e")), query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &cpath, query.int_value(1)), query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &cpath, query.text_borrowed("c")), query.Status.Ok)

	got_c, gcs := query.get_path(h, updated, cpath)
	testing.expect_value(t, gcs, query.Status.Ok)
	defer query.release(h, got_c)
	testing.expect_value(t, as_json(h, got_c), `"b"`)

	// Same-overlay `.Overlay` string assigned to a grouped attribute fact must not silently drop on COW clone.
	cmt_k, _ := query.fact_key(h, .Comment)
	defer query.release(h, cmt_k)
	cp_cmt, _ := query.make_array(h, 5)
	defer query.release(h, cp_cmt)
	for st_v in ([]query.Value{query.text_borrowed("r"), query.text_borrowed("e"), query.int_value(1), query.text_borrowed("c"), query.retain(cmt_k)}) {
		_ = query.append_owned(h, &cp_cmt, st_v)
	}
	note_v, _ := query.text_value(h, "n")
	updated1, u1s := query.set_path(h, query.retain(updated), cp_cmt, note_v)
	testing.expect_value(t, u1s, query.Status.Ok)
	defer query.release(h, updated1)
	e1_v, _ := query.get_path(h, updated1, cpath)
	defer query.release(h, e1_v)
	testing.expect_value(t, e1_v.kind, query.Kind.Overlay)
	p0, _ := query.make_array(h, 4)
	defer query.release(h, p0)
	for st_v in ([]query.Value{query.text_borrowed("r"), query.text_borrowed("e"), query.int_value(0), query.retain(attr_k)}) {
		_ = query.append_owned(h, &p0, st_v)
	}
	updated2, u2s := query.set_path(h, query.retain(updated1), p0, query.retain(e1_v))
	testing.expect_value(t, u2s, query.Status.Ok)
	defer query.release(h, updated2)
	got_id0, g0s := query.get_path(h, updated2, p0)
	testing.expect_value(t, g0s, query.Status.Ok)
	defer query.release(h, got_id0)
	testing.expect_value(t, as_json(h, got_id0), `"b"`)
}

@(test)
overlay_preserves_unsigned_tag_number_when_adding_other_fact :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// `#42` parses as `spell.Number{kind = .Uint, bits = 42}`. Adding a comment on `"a"` copies base facts into the overlay;
	// `copy_base_node_facts` must preserve the `.Tag_Number` fact instead of dropping `.Uint` tag numbers.
	doc, err := build_text(`{"a": #42 1}`, &MOCK_BINARY, allocator = h.allocator)
	testing.expect(t, err == nil)
	root, _, st := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, root)

	a, as := query.member(h, root, "a")
	testing.expect_value(t, as, query.Status.Ok)
	note, ns := query.text_value(h, "hello")
	testing.expect_value(t, ns, query.Status.Ok)
	updated, ws := query.fact_write_any(h, a, .Comment, "", false, note)
	testing.expect_value(t, ws, query.Status.Ok)
	defer query.release(h, updated)

	tag, ts := query.fact_read(h, updated, .Tag)
	testing.expect_value(t, ts, query.Status.Ok)
	defer query.release(h, tag)
	n, ok := query.as_i64(tag)
	testing.expect(t, ok)
	testing.expect_value(t, n, i64(42))
}

@(test)
overlay_b106_regression_fixes :: proc(t: ^testing.T) {
	util.deadline(t)
	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	// B106-1: OOM in fact_write on shared overlay (rc == 2) must not double-free parent ref.
	{
		root, _ := overlay_of(t, h, `{"a": 1}`)
		parent := query.retain(root)
		h.limit = h.used + 1
		_, fs := query.fact_write_any(h, root, .Comment, "", false, query.text_borrowed("x"))
		h.limit = 0
		testing.expect_value(t, fs, query.Status.Error)
		query.clear_error(h)
		testing.expect_value(t, as_json(h, parent), `{"a":1}`)
		query.release(h, parent)
	}

	// B106-3 / B106-5 / B106-6: grouped markup built, collapse NO_HANDLE, and insert-before-base array replace.
	{
		root, ov := overlay_of(t, h, `{"x": 1}`, &MOCK_MARKUP)
		_, _ = edit.insert_member(ov, ov.root, 0, "x", edit.val_int(9))
		arr_v := read_text(t, h, `[10, 20]`)
		kx, _ := query.text_value(h, "x")
		defer query.release(h, kx)
		r1, s1 := query.set_one(h, root, kx, arr_v)
		testing.expect_value(t, s1, query.Status.Ok)
		bv, bs := query.built(h, r1)
		testing.expect_value(t, bs, query.Status.Ok)
		testing.expect_value(t, as_json(h, bv), `{"x":[10,20]}`)
		query.release(h, bv)
		// Insert 2 siblings with no base and collapse to scalar (target_h == NO_HANDLE).
		_, _ = edit.insert_member(ov, ov.root, -1, "y", edit.val_int(1))
		_, _ = edit.insert_member(ov, ov.root, -1, "y", edit.val_int(2))
		ky, _ := query.text_value(h, "y")
		defer query.release(h, ky)
		r2, s2 := query.set_one(h, r1, ky, query.int_value(7))
		testing.expect_value(t, s2, query.Status.Ok)
		defer query.release(h, r2)
		testing.expect_value(t, as_json(h, r2), `{"x":[10,20],"y":7}`)
	}

	// B106-4 & B106-7: escaped Base_Ref with fact decodes; clean same-base overwrite clears stale fact override.
	{
		root, _ := overlay_of(t, h, `{"a": "hi\nthere", "b": "x"}`)
		defer query.release(h, root)
		av, _ := query.member(h, root, "a")
		kb, _ := query.text_value(h, "b")
		defer query.release(h, kb)
		r1, _ := query.set_one(h, query.retain(root), kb, av)
		defer query.release(h, r1)
		pb, _ := query.make_array(h, 2)
		defer query.release(h, pb)
		ck, _ := query.fact_key(h, .Comment)
		_ = query.append_owned(h, &pb, query.text_borrowed("b"))
		_ = query.append_owned(h, &pb, ck)
		r2, s2 := query.set_path(h, query.retain(r1), pb, query.text_borrowed("note"))
		testing.expect_value(t, s2, query.Status.Ok)
		defer query.release(h, r2)
		bv, _ := query.member(h, r2, "b")
		testing.expect_value(t, query.text_of(bv), "hi\nthere")
		query.release(h, bv)
		// Overwrite `.b` with clean base `.a` (no facts) -> stale `"note"` must be cleared.
		a_clean, _ := query.member(h, root, "a")
		r3, s3 := query.set_one(h, query.retain(r2), kb, a_clean)
		testing.expect_value(t, s3, query.Status.Ok)
		defer query.release(h, r3)
		b_after, _ := query.member(h, r3, "b")
		defer query.release(h, b_after)
		testing.expect_value(t, fact_json(t, h, b_after, .Comment), "null")
	}

	// B106-8: Preserve_Float keeps >64-bit Ancestor integer from a second YAML doc exact.
	{
		yd1, ye1 := yaml.build(transmute([]u8)string("n: 1\n"), .Yaml_1_2, {}, h.allocator)
		yd2, ye2 := yaml.build(transmute([]u8)string("n: 123456789012345678901234567890\n"), .Yaml_1_2, {}, h.allocator)
		testing.expect(t, ye1 == nil && ye2 == nil)
		root1, _, s1 := query.overlay_from_doc(h, yd1, doc_owned = true)
		root2, _, s2 := query.overlay_from_doc(h, yd2, doc_owned = true)
		testing.expect(t, s1 == .Ok && s2 == .Ok)
		defer query.release(h, root2)
		big_n, _ := query.member(h, root2, "n")
		kn, _ := query.text_value(h, "n")
		defer query.release(h, kn)
		out, os := query.set_one(h, root1, kn, big_n)
		testing.expect_value(t, os, query.Status.Ok)
		defer query.release(h, out)
		testing.expect_value(t, as_json(h, out), `{"n":123456789012345678901234567890}`)
	}
}

@(test)
overlay_preserves_negative_zero_without_coercing_to_int :: proc(t: ^testing.T) {
	util.deadline(t)
	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	neg_zero := transmute(f64)u64(0x8000_0000_0000_0000)
	root, ov := overlay_of(t, h, `{"e":1,"z":1}`)

	// 1. Direct overlay mutation with `-0.0` keeps `.Float` with sign bit set; `+0.0` still stores `.Int(0)`.
	pe := make_path(h, "e")
	defer query.release(h, pe)
	r1, s1 := query.set_path(h, root, pe, query.double_value(neg_zero))
	testing.expect_value(t, s1, query.Status.Ok)

	pz := make_path(h, "z")
	defer query.release(h, pz)
	r2, s2 := query.set_path(h, r1, pz, query.double_value(0.0))
	testing.expect_value(t, s2, query.Status.Ok)

	// 2. Nested array element `[-0.0]` also preserves negative zero.
	arr, as := query.make_array(h, 1)
	testing.expect_value(t, as, query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &arr, query.double_value(neg_zero)), query.Status.Ok)
	pq := make_path(h, "q")
	defer query.release(h, pq)
	r3, s3 := query.set_path(h, r2, pq, arr)
	testing.expect_value(t, s3, query.Status.Ok)
	defer query.release(h, r3)

	// Verify overlay nodes store `.Float(-0.0)` for `e` and `q[0]`, and `.Int(0)` for `z`.
	eh, _, e_found := edit.lookup_member(ov, ov.root, "e")
	testing.expect(t, e_found)
	en, eok := edit.get_node(ov, eh)
	testing.expect(t, eok && en.state == .Replaced && en.val.kind == .Float)
	testing.expect_value(t, transmute(u64)en.val.f, u64(0x8000_0000_0000_0000))

	zh, _, z_found := edit.lookup_member(ov, ov.root, "z")
	testing.expect(t, z_found)
	zn, zok := edit.get_node(ov, zh)
	testing.expect(t, zok && zn.state == .Replaced && zn.val.kind == .Int && zn.val.i == 0)

	qh, _, q_found := edit.lookup_member(ov, ov.root, "q")
	testing.expect(t, q_found)
	q0h, _, q0_found := edit.lookup_element(ov, qh, 0)
	testing.expect(t, q0_found)
	q0n, q0ok := edit.get_node(ov, q0h)
	testing.expect(t, q0ok && q0n.state == .Replaced && q0n.val.kind == .Float)
	testing.expect_value(t, transmute(u64)q0n.val.f, u64(0x8000_0000_0000_0000))

	// `as_i64` still accepts `-0.0` as integral 0 for numeric queries.
	ev, evs := query.member(h, r3, "e")
	testing.expect_value(t, evs, query.Status.Ok)
	defer query.release(h, ev)
	ei, eiok := query.as_i64(ev)
	testing.expect(t, eiok && ei == 0)
	testing.expect_value(t, transmute(u64)query.as_f64(ev), u64(0x8000_0000_0000_0000))

	// 3. Reconciling a `.Node` holding `-0.0` (e.g. RFC 6902 patch) also preserves `-0.0`.
	doc2, err2 := build_text(`{"e":1}`, allocator = runtime.heap_allocator())
	testing.expect(t, err2 == nil)
	root2, ov2, st2 := query.overlay_from_doc(h, doc2, doc_owned = true)
	testing.expect_value(t, st2, query.Status.Ok)
	defer query.release(h, root2)
	want_doc, werr := build_text(`{"e":-0.0}`, allocator = runtime.heap_allocator())
	testing.expect(t, werr == nil)
	want_v, ws := query.document_value(h, want_doc, owned = true)
	testing.expect_value(t, ws, query.Status.Ok)
	defer query.release(h, want_v)
	testing.expect_value(t, query.reconcile_overlay(h, ov2, want_v), edit.Error(nil))
	eh2, _, ef2 := edit.lookup_member(ov2, ov2.root, "e")
	testing.expect(t, ef2)
	en2, eok2 := edit.get_node(ov2, eh2)
	testing.expect(t, eok2 && en2.state == .Replaced && en2.val.kind == .Float)
	testing.expect_value(t, transmute(u64)en2.val.f, u64(0x8000_0000_0000_0000))
}

@(test)
grouped_overlay_non_fact_multi_match_edits_linear :: proc(t: ^testing.T) {
	util.deadline(t)
	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	// Build a 2,000-element grouped markup document `{"ul":{"li":"0", "li":"1", ...}}`.
	N :: 2000
	sb := make([dynamic]u8, 0, N * 16, h.allocator)
	defer delete(sb)
	append(&sb, `{"ul":{`)
	for i in 0 ..< N {
		if i > 0 { append(&sb, ',') }
		append(&sb, `"li":"v"`)
	}
	append(&sb, `}}`)

	root, _ := overlay_of(t, h, string(sb[:]), &MOCK_MARKUP)
	defer {
		query.release(h, root)
	}

	// Branch B: 2,000 non-fact multi-match value edits `ul.li[i] = "updated"`.
	for i in 0 ..< N {
		p, ps := query.make_array(h, 3)
		testing.expect_value(t, ps, query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &p, query.text_borrowed("ul")), query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &p, query.text_borrowed("li")), query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &p, query.int_value(i64(i))), query.Status.Ok)
		next, ns := query.set_path(h, root, p, query.text_borrowed("updated"))
		query.release(h, p)
		testing.expect_value(t, ns, query.Status.Ok)
		root = next
	}

	// Verify first, middle, and last elements.
	ul_v, uls := query.member(h, root, "ul")
	testing.expect_value(t, uls, query.Status.Ok)
	defer query.release(h, ul_v)
	lis_v, liss := query.member(h, ul_v, "li")
	testing.expect_value(t, liss, query.Status.Ok)
	defer query.release(h, lis_v)
	for idx in ([3]int{0, N / 2, N - 1}) {
		ev, es := query.element(h, lis_v, idx)
		testing.expect_value(t, es, query.Status.Ok)
		defer query.release(h, ev)
		testing.expect_value(t, query.text_of(ev), "updated")
	}

	// Branch C: 2,000 direct new-child insertions `ul.li[i].badge = "new"` on grouped object elements.
	sb2 := make([dynamic]u8, 0, N * 16, h.allocator)
	defer delete(sb2)
	append(&sb2, `{"ul":{`)
	for i in 0 ..< N {
		if i > 0 { append(&sb2, ',') }
		append(&sb2, `"li":{}`)
	}
	append(&sb2, `}}`)
	root2, _ := overlay_of(t, h, string(sb2[:]), &MOCK_MARKUP)
	defer query.release(h, root2)
	for i in 0 ..< N {
		p, ps := query.make_array(h, 4)
		testing.expect_value(t, ps, query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &p, query.text_borrowed("ul")), query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &p, query.text_borrowed("li")), query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &p, query.int_value(i64(i))), query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &p, query.text_borrowed("badge")), query.Status.Ok)
		next, ns := query.set_path(h, root2, p, query.text_borrowed("new"))
		query.release(h, p)
		root2 = next
		testing.expect_value(t, ns, query.Status.Ok)
		if ns != .Ok { return }
	}

	ul2, ul2s := query.member(h, root2, "ul")
	testing.expect_value(t, ul2s, query.Status.Ok)
	defer query.release(h, ul2)
	lis2, lis2s := query.member(h, ul2, "li")
	testing.expect_value(t, lis2s, query.Status.Ok)
	defer query.release(h, lis2)
	for idx in ([3]int{0, N / 2, N - 1}) {
		ev, es := query.element(h, lis2, idx)
		testing.expect_value(t, es, query.Status.Ok)
		defer query.release(h, ev)
		bv, bs := query.member(h, ev, "badge")
		testing.expect_value(t, bs, query.Status.Ok)
		defer query.release(h, bv)
		testing.expect_value(t, query.text_of(bv), "new")
	}
}

@(test)
overlay_as_exact_i64_preserves_wide_integers :: proc(t: ^testing.T) {
	util.deadline(t)
	th: Test_Heap
	heap_start(&th)
	defer heap_done(t, &th)
	h := &th.h

	root, ov := overlay_of(t, h, `{"base_wide":9007199254740993,"base_flt":1.0,"rep_i":0,"rep_u":0,"rep_txt":0,"rep_f":0,"rep_bigu":0}`)
	defer query.release(h, root)

	rh, rerr := edit.ensure_root(ov)
	testing.expect_value(t, rerr, nil)
	_, _ = edit.set_member(ov, rh, "rep_i", {kind = .Int, i = 9007199254740995})
	_, _ = edit.set_member(ov, rh, "rep_u", {kind = .Uint, u = 9007199254740997})
	_, _ = edit.set_member(ov, rh, "rep_txt", {kind = .Number_Text, text = "9007199254740999"})
	_, _ = edit.set_member(ov, rh, "rep_f", {kind = .Float, f = 2.0})
	_, _ = edit.set_member(ov, rh, "rep_bigu", {kind = .Uint, u = u64(max(i64)) + 5})

	check_exact :: proc(t: ^testing.T, h: ^query.Heap, root: query.Value, k: string, want_ok: bool, want_val: i64 = 0) {
		v, st := query.member(h, root, k)
		testing.expect_value(t, st, query.Status.Ok)
		defer query.release(h, v)
		got, ok := query.as_exact_i64(v)
		testing.expectf(t, ok == want_ok, "as_exact_i64(%s) ok=%v, want %v", k, ok, want_ok)
		if want_ok {
			testing.expectf(t, got == want_val, "as_exact_i64(%s) got %d, want %d", k, got, want_val)
		}
	}

	check_exact(t, h, root, "base_wide", true, 9007199254740993)
	check_exact(t, h, root, "base_flt", false)
	check_exact(t, h, root, "rep_i", true, 9007199254740995)
	check_exact(t, h, root, "rep_u", true, 9007199254740997)
	check_exact(t, h, root, "rep_txt", true, 9007199254740999)
	check_exact(t, h, root, "rep_f", false)
	check_exact(t, h, root, "rep_bigu", false)
}
