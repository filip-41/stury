package engine_tests

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:host"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(test)
aux_loading_partial_pruning_and_cross_format :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. JSON aux source with partial demand prunes un-demanded fields.
	{
		json_users := transmute([]u8)string(`[
			{"id":1,"name":"Ada","secret":"s1","bio":"long"},
			{"id":2,"name":"Bob","secret":"s2","bio":"long"}
		]`)

		prog, errs := jq.compile(`{oid, name: ($users[.uid].name // "unknown")}`, {variables = {"users"}})
		testing.expect(t, len(errs) == 0)
		defer jq.destroy_program(prog)

		plan := jq.analyze(prog, {ext_vars = {"users"}})
		defer jq.destroy_plan(&plan)

		ud, uok := query.aux_named_for(&plan.contract, "users")
		testing.expect(t, uok)
		testing.expect_value(t, ud.demand.mode, query.Demand_Mode.Partial)

		aux := []engine.Aux_Source{
			{name = "users", src = json_users, spec = json.Spec.Json, framing = .Single},
		}
		set, lres := engine.load_aux_sources(&plan.contract, aux, context.allocator)
		testing.expect_value(t, lres.err, engine.Exec_Error.None)
		defer engine.destroy_aux_set(&set)

		b, bok := engine.aux_binding_for(&set, "users")
		testing.expect(t, bok && b.partial)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		arr_val, vs := engine.aux_binding_to_value(b, &h)
		testing.expect_value(t, vs, query.Status.Ok)
		defer query.release(&h, arr_val)

		u0, e0 := query.element(&h, arr_val, 0)
		testing.expect_value(t, e0, query.Status.Ok)
		defer query.release(&h, u0)
		nm, m2 := query.member(&h, u0, "name")
		testing.expect_value(t, m2, query.Status.Ok)
		testing.expect(t, !h.tainted)
		testing.expect_value(t, query.text_of(nm), "Ada")
		query.release(&h, nm)

		sec, m3 := query.member(&h, u0, "secret")
		testing.expect_value(t, m3, query.Status.Ok)
		testing.expect(t, h.tainted)
		testing.expect_value(t, sec.kind, query.Kind.Absent)
	}

	// 2. XML aux + framed NDJSON aux (partial per-record scan) + unused aux source (`.None` skipped).
	{
		xml_org := transmute([]u8)string(`<org><dept id="eng"><lead>Grace</lead></dept><unused>dropme</unused></org>`)
		ndjson_roles := transmute([]u8)string("{\"id\":\"eng\",\"role\":\"build\",\"secret\":\"skip\"}\n{\"id\":\"ops\",\"role\":\"run\",\"secret\":\"skip\"}\n")
		bad_unused := transmute([]u8)string(`{{{definitely invalid json if ever parsed`)

		prog, errs := jq.compile(
			`.dept as $d | {lead: ($org.org.dept | if type == "array" then .[0] else . end | .lead), roles: [$roles[] | select(.id == $d) | .role]}`,
			{variables = {"org", "roles", "unused"}},
		)
		testing.expectf(t, len(errs) == 0, "compile errors: %v", errs)
		defer jq.destroy_program(prog)

		plan := jq.analyze(prog, {ext_vars = {"org", "roles", "unused"}})
		defer jq.destroy_plan(&plan)

		un_dem, un_ok := query.aux_named_for(&plan.contract, "unused")
		testing.expect(t, un_ok)
		testing.expect_value(t, un_dem.demand.mode, query.Demand_Mode.None)

		aux := []engine.Aux_Source{
			{name = "org", src = xml_org, spec = xml.Spec.Xml, framing = .Single},
			{name = "roles", src = ndjson_roles, spec = json.Spec.Json, framing = .Lines},
			{name = "unused", src = bad_unused, spec = json.Spec.Json, framing = .Single},
		}
		set, lres := engine.load_aux_sources(&plan.contract, aux, context.allocator)
		testing.expect_value(t, lres.err, engine.Exec_Error.None)
		defer engine.destroy_aux_set(&set)

		rb, rok := engine.aux_binding_for(&set, "roles")
		testing.expect(t, rok && rb.partial && rb.records == 2)
		ub, uok := engine.aux_binding_for(&set, "unused")
		testing.expect(t, uok && ub.kind == .None)
	}

	// 3. CSV (infer numbers) joined with CBOR aux via `query.hash_index_build` (`1 == 1.0`).
	{
		cbor_users := []u8{
			0x82,
			0xA2, 0x62, 'i', 'd', 0xF9, 0x3C, 0x00, 0x64, 't', 'i', 'e', 'r', 0x64, 'g', 'o', 'l', 'd',
			0xA2, 0x62, 'i', 'd', 0x01, 0x64, 't', 'i', 'e', 'r', 0x63, 'v', 'i', 'p',
		}
		csv_left := transmute([]u8)string("id\n1\n2\n")
		csv_opts := tape.Options{format = tape.Dsv_Options{infer = true}}

		aux := []engine.Aux_Source{
			{name = "tiers", src = cbor_users, spec = cbor.Spec.Cbor, framing = .Single},
		}
		set, lres := engine.load_aux_sources(nil, aux, context.allocator)
		testing.expect_value(t, lres.err, engine.Exec_Error.None)
		defer engine.destroy_aux_set(&set)

		cdoc, cerr := engine.build(csv_left, dsv.Spec.Csv, csv_opts, context.allocator)
		testing.expect_value(t, cerr, tape.Error(nil))
		defer tape.destroy(&cdoc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		lval, ls := query.document_value(&h, cdoc, false)
		testing.expect_value(t, ls, query.Status.Ok)
		defer query.release(&h, lval)

		tb, _ := engine.aux_binding_for(&set, "tiers")
		tval, tvs := engine.aux_binding_to_value(tb, &h)
		testing.expect_value(t, tvs, query.Status.Ok)
		defer query.release(&h, tval)
		field_id_key :: proc(_: rawptr, h: ^query.Heap, row: query.Value) -> (key: query.Value, ok: bool, status: query.Status) {
			if query.type_of(row) != .Object { return query.ABSENT, false, .Ok }
			v := query.member(h, row, "id") or_return
			return v, v.kind != .Absent, .Ok
		}
		idx, is := query.hash_index_build(&h, tval, field_id_key)
		testing.expect_value(t, is, query.Status.Ok)
		defer query.hash_index_destroy(&idx)

		r0, _ := query.element(&h, lval, 0)
		defer query.release(&h, r0)
		k0, _ := query.member(&h, r0, "id")
		defer query.release(&h, k0)
		matches, ms := query.hash_index_lookup(&idx, k0)
		testing.expect_value(t, ms, query.Status.Ok)
		testing.expect_value(t, len(matches), 2)
	}
}

@(test)
aux_loading_oom_sweep :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Oom_Fixture :: struct {
		plan: ^query.Plan,
		srcs: []engine.Aux_Source,
	}
	json_aux := transmute([]u8)string(`[{"uid":1,"name":"ada","drop":9},{"uid":2,"name":"bob","drop":8}]`)
	ndjson_aux := transmute([]u8)string("{\"id\":1,\"name\":\"a\"}\n{\"id\":2,\"name\":\"b\"}\n")
	csv_aux := transmute([]u8)string("id,name,drop\n1,a,x\n2,b,y\n")
	toml_aux := transmute([]u8)string("mode = \"fast\"\n")

	p2, errs2 := jq.compile(`{j: $j[.k].name, n: $nd[].name, c: $csv[].name, t: $t.mode}`, {variables = {"j", "nd", "csv", "t"}})
	testing.expect(t, len(errs2) == 0)
	defer jq.destroy_program(p2)
	plan2 := jq.analyze(p2, {ext_vars = {"j", "nd", "csv", "t"}})
	defer jq.destroy_plan(&plan2)

	fix := Oom_Fixture{
		plan = &plan2.contract,
		srcs = {
			{name = "j", src = json_aux, spec = json.Spec.Json, framing = .Single},
			{name = "nd", src = ndjson_aux, spec = json.Spec.Json, framing = .Lines},
			{name = "csv", src = csv_aux, spec = dsv.Spec.Csv, framing = .Lines},
			{name = "t", src = toml_aux, spec = toml.Spec.Toml_1_0, framing = .Single},
		},
	}

	run_aux_oom :: proc(raw_f: rawptr, alloc: runtime.Allocator) {
		f := (^Oom_Fixture)(raw_f)
		set, lres := engine.load_aux_sources(f.plan, f.srcs, alloc)
		if lres.err != .None {
			return
		}
		defer engine.destroy_aux_set(&set)
		h: query.Heap
		query.heap_init(&h, alloc)
		defer query.heap_destroy(&h)
		if b, ok := engine.aux_binding_for(&set, "j"); ok {
			if v, vs := engine.aux_binding_to_value(b, &h); vs == .Ok {
				query.release(&h, v)
			}
		}
		if b2, ok2 := engine.aux_binding_for(&set, "nd"); ok2 {
			if v2, vs2 := engine.aux_binding_to_value(b2, &h); vs2 == .Ok {
				query.release(&h, v2)
			}
		}
	}

	sweep := testkit.sweep_failures(run_aux_oom, &fix)
	testing.expect(t, sweep.runs > 10)
	testing.expect_value(t, sweep.bad, 0)
}

@(test)
load_aux_capped_and_parallel_ndjson :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build a >128KB NDJSON payload to trigger parallel slab-backed loading and verify parity with capped reads.
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	n_rows :: 4000
	for i in 0 ..< n_rows {
		fmt.sbprintf(&sb, "{{\"id\":%d,\"cat\":\"c%d\",\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i, i % 7)
	}
	ndjson_bytes := transmute([]u8)strings.to_string(sb)

	// 1. Plan-driven cap stops early at `max_records` (including 0) for both NDJSON and whole-row CSV.
	csv_bytes := transmute([]u8)string("id,name\n1,a\n2,b\n3,c\n4,d\n5,e\n")
	cap_plan := query.Plan{allocator = context.allocator}
	defer query.destroy_plan(&cap_plan)
	cap_entries := [3]query.Named_Demand{
		{name = "a", demand = query.whole_demand(false, .Whole_Op), has_max_records = true, max_records = 15},
		{name = "z", demand = query.whole_demand(false, .Whole_Op), has_max_records = true, max_records = 0},
		{name = "c", demand = query.whole_demand(false, .Whole_Op), has_max_records = true, max_records = 2},
	}
	testing.expect_value(t, query.set_aux_demands(&cap_plan, cap_entries[:]), runtime.Allocator_Error(nil))

	aux_cap := []engine.Aux_Source{
		{name = "a", src = ndjson_bytes, spec = json.Spec.Json, framing = .Lines},
		{name = "z", src = ndjson_bytes, spec = json.Spec.Json, framing = .Lines},
		{name = "c", src = csv_bytes, spec = dsv.Spec.Csv, framing = .Lines},
	}
	set_cap, lcap := engine.load_aux_sources(&cap_plan, aux_cap, context.allocator)
	testing.expect_value(t, lcap.err, engine.Exec_Error.None)
	defer engine.destroy_aux_set(&set_cap)
	ba, oka := engine.aux_binding_for(&set_cap, "a")
	bz, okz := engine.aux_binding_for(&set_cap, "z")
	bc, okc := engine.aux_binding_for(&set_cap, "c")
	testing.expect(t, oka && ba.records == 15 && len(ba.docs) == 15, "capped NDJSON loads exact 15 rows")
	testing.expect(t, okz && bz.records == 0 && len(bz.docs) == 0, "cap 0 loads 0 rows")
	testing.expect(t, okc && bc.records == 2 && len(bc.docs) == 2 && !bc.partial, "capped whole-row CSV loads 2 non-partial rows")

	// 2. Parallel slab-backed load preserves exact count and order.
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)

	aux_par := []engine.Aux_Source{
		{name = "p", src = ndjson_bytes, spec = json.Spec.Json, framing = .Lines, opts = {runner = &pool.runner}},
	}
	set_par, lpar := engine.load_aux_sources(nil, aux_par, context.allocator)
	testing.expect_value(t, lpar.err, engine.Exec_Error.None)
	defer engine.destroy_aux_set(&set_par)
	bp, okp := engine.aux_binding_for(&set_par, "p")
	testing.expect(t, okp && bp.records == n_rows && len(bp.docs) == n_rows, "parallel NDJSON loads all rows")
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	arr, ast := engine.aux_binding_to_value(bp, &h)
	testing.expect_value(t, ast, query.Status.Ok)
	defer query.release(&h, arr)
	testing.expect_value(t, query.length_of(&h, arr), n_rows)
	last := query.items_of(arr)[n_rows - 1]
	idv, ist := query.member(&h, last, "id")
	testing.expect_value(t, ist, query.Status.Ok)
	defer query.release(&h, idv)
	idn, ok_id := query.as_i64(idv)
	testing.expect(t, ok_id && idn == n_rows - 1, "last row id matches in order")
}
