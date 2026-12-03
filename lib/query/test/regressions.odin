package query_test

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:test/util"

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
node_integer_arithmetic_stays_an_integer_until_it_overflows :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	a := read_text(t, h, "300")
	defer query.release(h, a)
	b := read_text(t, h, "4000000000")
	defer query.release(h, b)
	before := x.track.total_allocation_count
	for op in ([]proc(h: ^query.Heap, a, b: query.Value) -> (query.Value, query.Status){query.num_add, query.num_sub, query.num_mul}) {
		v, s := op(h, a, b)
		testing.expect_value(t, s, query.Status.Ok)
		testing.expect_value(t, v.kind, query.Kind.Int)
	}
	neg, ns := query.num_neg(h, a)
	testing.expect_value(t, ns, query.Status.Ok)
	testing.expect_value(t, neg.i, -300)
	testing.expect_value(t, x.track.total_allocation_count, before)

	huge := read_text(t, h, "9000000000000000000")
	defer query.release(h, huge)
	over, os := query.num_mul(h, huge, huge)
	testing.expect_value(t, os, query.Status.Ok)
	defer query.release(h, over)
	testing.expect_value(t, over.kind, query.Kind.Big)
}

@(private)
refusing_allocator :: proc(_: rawptr, _: mem.Allocator_Mode, _: int, _: int, _: rawptr, _: int, _: runtime.Source_Code_Location = #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
a_wide_node_compare_reports_memory_when_the_heap_refuses :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	node := read_text(t, h, "100000000000000000001")
	defer query.release(h, node)
	base := read_text(t, h, "100000000000000000000")
	defer query.release(h, base)
	big, s := query.num_add(h, base, query.int_value(0))
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, big)
	full: query.Heap
	query.heap_init(&full, mem.Allocator{procedure = refusing_allocator})
	_, cs := query.compare(&full, node, big)
	testing.expect_value(t, cs, query.Status.Error)
	testing.expect_value(t, full.err.kind, query.Error_Kind.Memory)
	query.clear_error(&full)
	_, es := query.equal(&full, node, big)
	testing.expect_value(t, es, query.Status.Error)
	testing.expect_value(t, full.err.kind, query.Error_Kind.Memory)
	query.clear_error(&full)
}

@(test)
a_long_binary_number_reads_without_the_context_allocator :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	text := strings.concatenate({"1", strings.repeat("0", 599, context.temp_allocator)}, context.temp_allocator)
	v := read_text(t, h, text, &MOCK_BINARY)
	defer query.release(h, v)
	context.allocator = mem.Allocator{procedure = refusing_allocator}
	testing.expect_value(t, query.as_f64(v), math.inf_f64(1))
	testing.expect(t, query.is_integer(v))
}

@(test)
exact_big_int_compare_hash_and_divide :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// .Node integers past i64 compare and hash distinctly and match .Big.
	a_node := read_text(t, h, "100000000000000000000")
	defer query.release(h, a_node)
	b_node := read_text(t, h, "100000000000000000001")
	defer query.release(h, b_node)
	testing.expect(t, query.compare_numbers(h, a_node, b_node) < 0)
	testing.expect(t, !query.numbers_equal(h, a_node, b_node))

	a_big, sa := query.num_add(h, a_node, query.int_value(0))
	testing.expect_value(t, sa, query.Status.Ok)
	defer query.release(h, a_big)
	testing.expect(t, query.numbers_equal(h, a_node, a_big))
	ha, hsa := query.hash(h, a_node)
	hb, hsb := query.hash(h, a_big)
	testing.expect_value(t, hsa, query.Status.Ok)
	testing.expect_value(t, hsb, query.Status.Ok)
	testing.expect_value(t, ha, hb)

	// Exact integer Big(2^64) == Double(2^64) MUST have identical hashes.
	two64_node := read_text(t, h, "18446744073709551616")
	defer query.release(h, two64_node)
	two64_big, s64 := query.num_add(h, two64_node, query.int_value(0))
	testing.expect_value(t, s64, query.Status.Ok)
	defer query.release(h, two64_big)
	two64_dbl := query.double_value(18446744073709551616.0)
	testing.expect(t, query.numbers_equal(h, two64_big, two64_dbl))
	h_big, _ := query.hash(h, two64_big)
	h_dbl, _ := query.hash(h, two64_dbl)
	h_nod, _ := query.hash(h, two64_node)
	testing.expect_value(t, h_big, h_dbl)
	testing.expect_value(t, h_big, h_nod)

	// +/-Inf vs +/-10^310.
	huge_zeros := strings.repeat("0", 310, context.temp_allocator)
	huge_str := strings.concatenate({"1", huge_zeros}, context.temp_allocator)
	huge_node := read_text(t, h, huge_str)
	defer query.release(h, huge_node)
	huge_big, sh := query.num_add(h, huge_node, query.int_value(0))
	testing.expect_value(t, sh, query.Status.Ok)
	defer query.release(h, huge_big)
	pos_inf := query.double_value(math.inf_f64(1))
	neg_inf := query.double_value(math.inf_f64(-1))
	testing.expect(t, query.compare_numbers(h, pos_inf, huge_big) > 0)
	testing.expect(t, query.compare_numbers(h, huge_big, pos_inf) < 0)
	testing.expect(t, query.compare_numbers(h, neg_inf, huge_big) < 0)
	testing.expect(t, query.compare_numbers(h, pos_inf, huge_node) > 0)

	// Big division when both operands exceed f64 max (10^400 / 10^399 == 10.0, not NaN).
	d400_str := strings.concatenate({"1", strings.repeat("0", 400, context.temp_allocator)}, context.temp_allocator)
	d399_str := strings.concatenate({"1", strings.repeat("0", 399, context.temp_allocator)}, context.temp_allocator)
	d400_node := read_text(t, h, d400_str)
	defer query.release(h, d400_node)
	d399_node := read_text(t, h, d399_str)
	defer query.release(h, d399_node)
	q, sq := query.num_div(h, d400_node, d399_node)
	testing.expect_value(t, sq, query.Status.Ok)
	defer query.release(h, q)
	testing.expect(t, !math.is_nan(query.as_f64(q)))
	testing.expect(t, abs(query.as_f64(q) - 10.0) < 1e-12)
}

@(test)
pivot_non_string_key_error_has_no_uaf_or_leak :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	rows := read_text(t, h, `[{"id":1,"k":123,"v":10}]`)
	defer query.release(h, rows)
	id_cols := read_text(t, h, `["id"]`)
	defer query.release(h, id_cols)
	_, s := query.pivot(h, rows, id_cols, query.text_borrowed("k"), query.text_borrowed("v"))
	testing.expect_value(t, s, query.Status.Error)
	e := query.take_error(h)
	testing.expect_value(t, e.kind, query.Error_Kind.Types)
	query.destroy_error(h, &e)
}

@(test)
rfc3339_tiny_negative_and_urid_lossy_and_cidr_v4mapped :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// -1e-70 | torfc3339 must not overflow buffer or emit ':'.
	ts, ts_s := query.rfc3339_text(h, query.double_value(-1e-70))
	testing.expect_value(t, ts_s, query.Status.Ok)
	defer query.release(h, ts)
	ts_str := query.text_of(ts)
	testing.expect(t, len(ts_str) > 20)
	testing.expect(t, ts_str[:20] == "1969-12-31T23:59:59.")
	for c in transmute([]u8)ts_str[20:len(ts_str) - 1] {
		testing.expect(t, c >= '0' && c <= '9')
	}

	// Non-number rejected cleanly before as_f64.
	_, bad_ts := query.rfc3339_text(h, query.text_borrowed("nope"))
	testing.expect_value(t, bad_ts, query.Status.Error)
	query.clear_error(h)

	// @urid turns invalid UTF-8 bytes into U+FFFD.
	dec, ok, ds := query.percent_decode(h, "%ff", false)
	testing.expect_value(t, ds, query.Status.Ok)
	testing.expect(t, ok)
	defer query.release(h, dec)
	testing.expect_value(t, query.text_of(dec), "\uFFFD")

	// ip_in_cidr with leading :: + 5 groups + dotted IPv4 tail.
	in_net, cs := query.ip_in_cidr(h, query.text_borrowed("::1:2:3:4:5:1.2.3.4"), query.text_borrowed("::1:2:3:4:5:1.2.3.4/128"))
	testing.expect_value(t, cs, query.Status.Ok)
	testing.expect(t, in_net)
}

@(test)
pure_odin_digests_and_hmac_vectors :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	check_digest :: proc(t: ^testing.T, h: ^query.Heap, input: string, kind: query.Digest, want: string) {
		v, s := query.digest_hex(h, input, kind)
		testing.expect_value(t, s, query.Status.Ok)
		defer query.release(h, v)
		testing.expect_value(t, query.text_of(v), want)
	}
	check_digest(t, h, "abc", .Sha512, "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")

	// RFC 4231 test case 2 (key = "Jefe", data = "what do ya want for nothing?")
	hm512, s512 := query.hmac_hex(h, "what do ya want for nothing?", "Jefe", .Sha512)
	testing.expect_value(t, s512, query.Status.Ok)
	defer query.release(h, hm512)
	testing.expect_value(t, query.text_of(hm512), "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea2505549758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737")

	// Key longer than block size (131 bytes of 0xaa) — RFC 4231 test case 6.
	long_key_bytes: [131]u8
	for &b in long_key_bytes {
		b = 0xaa
	}
	hm256_long, s256l := query.hmac_hex(h, "Test Using Larger Than Block-Size Key - Hash Key First", string(long_key_bytes[:]), .Sha256)
	testing.expect_value(t, s256l, query.Status.Ok)
	defer query.release(h, hm256_long)
	testing.expect_value(t, query.text_of(hm256_long), "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")

	for kind in ([]query.Digest{.Md5, .Sha1}) {
		_, refused := query.hmac_hex(h, "data", "key", kind)
		testing.expect_value(t, refused, query.Status.Error)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Types)
		query.clear_error(h)
	}
}

@(test)
radix_sort_array_without_and_batch_delete :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Multi-byte signed integer radix sort (n >= 64) including min(i64) and max(i64), ascending and descending.
	vals := make([]query.Value, 128)
	defer delete(vals)
	for i in 0 ..< 128 {
		switch i {
		case 0:
			vals[i] = query.int_value(max(i64))
		case 1:
			vals[i] = query.int_value(min(i64))
		case 2:
			vals[i] = query.int_value(-1)
		case 3:
			vals[i] = query.int_value(0)
		case:
			vals[i] = query.int_value(i64((i * 7919) % 100000 - 50000))
		}
	}
	testing.expect_value(t, query.sort_values(h, vals), query.Status.Ok)
	for i in 1 ..< len(vals) {
		testing.expect(t, vals[i - 1].i <= vals[i].i)
	}
	testing.expect_value(t, query.sort_values(h, vals, descending = true), query.Status.Ok)
	for i in 1 ..< len(vals) {
		testing.expect(t, vals[i - 1].i >= vals[i].i)
	}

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
binary_negative_ints_and_bignum_query_and_json :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	root := read_text(t, h, `[-17, -24, -49, 18446744073709551616, 18446744073709551617]`, &MOCK_BINARY)
	defer query.release(h, root)

	out := make([dynamic]u8, h.allocator)
	defer delete(out)
	testing.expect_value(t, query.write_json(h, &out, root), query.Status.Ok)
	testing.expect_value(t, string(out[:]), "[-17,-24,-49,18446744073709551616,18446744073709551617]")

	for idx in 3 ..= 4 {
		big_elem, es := query.element(h, root, idx)
		testing.expect_value(t, es, query.Status.Ok)
		defer query.release(h, big_elem)
		testing.expect(t, query.is_integer(big_elem))
		testing.expect(t, abs(query.as_f64(big_elem) - 18446744073709551616.0) == 0)
		num, ns := query.number_of(h, big_elem)
		testing.expect_value(t, ns, query.Status.Ok)
		defer query.release(h, num)
		testing.expect_value(t, num.kind, query.Kind.Big)
	}
}

@(test)
grouped_propagates_partial_flag :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	src := `{"root": {"x": {"a": null}, "x": {"b": null}}}`
	doc, err := build_text(src, &MOCK_MARKUP, allocator = h.allocator)
	testing.expectf(t, err == nil, "build failed: %v", err)
	part, perr := tape.partial_block(0, 0, 0, 0, 0, .Group, h.allocator)
	testing.expect(t, perr == nil)
	doc.partial = part
	// Mark the second `x` object as partial while keeping the first complete.
	second := u64(strings.last_index(src, "{"))
	marked := 0
	for &n in doc.nodes {
		if n.kind == .Object && n.lo == second {
			n.spelling |= tape.CONTAINER_PARTIAL
			marked += 1
		}
	}
	testing.expect_value(t, marked, 1)
	root, rs := query.document_value(h, doc, true)
	testing.expect_value(t, rs, query.Status.Ok)
	defer query.release(h, root)

	el, es := query.member(h, root, "root")
	testing.expect_value(t, es, query.Status.Ok)
	defer query.release(h, el)
	built_el, bs := query.built(h, el)
	testing.expect_value(t, bs, query.Status.Ok)
	defer query.release(h, built_el)
	testing.expect(t, query.value_has_partial(built_el))
}

@(test)
hash_of_arrays_nested_past_the_depth_limit_is_a_depth_error :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	h.depth = 20
	deep := query.int_value(1)
	for _ in 0 ..< 100 {
		a, s := query.make_array(h, 1)
		testing.expect_value(t, s, query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &a, deep), query.Status.Ok)
		deep = a
	}
	defer query.release(h, deep)
	_, hs := query.hash(h, deep)
	testing.expect_value(t, hs, query.Status.Error)
	e := query.take_error(h)
	testing.expect_value(t, e.kind, query.Error_Kind.Depth)
	query.destroy_error(h, &e)
}

@(test)
sort_by_keys_of_another_length_is_a_range_error :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	items := read_text(t, h, `[3,1,2]`)
	short := read_text(t, h, `[1,2]`)
	long := read_text(t, h, `[1,2,3,4]`)
	defer query.release(h, items)
	defer query.release(h, short)
	defer query.release(h, long)
	for keys in ([?]query.Value{short, long}) {
		_, s := query.sort_by(h, items, keys)
		testing.expect_value(t, s, query.Status.Error)
		e := query.take_error(h)
		testing.expect_value(t, e.kind, query.Error_Kind.Range)
		query.destroy_error(h, &e)
	}
}

// A compare or equal reports only a failure of its own call, not a memory error an earlier call left on the heap.
@(test)
a_compare_after_an_earlier_memory_failure_succeeds :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	_ = query.fail(h, .Memory, .Sort)
	r, s := query.compare(h, query.int_value(1), query.int_value(2))
	testing.expect_value(t, s, query.Status.Ok)
	testing.expect_value(t, r, -1)
	same, es := query.equal(h, query.int_value(1), query.int_value(1))
	testing.expect_value(t, es, query.Status.Ok)
	testing.expect(t, same)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
}

@(test)
compare_write_json_and_pointer_index_budget_and_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	// pointer_index boundary at 2^31.
	idx_max, ok_max := query.pointer_index("2147483647")
	testing.expect(t, ok_max)
	testing.expect_value(t, idx_max, i64(2147483647))
	_, ok_over := query.pointer_index("2147483648")
	testing.expect(t, !ok_over)

	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Build a 12-level nested array so Small_Stack (N=8) in equal and stack in compare / write_json allocate via heap_allocator(h).
	make_nested :: proc(t: ^testing.T, h: ^query.Heap, depth: int) -> query.Value {
		v := query.int_value(1)
		for _ in 0 ..< depth {
			a, s := query.make_array(h, 1)
			testing.expect_value(t, s, query.Status.Ok)
			testing.expect_value(t, query.append_owned(h, &a, v), query.Status.Ok)
			v = a
		}
		return v
	}
	a := make_nested(t, h, 12)
	defer query.release(h, a)
	b := make_nested(t, h, 12)
	defer query.release(h, b)

	// Tight budget forces Small_Stack spill / Compare_Frame stack / Write_Frame stack to fail with .Memory.
	h.limit = h.used + 16
	_, cs := query.compare(h, a, b)
	testing.expect_value(t, cs, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	_, es := query.equal(h, a, b)
	testing.expect_value(t, es, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	buf := make([dynamic]u8, context.allocator)
	defer delete(buf)
	ws := query.write_json(h, &buf, a)
	testing.expect_value(t, ws, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
	h.limit = 0
}

@(test)
radix_number_sort_edge_cases :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// 80 elements (>= RADIX_MIN) mixing null, bools, NaN, -Inf, negative/positive floats, -0.0/0/0.0 ties, exact 2^53, +Inf.
	vals, vs := query.make_array(h, 80)
	testing.expect_value(t, vs, query.Status.Ok)
	defer query.release(h, vals)
	keys, ks := query.make_array(h, 80)
	testing.expect_value(t, ks, query.Status.Ok)
	defer query.release(h, keys)

	nan := query.double_value(math.nan_f64())
	ninf := query.double_value(math.inf_f64(-1))
	pinf := query.double_value(math.inf_f64(1))
	nzero := query.double_value(math.copy_sign(f64(0), -1))
	specials := [?]query.Value{
		pinf, query.int_value(1 << 53), query.double_value(1.5), query.double_value(1.0), query.int_value(1),
		query.double_value(0.0), query.int_value(0), nzero, query.double_value(-1.5), ninf,
		nan, query.TRUE, query.FALSE, query.NULL, nan,
	}
	for i in 0 ..< 80 {
		k := specials[i] if i < len(specials) else query.double_value(f64(50 - i) * 0.25)
		testing.expect_value(t, query.append_owned(h, &vals, query.int_value(i64(i))), query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &keys, k), query.Status.Ok)
	}

	sorted, ss := query.sort_by(h, vals, keys)
	testing.expect_value(t, ss, query.Status.Ok)
	defer query.release(h, sorted)
	items := query.items_of(sorted)
	key_items := query.items_of(keys)
	for i in 1 ..< len(items) {
		a_idx, _ := query.as_i64(items[i - 1])
		b_idx, _ := query.as_i64(items[i])
		c, cs := query.compare(h, key_items[a_idx], key_items[b_idx])
		testing.expect_value(t, cs, query.Status.Ok)
		testing.expect(t, c <= 0)
		if c == 0 {
			testing.expect(t, a_idx < b_idx) // stability preserved
		}
	}

	// runs_by(.Group) verifies ties across -0.0, 0, 0.0 and duplicate NaNs.
	grouped, gs := query.runs_by(h, vals, keys, .Group)
	testing.expect_value(t, gs, query.Status.Ok)
	defer query.release(h, grouped)
	total := 0
	for g in query.items_of(grouped) {
		gitems := query.items_of(g)
		testing.expect(t, len(gitems) > 0)
		total += len(gitems)
		first_idx, _ := query.as_i64(gitems[0])
		for k in 1 ..< len(gitems) {
			idx, _ := query.as_i64(gitems[k])
			c, cs := query.compare(h, key_items[first_idx], key_items[idx])
			testing.expect_value(t, cs, query.Status.Ok)
			testing.expect_value(t, c, 0)
		}
	}
	testing.expect_value(t, total, 80)

	// Descending sort preserves stability and exact reverse order.
	desc_v, dvs := query.built(h, vals)
	testing.expect_value(t, dvs, query.Status.Ok)
	defer query.release(h, desc_v)
	testing.expect_value(t, query.own_array(h, &desc_v, 0), query.Status.Ok)
	desc_k, dks := query.built(h, keys)
	testing.expect_value(t, dks, query.Status.Ok)
	defer query.release(h, desc_k)
	testing.expect_value(t, query.own_array(h, &desc_k, 0), query.Status.Ok)
	testing.expect_value(t, query.sort_values(h, query.items_of(desc_v), query.items_of(desc_k), descending = true), query.Status.Ok)
	di, dk := query.items_of(desc_v), query.items_of(desc_k)
	for i in 1 ..< len(di) {
		c, cs := query.compare(h, dk[i - 1], dk[i])
		testing.expect_value(t, cs, query.Status.Ok)
		testing.expect(t, c >= 0)
		if c == 0 {
			a_idx, _ := query.as_i64(di[i - 1])
			b_idx, _ := query.as_i64(di[i])
			testing.expect(t, a_idx < b_idx)
		}
	}

	// Exact i64 past 2^53 falls back cleanly without losing low-bit precision.
	big_k, bks := query.make_array(h, 70)
	testing.expect_value(t, bks, query.Status.Ok)
	defer query.release(h, big_k)
	base_i := i64(1) << 53
	for i in 0 ..< 70 {
		testing.expect_value(t, query.append_owned(h, &big_k, query.int_value(base_i + i64(69 - i))), query.Status.Ok)
	}
	big_sorted, bss := query.sort_by(h, big_k)
	testing.expect_value(t, bss, query.Status.Ok)
	defer query.release(h, big_sorted)
	for v, i in query.items_of(big_sorted) {
		got, ok := query.as_i64(v)
		testing.expect(t, ok)
		testing.expect_value(t, got, base_i + i64(i))
	}

	// Document nodes holding >u64 big integers (parsed as .Float with no point/exp) must fall back to exact order.
	big_doc_b := strings.builder_make()
	defer strings.builder_destroy(&big_doc_b)
	strings.write_byte(&big_doc_b, '[')
	for i in 0 ..< 70 {
		if i > 0 { strings.write_byte(&big_doc_b, ',') }
		strings.write_string(&big_doc_b, "100000000000000000001" if i % 2 == 0 else "100000000000000000000")
	}
	strings.write_byte(&big_doc_b, ']')
	big_doc := read_text(t, h, strings.to_string(big_doc_b))
	defer query.release(h, big_doc)
	big_uniq, bus := query.runs_by(h, big_doc, query.ABSENT, .First)
	testing.expect_value(t, bus, query.Status.Ok)
	defer query.release(h, big_uniq)
	testing.expect_value(t, as_json(h, big_uniq), `[100000000000000000000,100000000000000000001]`)

	// Tight memory budget fails cleanly with .Memory.
	h.limit = h.used + 16
	_, oom_s := query.sort_by(h, vals, keys)
	testing.expect_value(t, oom_s, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
	h.limit = 0
}

@(test)
write_node_json_direct_edge_cases :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	src := `[{"a":"plain","b":"line\n\"q\"\\b\u007f","u":"caf\u00e9","n":123.45,"t":true,"f":false,"z":null,"e":{},"l":[]},{"k":1,"k":2,"nested":{"x":[1,{"y":"ok"}]}}]`
	doc_v := read_text(t, h, src)
	defer query.release(h, doc_v)
	deep_v, ds := query.built_deep(h, doc_v)
	testing.expect_value(t, ds, query.Status.Ok)
	defer query.release(h, deep_v)

	opts_list := [?]query.Json_Options{
		{},
		{ascii = true},
		{indent = 2},
		{tab = true, ascii = true},
	}
	for opts in opts_list {
		a_buf, b_buf := make([dynamic]u8), make([dynamic]u8)
		defer { delete(a_buf); delete(b_buf) }
		testing.expect_value(t, query.write_json(h, &a_buf, doc_v, opts), query.Status.Ok)
		testing.expect_value(t, query.write_json(h, &b_buf, deep_v, opts), query.Status.Ok)
		testing.expect_value(t, string(a_buf[:]), string(b_buf[:]))
	}

	// Depth limit on flat object's empty container and nested containers matches generic path.
	h.depth = 2
	defer { h.depth = 0 }
	a_deep, b_deep := make([dynamic]u8), make([dynamic]u8)
	defer { delete(a_deep); delete(b_deep) }
	testing.expect_value(t, query.write_json(h, &a_deep, doc_v, {too_deep = "<deep>"}), query.Status.Ok)
	testing.expect_value(t, query.write_json(h, &b_deep, deep_v, {too_deep = "<deep>"}), query.Status.Ok)
	testing.expect_value(t, string(a_deep[:]), string(b_deep[:]))

	err_buf := make([dynamic]u8)
	defer delete(err_buf)
	testing.expect_value(t, query.write_json(h, &err_buf, doc_v), query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Depth)
	query.clear_error(h)
}

@(test)
equal_on_identical_container_with_nan_is_false :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	nan := query.double_value(math.nan_f64())

	// Flat array containing NaN: x == x must be false, while non-NaN x == x stays true.
	arr_nan, s1 := query.make_array(h, 2)
	testing.expect_value(t, s1, query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &arr_nan, query.int_value(1)), query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &arr_nan, nan), query.Status.Ok)
	defer query.release(h, arr_nan)
	eq_arr, es1 := query.equal(h, arr_nan, arr_nan)
	testing.expect(t, es1 == .Ok && !eq_arr)

	arr_ok, s2 := query.make_array(h, 2)
	testing.expect_value(t, s2, query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &arr_ok, query.int_value(1)), query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &arr_ok, query.double_value(2.5)), query.Status.Ok)
	defer query.release(h, arr_ok)
	eq_arr_ok, es2 := query.equal(h, arr_ok, arr_ok)
	testing.expect(t, es2 == .Ok && eq_arr_ok)

	// Flat object containing NaN: x == x must be false.
	obj_nan, s3 := query.make_object(h, 1)
	testing.expect_value(t, s3, query.Status.Ok)
	testing.expect_value(t, query.object_put(h, &obj_nan, query.text_borrowed("a"), nan), query.Status.Ok)
	defer query.release(h, obj_nan)
	eq_obj, es3 := query.equal(h, obj_nan, obj_nan)
	testing.expect(t, es3 == .Ok && !eq_obj)

	// Nested containers holding NaN (array-in-array, array-in-object): x == x must be false.
	nested_arr, s4 := query.make_array(h, 1)
	testing.expect_value(t, s4, query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &nested_arr, query.retain(arr_nan)), query.Status.Ok)
	defer query.release(h, nested_arr)
	eq_nested_arr, es4 := query.equal(h, nested_arr, nested_arr)
	testing.expect(t, es4 == .Ok && !eq_nested_arr)

	nested_obj, s5 := query.make_object(h, 1)
	testing.expect_value(t, s5, query.Status.Ok)
	testing.expect_value(t, query.object_put(h, &nested_obj, query.text_borrowed("k"), query.retain(arr_nan)), query.Status.Ok)
	defer query.release(h, nested_obj)
	eq_nested_obj, es5 := query.equal(h, nested_obj, nested_obj)
	testing.expect(t, es5 == .Ok && !eq_nested_obj)

	// Overlay holding a NaN mutation: x == x must be false.
	doc, berr := build_text(`{"a":1}`, allocator = h.allocator)
	testing.expect(t, berr == nil)
	ov, _, ovs := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, ovs, query.Status.Ok)
	p_arr, ps := query.make_array(h, 1)
	testing.expect_value(t, ps, query.Status.Ok)
	defer query.release(h, p_arr)
	testing.expect_value(t, query.append_owned(h, &p_arr, query.text_borrowed("a")), query.Status.Ok)
	ov2, ss := query.set_path(h, ov, p_arr, nan)
	testing.expect_value(t, ss, query.Status.Ok)
	defer query.release(h, ov2)
	eq_ov, es6 := query.equal(h, ov2, ov2)
	testing.expect(t, es6 == .Ok && !eq_ov)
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
