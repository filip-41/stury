package query_test

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

@(test)
detach_borrowed_handles_deep_nesting_iteratively :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	h.depth = 20000

	// Build a temporary unowned document and nest its root 15,000 levels deep in built arrays.
	doc, err := build_text(`"borrowed-leaf"`, allocator = context.allocator)
	testing.expect(t, err == nil)
	leaf, ls := query.document_value(h, doc, owned = false)
	testing.expect_value(t, ls, query.Status.Ok)

	cur := leaf
	DEPTH :: 15000
	for _ in 0 ..< DEPTH {
		arr, as := query.make_array(h, 1)
		testing.expect_value(t, as, query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &arr, cur), query.Status.Ok)
		cur = arr
	}

	detached, ds := query.detach_borrowed(h, cur)
	testing.expect_value(t, ds, query.Status.Ok)
	query.release(h, cur)

	// Destroy the backing tape.Document; `detached` must remain completely valid and self-contained.
	tape.destroy_document(&doc)

	walk := query.retain(detached)
	for _ in 0 ..< DEPTH {
		next, es := query.element(h, walk, 0)
		testing.expect_value(t, es, query.Status.Ok)
		query.release(h, walk)
		walk = next
	}
	testing.expect_value(t, query.text_of(walk), "borrowed-leaf")
	query.release(h, walk)
	query.release(h, detached)
}

@(test)
hash_index_freeze_handles_deep_keys_and_oom :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	h.depth = 15000

	// Build a deep nested array key and verify `hash_index_freeze` works iteratively (zero native recursion).
	key, ks := query.text_value(h, "deep-key")
	testing.expect_value(t, ks, query.Status.Ok)
	DEPTH :: 10000
	for _ in 0 ..< DEPTH {
		arr, as := query.make_array(h, 1)
		testing.expect_value(t, as, query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &arr, key), query.Status.Ok)
		key = arr
	}
	defer query.release(h, key)

	idx: query.Hash_Index
	query.hash_index_init(&idx, h)
	defer query.hash_index_destroy(&idx)
	testing.expect_value(t, query.hash_index_add_ordinal(&idx, key, query.int_value(7), 42), query.Status.Ok)
	testing.expect_value(t, query.hash_index_freeze(&idx, drop_packed_rows = true), query.Status.Ok)

	probe_h: query.Heap
	query.heap_init(&probe_h, h.allocator, depth = 15000)
	defer {
		testing.expect_value(t, query.heap_live(&probe_h), u64(0))
		query.heap_destroy(&probe_h)
	}
	hits, hs := query.hash_index_lookup_indices(&idx, &probe_h, key)
	testing.expect_value(t, hs, query.Status.Ok)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0], u32(42))

	// Sweep OOM during `hash_index_freeze` with nested object/array keys; must never leak or double-free.
	run_freeze :: proc(data: rawptr, alloc: runtime.Allocator) {
		leaked := (^int)(data)
		fh: query.Heap
		query.heap_init(&fh, alloc)
		defer query.heap_destroy(&fh)

		doc, err := build_text(`{"a":[1,"two",{"b":"three"}]}`, allocator = alloc)
		if err != nil {
			return
		}
		kobj, kst := query.document_value(&fh, doc, true)
		if kst != .Ok {
			tape.destroy_document(&doc)
			query.clear_error(&fh)
			return
		}
		defer query.release(&fh, kobj)

		fidx: query.Hash_Index
		query.hash_index_init(&fidx, &fh)
		if query.hash_index_add(&fidx, kobj, query.int_value(1)) == .Ok {
			_ = query.hash_index_freeze(&fidx, drop_packed_rows = true)
		}
		query.hash_index_destroy(&fidx)
		query.clear_error(&fh)
		query.release(&fh, kobj)
		kobj = query.ABSENT
		leaked^ += int(query.heap_live(&fh))
	}
	leaked: int
	sweep := util.sweep_failures(run_freeze, &leaked)
	testing.expect(t, sweep.runs > 5)
	testing.expect_value(t, sweep.bad, 0)
	testing.expect_value(t, leaked, 0)
}

@(test)
embed_brief_preserves_valid_utf8_at_truncation_boundary :: proc(t: ^testing.T) {
	util.deadline(t)
	cases := [?]string{
		// 2-byte UTF-8 ('é' = C3 A9) straddling byte 57.
		strings.concatenate({strings.repeat("a", 56, context.temp_allocator), "ééé"}, context.temp_allocator),
		// 3-byte UTF-8 ('中' = E4 B8 AD) straddling byte 57.
		strings.concatenate({strings.repeat("a", 55, context.temp_allocator), "中文测试"}, context.temp_allocator),
		// 4-byte UTF-8 ('😀' = F0 9F 98 80) straddling byte 57.
		strings.concatenate({strings.repeat("a", 54, context.temp_allocator), "😀😀😀"}, context.temp_allocator),
	}
	for s in cases {
		brief, err := query.embed_brief(s, context.allocator)
		testing.expect(t, err == nil)
		defer delete(brief)
		testing.expectf(t, len(brief) <= 60, "brief too long: %d", len(brief))
		testing.expectf(t, strings.has_suffix(brief, "..."), "expected ellipsis: %q", brief)
		testing.expectf(t, kernel.utf8_valid(transmute([]u8)brief), "invalid UTF-8 in brief: %x", transmute([]u8)brief)
	}
}

@(test)
encode_and_fact_errors_honor_heap_memory_limit :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Tight memory limit: temporary scratch in decode_base, decode_hex, text_lossy, fail_unknown_fact must fail cleanly.
	h.limit = 32
	defer { h.limit = 0 }

	big_b64 := strings.repeat("AAAA", 64, context.temp_allocator)
	_, _, s1 := query.decode_base(h, big_b64, .Base64)
	testing.expect_value(t, s1, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	big_hex := strings.repeat("41", 128, context.temp_allocator)
	_, _, s2 := query.decode_hex(h, big_hex)
	testing.expect_value(t, s2, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	bad_utf8 := make([]u8, 64, context.temp_allocator)
	for i in 0 ..< len(bad_utf8) {
		bad_utf8[i] = 0xFF
	}
	_, s3 := query.text_lossy(h, bad_utf8)
	testing.expect_value(t, s3, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	s4 := query.fail_unknown_fact(h, strings.repeat("x", 64, context.temp_allocator))
	testing.expect_value(t, s4, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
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
	updated, ws := query.fact_write(h, a, .Comment, "", false, note)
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
fact_write_comment_propagates_oom_as_memory_error :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	doc, err := build_text(`{"a": 1}`, allocator = h.allocator)
	testing.expect(t, err == nil)
	root, _, st := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, root)

	// Comment array with an escaped string that must allocate when decoded by `valid_comment_value`.
	long_escaped := strings.concatenate({`["`, strings.repeat(`\n`, 64, context.temp_allocator), `"]`}, context.temp_allocator)
	comments := read_text(t, h, long_escaped)
	defer query.release(h, comments)

	a, as := query.member(h, root, "a")
	testing.expect_value(t, as, query.Status.Ok)

	// Cap heap memory right at current usage so decoding inside `valid_comment_value` hits `.Memory`.
	h.limit = h.used + 8
	defer { h.limit = 0 }
	_, ws := query.fact_write(h, a, .Comment, "", false, query.retain(comments))
	testing.expect_value(t, ws, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
}
