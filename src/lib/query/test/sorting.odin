package query_test

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

// Keys read out of a document sort as their numbers do: integers and doubles together, -0 beside 0, equal keys in
// their first order.
@(test)
sort_by_document_numbers_orders_integers_and_doubles :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	items := read_text(t, h, `["a","b","c","d","e","f","g","h"]`)
	keys := read_text(t, h, `[3,1.5,2,0,-0.0,1e2,1,2.0]`)
	defer query.release(h, items)
	defer query.release(h, keys)
	sorted, s := query.sort_by(h, items, keys)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, sorted)
	testing.expect_value(t, as_json(h, sorted), `["d","e","g","b","c","h","a","f"]`)
}

@(test)
sort_by_document_integers_past_two_to_the_53_stays_exact :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	items := read_text(t, h, `["a","b","c","d"]`)
	keys := read_text(t, h, `[9007199254740993,9007199254740992.0,9007199254740992,9007199254740991]`)
	defer query.release(h, items)
	defer query.release(h, keys)
	sorted, s := query.sort_by(h, items, keys)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, sorted)
	testing.expect_value(t, as_json(h, sorted), `["d","b","c","a"]`)
}

@(test)
sort_by_keys_in_one_element_arrays :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	items := read_text(t, h, `["a","b","c"]`)
	keys := read_text(t, h, `[[3],[1],[2]]`)
	defer query.release(h, items)
	defer query.release(h, keys)
	sorted, s := query.sort_by(h, items, keys)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, sorted)
	testing.expect_value(t, as_json(h, sorted), `["b","c","a"]`)
}

// A long list of strings with few distinct values groups in the order of the values, members in their first order.
@(test)
runs_by_many_equal_strings_groups_in_key_order :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	names := [?]string{"pear", "apple", "fig", "kiwi", "banana"}
	items, keys: strings.Builder
	strings.builder_init(&items, context.temp_allocator)
	strings.builder_init(&keys, context.temp_allocator)
	strings.write_byte(&items, '[')
	strings.write_byte(&keys, '[')
	for i in 0 ..< 200 {
		sep := "," if i > 0 else ""
		fmt.sbprintf(&items, `%s%d`, sep, i)
		fmt.sbprintf(&keys, `%s"%s"`, sep, names[(i * 7) % len(names)])
	}
	strings.write_byte(&items, ']')
	strings.write_byte(&keys, ']')
	xs := read_text(t, h, strings.to_string(items))
	ks := read_text(t, h, strings.to_string(keys))
	defer query.release(h, xs)
	defer query.release(h, ks)
	groups, s := query.runs_by(h, xs, ks, .Group)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, groups)
	want: strings.Builder
	strings.builder_init(&want, context.temp_allocator)
	strings.write_byte(&want, '[')
	for name, g in ([?]string{"apple", "banana", "fig", "kiwi", "pear"}) {
		strings.write_string(&want, "," if g > 0 else "")
		strings.write_byte(&want, '[')
		first := true
		for i in 0 ..< 200 {
			if names[(i * 7) % len(names)] == name {
				fmt.sbprintf(&want, "%s%d", "" if first else ",", i)
				first = false
			}
		}
		strings.write_byte(&want, ']')
	}
	strings.write_byte(&want, ']')
	testing.expect_value(t, as_json(h, groups), strings.to_string(want))
	firsts, fs := query.runs_by(h, xs, ks, .First)
	testing.expect_value(t, fs, query.Status.Ok)
	defer query.release(h, firsts)
	testing.expect_value(t, as_json(h, firsts), `[3,2,1,4,0]`)
}

// Comparing or sorting a wide document big integer against a .Big integer propagates OOM cleanly instead of returning
// .Ok with a corrupted sort order.
@(test)
sort_and_compare_wide_node_against_big_propagates_oom :: proc(t: ^testing.T) {
	util.deadline(t)
	// Same 100-digit magnitude so compare_node_big_against_big must parse the node decimal text via big.int_atoi.
	wide_a :: "1000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
	wide_b :: "1000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000002"

	// Sweep every allocation failure point during object form sorting (ordering.odin:compare_forms).
	Sweep_State :: struct {
		leaked: int,
		wrong:  int,
	}
	run_sort :: proc(data: rawptr, alloc: runtime.Allocator) {
		st := (^Sweep_State)(data)
		h: query.Heap
		query.heap_init(&h, alloc)
		defer query.heap_destroy(&h)
		{
			doc, err := build_text(`{"k":` + wide_a + `}`, allocator = alloc)
			if err != nil {
				return
			}
			obj_node, ns := query.document_value(&h, doc, true)
			if ns != .Ok {
				tape.destroy(&doc)
				query.clear_error(&h)
				return
			}
			defer query.release(&h, obj_node)

			big_b, ok_b, bs := query.parse_number(&h, wide_b)
			if !ok_b || bs != .Ok {
				query.clear_error(&h)
				return
			}
			obj_big, os := query.make_object(&h, 1)
			if os != .Ok {
				query.release(&h, big_b)
				query.clear_error(&h)
				return
			}
			if ps := query.object_put(&h, &obj_big, query.text_borrowed("k"), big_b); ps != .Ok {
				query.release(&h, obj_big)
				query.clear_error(&h)
				return
			}
			defer query.release(&h, obj_big)

			arr, as := query.make_array(&h, 2)
			if as != .Ok {
				query.clear_error(&h)
				return
			}
			defer query.release(&h, arr)
			if query.append_owned(&h, &arr, query.retain(obj_big)) != .Ok || query.append_owned(&h, &arr, query.retain(obj_node)) != .Ok {
				query.clear_error(&h)
				return
			}

			sorted, ss := query.sort_by(&h, arr)
			if ss != .Ok {
				if h.err.kind != .Memory {
					st.wrong += 1
				}
				query.clear_error(&h)
			} else {
				defer query.release(&h, sorted)
				// When sort succeeds, obj_node (wide_a) must precede obj_big (wide_b), and no Memory error may linger.
				if h.err.kind != .None || query.items_of(sorted)[0].kind != .Node {
					st.wrong += 1
				}
			}
		}
		st.leaked += int(query.heap_live(&h))
	}
	st: Sweep_State
	sweep := util.sweep_failures(run_sort, &st)
	testing.expect(t, sweep.runs > 10)
	testing.expect_value(t, sweep.bad, 0)
	testing.expect_value(t, st.wrong, 0)
	testing.expect_value(t, st.leaked, 0)

	// Tight memory budget directly triggers OOM in compare / equal / numbers_equal on wide .Node vs .Big.
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	node_a := read_text(t, h, wide_a)
	defer query.release(h, node_a)
	big_b, ok_b, bs := query.parse_number(h, wide_b)
	testing.expect(t, ok_b && bs == .Ok)
	defer query.release(h, big_b)

	h.limit = h.used + 8
	_, cs := query.compare(h, node_a, big_b)
	testing.expect_value(t, cs, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	_, es := query.equal(h, node_a, big_b)
	testing.expect_value(t, es, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	eq := query.numbers_equal(h, node_a, big_b)
	testing.expect(t, !eq)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
	h.limit = 0
}

@(test)
radix_sort_signed_integers_ascending_and_descending :: proc(t: ^testing.T) {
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
