package query_test

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

@(test)
plan_aux_named_demands :: proc(t: ^testing.T) {
	util.deadline(t)

	// Zero-initialized single-source plan works identically with `aux == nil`.
	p := query.Plan{allocator = context.allocator}
	p.main = query.finalize_source_demand({{steps = {tape.Name("id")}, grain = .Whole}}, false, context.allocator)
	if nd, ok := query.aux_named_for(&p, "users"); ok || nd != nil {
		testing.expect(t, false, "unexpected aux demand on single-source plan")
	}

	testing.expect_value(t, p.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, p.aux == nil)

	// Install named aux demands with cloned names (`strings.clone` on transient buffer).
	dyn_name := strings.clone("users", context.allocator)
	aux_dem := query.finalize_source_demand({{steps = {tape.All{}, tape.Name("name")}, grain = .Whole}}, false, context.allocator)
	cfg_dem := query.whole_demand(false, .Whole_Op)
	entries := []query.Named_Demand{
		{name = dyn_name, demand = aux_dem},
		{name = "cfg", demand = cfg_dem},
	}
	err := query.set_aux_demands(&p, entries)
	delete(dyn_name, context.allocator) // verify Plan cloned the aux names independently
	testing.expect_value(t, err, runtime.Allocator_Error(nil))

	u_named, u_ok := query.aux_named_for(&p, "users")
	testing.expect(t, u_ok && u_named != nil)
	u_dem := &u_named.demand
	testing.expect_value(t, u_dem.mode, query.Demand_Mode.Partial)
	testing.expect_value(t, len(u_dem.paths), 1)
	testing.expect(t, tape.steps_equal(u_dem.paths[0].steps, {tape.All{}, tape.Name("name")}))

	c_named, c_ok := query.aux_named_for(&p, "cfg")
	testing.expect(t, c_ok && c_named != nil)
	testing.expect_value(t, c_named.demand.mode, query.Demand_Mode.Whole)

	_, miss_ok := query.aux_named_for(&p, "missing")
	testing.expect(t, !miss_ok)

	query.destroy_plan(&p)
	testing.expect(t, p.aux == nil)
}

@(test)
hash_index_scalar_and_numeric_equality :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Mix integer `1`, float `1.0`, string `"1"`, boolean `true`/`false`, `null`.
	rows := read_text(t, h, `[
		{"k":1.0,"tag":"num-a"},
		{"k":"1","tag":"str-one"},
		{"k":1,"tag":"num-b"},
		{"k":true,"tag":"bool-t"},
		{"k":false,"tag":"bool-f"},
		{"k":null,"tag":"null-k"}
	]`)
	defer query.release(h, rows)

	idx, bs := query.hash_index_build_field(h, rows, "k")
	testing.expect_value(t, bs, query.Status.Ok)
	defer query.hash_index_destroy(&idx)

	// Probing with Int(1) matches BOTH `1.0` and `1`, NOT `"1"`.
	m_int, ls1 := query.hash_index_lookup(&idx, query.int_value(1))
	testing.expect_value(t, ls1, query.Status.Ok)
	testing.expect_value(t, len(m_int), 2)
	testing.expect_value(t, as_json(h, m_int[0]), `{"k":1.0,"tag":"num-a"}`)
	testing.expect_value(t, as_json(h, m_int[1]), `{"k":1,"tag":"num-b"}`)

	// Probing with Double(1.0) also matches both.
	m_flt, ls2 := query.hash_index_lookup(&idx, query.double_value(1.0))
	testing.expect_value(t, ls2, query.Status.Ok)
	testing.expect_value(t, len(m_flt), 2)

	// Probing with String("1") matches ONLY `"str-one"`.
	m_str, ls3 := query.hash_index_lookup(&idx, query.text_borrowed("1"))
	testing.expect_value(t, ls3, query.Status.Ok)
	testing.expect_value(t, len(m_str), 1)
	testing.expect_value(t, as_json(h, m_str[0]), `{"k":"1","tag":"str-one"}`)

	// Boolean & null keys match strictly by type+value.
	m_true, ls4 := query.hash_index_lookup(&idx, query.TRUE)
	testing.expect_value(t, ls4, query.Status.Ok)
	testing.expect_value(t, len(m_true), 1)
	testing.expect_value(t, as_json(h, m_true[0]), `{"k":true,"tag":"bool-t"}`)

	m_null, ls5 := query.hash_index_lookup(&idx, query.NULL)
	testing.expect_value(t, ls5, query.Status.Ok)
	testing.expect_value(t, len(m_null), 1)
	testing.expect_value(t, as_json(h, m_null[0]), `{"k":null,"tag":"null-k"}`)

	// NaN key never inserts or matches.
	nan := query.double_value(transmute(f64)u64(0x7FF8000000000000))
	testing.expect(t, query.hash_index_add(&idx, nan, query.NULL) == .Ok)
	m_nan, ns := query.hash_index_lookup(&idx, nan)
	testing.expect_value(t, ns, query.Status.Ok)
	testing.expect_value(t, len(m_nan), 0)
}

@(test)
hash_index_budget_and_oom_sweep :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Tight `Budget.memory` fails cleanly with `.Memory` and zero leaked blocks.
	{
		x: Test_Heap
		heap_start(&x)
		defer heap_done(t, &x)
		h := &x.h

		right := read_text(t, h, `[{"id":1,"n":10},{"id":2,"n":20},{"id":3,"n":30}]`)
		defer query.release(h, right)

		h.limit = h.used + 32
		idx, status := query.hash_index_build_field(h, right, "id")
		testing.expect_value(t, status, query.Status.Error)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
		query.hash_index_destroy(&idx)
		query.clear_error(h)
	}

	// 2. Exhaustive OOM injection sweep across `Hash_Index` build/lookup/add and `set_aux_demands`.
	run_oom_ops :: proc(_: rawptr, alloc: runtime.Allocator) {
		h: query.Heap
		query.heap_init(&h, alloc)
		defer query.heap_destroy(&h)

		doc_r, err := build_text(`[{"id":1,"name":"ada"},{"id":1,"name":"ada2"},{"id":2,"name":"bob"}]`, allocator = alloc)
		if err != nil {
			return
		}
		vr, sr := query.document_value(&h, doc_r, true)
		if sr != .Ok {
			tape.destroy(&doc_r)
			return
		}
		defer query.release(&h, vr)

		idx, bs := query.hash_index_build_field(&h, vr, "id")
		if bs == .Ok {
			_, _ = query.hash_index_lookup(&idx, query.int_value(1))
			_ = query.hash_index_add(&idx, query.double_value(1.0), query.NULL)
			_, _ = query.hash_index_lookup(&idx, query.int_value(1))
		}
		query.hash_index_destroy(&idx)

		p := query.Plan{allocator = alloc}
		defer query.destroy_plan(&p)
		dem := query.finalize_source_demand({{steps = {tape.Name("id")}, grain = .Whole}}, false, alloc)
		entries := [1]query.Named_Demand{{name = "r", demand = dem}}
		if query.set_aux_demands(&p, entries[:]) != nil {
			query.destroy_source_demand(&dem)
		}
	}

	sweep := util.sweep_failures(run_oom_ops, nil)
	testing.expect(t, sweep.runs > 0)
	testing.expect_value(t, sweep.bad, 0)
}

@(test)
hash_index_misses_and_empty_collections :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	rows := read_text(t, h, `[{"k":1,"n":"a"},{"n":"no key"}]`)
	defer query.release(h, rows)
	idx, bs := query.hash_index_build_field(h, rows, "k")
	testing.expect_value(t, bs, query.Status.Ok)
	defer query.hash_index_destroy(&idx)

	m, ls := query.hash_index_lookup(&idx, query.int_value(2))
	testing.expect_value(t, ls, query.Status.Ok)
	testing.expect_value(t, len(m), 0)
	m1, cs := query.hash_index_lookup(&idx, query.int_value(1))
	testing.expect_value(t, cs, query.Status.Ok)
	testing.expect_value(t, len(m1), 1)
	m2, cs2 := query.hash_index_lookup(&idx, query.int_value(2))
	testing.expect_value(t, cs2, query.Status.Ok)
	testing.expect_value(t, len(m2), 0)

	empty := read_text(t, h, `[]`)
	defer query.release(h, empty)
	e, es := query.hash_index_build_field(h, empty, "k")
	testing.expect_value(t, es, query.Status.Ok)
	defer query.hash_index_destroy(&e)
	m_null, hs := query.hash_index_lookup(&e, query.NULL)
	testing.expect_value(t, hs, query.Status.Ok)
	testing.expect_value(t, len(m_null), 0)
}

@(test)
hash_index_refuses_inputs_that_are_not_collections :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	for text in ([]string{`1`, `"s"`, `null`, `true`}) {
		bad := read_text(t, h, text)
		defer query.release(h, bad)
		_, bs := query.hash_index_build_field(h, bad, "k")
		testing.expect_value(t, bs, query.Status.Error)
		e := query.take_error(h)
		testing.expect_value(t, e.kind, query.Error_Kind.Types)
		query.destroy_error(h, &e)
	}
}

@(test)
hash_index_zero_empty_and_absent_probes :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	zero: query.Hash_Index
	m, ms := query.hash_index_lookup(&zero, query.NULL)
	testing.expect_value(t, ms, query.Status.Ok)
	testing.expect_value(t, len(m), 0)
	m, ms = query.hash_index_lookup(&zero, query.int_value(1))
	testing.expect_value(t, ms, query.Status.Ok)
	testing.expect_value(t, len(m), 0)
	testing.expect_value(t, query.hash_index_add(&zero, query.NULL, query.NULL), query.Status.Error)
	query.hash_index_destroy(&zero)
	query.hash_index_destroy(nil)

	rows := read_text(t, h, `[{"k":null},{"k":1}]`)
	defer query.release(h, rows)
	idx, bs := query.hash_index_build_field(h, rows, "k")
	testing.expect_value(t, bs, query.Status.Ok)
	defer query.hash_index_destroy(&idx)
	m, ms = query.hash_index_lookup(&idx, query.ABSENT)
	testing.expect_value(t, ms, query.Status.Ok)
	testing.expect_value(t, len(m), 0)
	testing.expect_value(t, query.hash_index_add(&idx, query.ABSENT, query.NULL), query.Status.Ok)
	m, ms = query.hash_index_lookup(&idx, query.NULL)
	testing.expect_value(t, ms, query.Status.Ok)
	testing.expect_value(t, len(m), 1)

	empty := read_text(t, h, `[]`)
	defer query.release(h, empty)
	e, es := query.hash_index_build_field(h, empty, "k")
	testing.expect_value(t, es, query.Status.Ok)
	defer query.hash_index_destroy(&e)
	m, ms = query.hash_index_lookup(&e, query.int_value(1))
	testing.expect_value(t, ms, query.Status.Ok)
	testing.expect_value(t, len(m), 0)
	m, ms = query.hash_index_lookup(&e, query.ABSENT)
	testing.expect_value(t, ms, query.Status.Ok)
	testing.expect_value(t, len(m), 0)
	testing.expect_value(t, query.hash_index_add(&e, query.NULL, rows), query.Status.Ok)
	m, ms = query.hash_index_lookup(&e, query.NULL)
	testing.expect_value(t, ms, query.Status.Ok)
	testing.expect_value(t, len(m), 1)
}
