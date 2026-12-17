package jq_tests

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(test)
analyze_with_vars_prunes_per_source_demand :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// 1. Dynamic join lookup `$users[.user_id].name`: `.Main` needs only `.user_id`, `$users` needs only `[].name`.
	{
		prog, errs := jq.compile(`{uid: .user_id, uname: $users[.user_id].name}`, {variables = {"users"}})
		testing.expectf(t, len(errs) == 0, "compile errors: %v", errs)
		defer jq.destroy_program(prog)

		plan := jq.analyze(prog, {ext_vars = {"users"}})
		defer jq.destroy_plan(&plan)

		main := &plan.main
		testing.expect_value(t, main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(main, {tape.Name("user_id")}))

		un, uok := query.aux_named_for(&plan, "users")
		testing.expect(t, uok && un != nil)
		testing.expect_value(t, un.demand.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&un.demand, {tape.All{}, tape.Name("name")}))
	}

	// 2. Binding `$row` before lookup: `$users[$row.uid].name` + `[].email` from array iteration.
	{
		prog, errs := jq.compile(`. as $row | {name: $users[$row.uid].name, tags: $users[] | select(.active) | .email}`, {variables = {"users"}})
		testing.expect(t, len(errs) == 0)
		defer jq.destroy_program(prog)

		plan := jq.analyze(prog, {ext_vars = {"users", "unused"}})
		defer jq.destroy_plan(&plan)

		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&plan.main, {tape.Name("uid")}))

		un, uok := query.aux_named_for(&plan, "users")
		testing.expect(t, uok)
		testing.expect_value(t, un.demand.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&un.demand, {tape.All{}, tape.Name("name")}))
		testing.expect(t, has_path(&un.demand, {tape.All{}, tape.Name("active")}, .Exists))
		testing.expect(t, has_path(&un.demand, {tape.All{}, tape.Name("email")}))

		un_d, un_ok := query.aux_named_for(&plan, "unused")
		testing.expect(t, un_ok)
		testing.expect_value(t, un_d.demand.mode, query.Demand_Mode.None)
	}

	// 3. Nested object lookup `$users.by_id[.id]`: keeps `.by_id` subtree only, pruning sibling root keys!
	{
		prog, errs := jq.compile(`$users.by_id[.id]`, {variables = {"users"}})
		testing.expect(t, len(errs) == 0)
		defer jq.destroy_program(prog)

		plan := jq.analyze(prog, {ext_vars = {"users"}})
		defer jq.destroy_plan(&plan)

		testing.expect(t, has_path(&plan.main, {tape.Name("id")}))
		un, uok := query.aux_named_for(&plan, "users")
		testing.expect(t, uok)
		testing.expect_value(t, un.demand.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&un.demand, {tape.Name("by_id")}))
	}

	// 4. Whole/dynamic usage of `$users` does NOT degrade `.Main`!
	{
		prog, errs := jq.compile(`{id: .id, u: $users}`, {variables = {"users"}})
		testing.expect(t, len(errs) == 0)
		defer jq.destroy_program(prog)

		plan := jq.analyze(prog, {ext_vars = {"users"}})
		defer jq.destroy_plan(&plan)

		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&plan.main, {tape.Name("id")}))

		un, uok := query.aux_named_for(&plan, "users")
		testing.expect(t, uok)
		testing.expect_value(t, un.demand.mode, query.Demand_Mode.Whole)
		testing.expect_value(t, len(plan.contract.aux), 1)
		testing.expect_value(t, plan.contract.aux[0].name, "users")
	}

	// 5. `$users | keys` leaves `.Main` at `.None` and `$users` at `.Keys` grain.
	{
		prog, errs := jq.compile(`$users | keys`, {variables = {"users"}})
		testing.expect(t, len(errs) == 0)
		defer jq.destroy_program(prog)

		plan := jq.analyze(prog, {ext_vars = {"users"}})
		defer jq.destroy_plan(&plan)

		testing.expect_value(t, plan.main.mode, query.Demand_Mode.None)
		un, uok := query.aux_named_for(&plan, "users")
		testing.expect(t, uok)
		testing.expect_value(t, un.demand.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&un.demand, nil, .Keys))
	}

	// 6. Zero-arg function called from multiple callsites collects ALL aux demands.
	{
		prog, errs := jq.compile(`def u: $users[.id]; (u.a, u.b)`, {variables = {"users"}})
		testing.expect(t, len(errs) == 0)
		defer jq.destroy_program(prog)

		plan := jq.analyze(prog, {ext_vars = {"users"}})
		defer jq.destroy_plan(&plan)

		un, _ := query.aux_named_for(&plan, "users")
		testing.expect_value(t, un.demand.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&un.demand, {tape.All{}, tape.Name("a")}))
		testing.expect(t, has_path(&un.demand, {tape.All{}, tape.Name("b")}))
	}

	// 7. Nil program safely returns empty plan.
	bad := jq.analyze(nil, {ext_vars = {"users"}})
	testing.expect_value(t, bad.main.mode, query.Demand_Mode.None)
}

@(private = "file")
run_join_expr :: proc(t: ^testing.T, src, input_json: string, vars: []string = nil, global_jsons: []string = nil, loc := #caller_location) -> string {
	r := eval_jq(t, src, {
		input_json  = input_json,
		variables   = vars,
		globals     = global_jsons,
		prepend_env = true,
		with_joins  = true,
	}, loc = loc)
	testing.expect_value(t, r.end, jq.Run_End.Done, loc = loc)
	return r.out
}

@(test)
jq_join_builtins_and_native_hash_join :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	orders_json := `[{"oid":1,"uid":1},{"oid":2,"uid":"1"},{"oid":3,"uid":99}]`
	users_json := `[{"id":1.0,"name":"ada"},{"id":1,"name":"ada-dup"},{"id":"1","name":"str-one"}]`

	// `index_by` + `lookup`: numeric equivalence (`1 == 1.0`), string `"1"` kept distinct.
	out1 := run_join_expr(
		t,
		`($users | index_by(.id)) as $idx | [.[] | {oid, user: (lookup($idx; .uid).name // null)}]`,
		orders_json,
		{"users"},
		{users_json},
	)
	testing.expect_value(t, out1, `[{"oid":1,"user":"ada-dup"},{"oid":2,"user":"str-one"},{"oid":3,"user":null}]`)

	// `hash_join` preserves 1-to-many duplicate matches in right order.
	out2 := run_join_expr(
		t,
		`hash_join($users; .uid; .id) | map({oid: .[0].oid, role: .[1].name})`,
		orders_json,
		{"users"},
		{users_json},
	)
	testing.expect_value(t, out2, `[{"oid":1,"role":"ada"},{"oid":1,"role":"ada-dup"},{"oid":2,"role":"str-one"}]`)

	// `left_join` keeps unmatched rows with `null`, and `semi_join`/`anti_join` filter properly.
	out3 := run_join_expr(t, `left_join($users; .uid; .id) | length`, orders_json, {"users"}, {users_json})
	testing.expect_value(t, out3, `4`)

	out4 := run_join_expr(t, `semi_join($users; .uid; .id) | map(.oid)`, orders_json, {"users"}, {users_json})
	testing.expect_value(t, out4, `[1,2]`)

	out5 := run_join_expr(t, `anti_join($users; .uid; .id) | map(.oid)`, orders_json, {"users"}, {users_json})
	testing.expect_value(t, out5, `[3]`)
}

@(test)
analyze_with_vars_oom_sweep :: proc(t: ^testing.T) {
	testkit.deadline(t)

	prog, errs := jq.compile(`{uid: .user_id, uname: $users[.user_id].name, c: $cfg.mode}`, {variables = {"users", "cfg"}})
	testing.expect(t, len(errs) == 0)
	defer jq.destroy_program(prog)

	run_analyze :: proc(raw_p: rawptr, alloc: runtime.Allocator) {
		p := (^jq.Program)(raw_p)
		plan := jq.analyze(p, {ext_vars = {"users", "cfg"}}, alloc)
		jq.destroy_plan(&plan)
	}

	sweep := testkit.sweep_failures(run_analyze, prog)
	testing.expect(t, sweep.runs > 0)
	testing.expect_value(t, sweep.bad, 0)
}

@(test)
jq_join_nan_empty_inf_compound_and_preamble_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// 1. NaN (`nan`) and `empty` keys NEVER wipe `reduce` accumulators or drop `left_join` rows.
	testing.expect_value(
		t,
		run_join_expr(t, `index_by(.id)`, `[{"id":1},{"id":null},{"id":2}]`),
		`{"n:1":{"id":1},"u:null":{"id":null},"n:2":{"id":2}}`,
	)
	testing.expect_value(
		t,
		run_join_expr(t, `[{"id":1},{"id":nan},{"id":2}] | index_by(.id)`, `null`),
		`{"n:1":{"id":1},"n:2":{"id":2}}`,
	)
	testing.expect_value(
		t,
		run_join_expr(t, `[{"id":1},{"id":nan}] | index_by(.id)`, `null`),
		`{"n:1":{"id":1}}`,
	)
	testing.expect_value(
		t,
		run_join_expr(t, `[{"id":1},{"skip":true},{"id":2}] | index_by(if .skip then empty else .id end)`, `null`),
		`{"n:1":{"id":1},"n:2":{"id":2}}`,
	)
	testing.expect_value(
		t,
		run_join_expr(t, `[{"id":1},{"id":nan},{"id":1.0},{"skip":true}] | group_by_key(if .skip then empty else .id end)`, `null`),
		`{"n:1":[{"id":1},{"id":1}]}`,
	)
	testing.expect_value(
		t,
		run_join_expr(
			t,
			`([{"k":1},{"k":nan},{"k":2},{"skip":true}]) as $l | ([{"k":1},{"k":nan},{"skip":true}]) as $r | ($l | left_join($r; (if .skip then empty else .k end); (if .skip then empty else .k end))) | length`,
			`null`,
		),
		`4`,
	)
	testing.expect_value(
		t,
		run_join_expr(
			t,
			`([{"oid":1,"k":1},{"oid":2,"k":nan},{"oid":3,"skip":true},{"oid":4,"k":9}]) as $l | ([{"k":1},{"k":nan},{"skip":true}]) as $r | {semi: ($l | semi_join($r; (if .skip then empty else .k end); (if .skip then empty else .k end)) | map(.oid)), anti: ($l | anti_join($r; (if .skip then empty else .k end); (if .skip then empty else .k end)) | map(.oid))}`,
			`null`,
		),
		`{"semi":[1],"anti":[2,3,4]}`,
	)

	// 2. `+Inf`, `-Inf`, `null`, and sorted compound object keys.
	testing.expect_value(
		t,
		run_join_expr(
			t,
			`([{"k":infinite,"tag":"pos"},{"k":(-infinite),"tag":"neg"},{"k":null,"tag":"null"}] | index_by(.k)) as $idx | [lookup($idx; infinite).tag, lookup($idx; (-infinite)).tag, lookup($idx; null).tag, lookup($idx; nan)]`,
			`null`,
		),
		`["pos","neg","null",null]`,
	)
	testing.expect_value(
		t,
		run_join_expr(
			t,
			`([{"k":{"b":2,"a":1},"v":"hit"}] | hash_join([{"k":{"a":1,"b":2},"v":"r"}]; .k; .k)) | length`,
			`null`,
		),
		`1`,
	)

	// 3. `find_preamble_end` ignores `import1` / `moduleA` identifiers and handles `#...\<newline>` continuations.
	{
		p_id, e1 := jq.compile("def import1: 7; import1")
		testing.expectf(t, len(e1) == 0, "import1 errors: %v", e1)
		if p_id != nil {
			jq.destroy_program(p_id)
		}

		p_mod, e2 := jq.compile("def moduleA: 9; moduleA")
		testing.expectf(t, len(e2) == 0, "moduleA errors: %v", e2)
		if p_mod != nil {
			jq.destroy_program(p_mod)
		}
		p_cont, e3 := jq.compile("# header \\\nstill comment with fake ; here\nmodule {};\ndef moduleA: . + 1; moduleA")
		testing.expectf(t, len(e3) == 0, "comment continuation errors: %v", e3)
		if p_cont != nil {
			jq.destroy_program(p_cont)
		}
	}

	// 5. `--stream` preserves `needs_facts` on reachable aux sources.
	{
		p_stream, e_stream := jq.compile(`{fact: .@comment, u: $users.name}`, {variables = {"users"}})
		testing.expect_value(t, len(e_stream), 0)
		defer jq.destroy_program(p_stream)

		plan := jq.analyze(p_stream, {stream = true, ext_vars = {"users", "unused"}}, context.allocator)
		defer jq.destroy_plan(&plan)
		testing.expect(t, plan.main.facts)
		ud, uok := query.aux_named_for(&plan, "users")
		testing.expect(t, uok && ud.demand.mode == .Whole && ud.demand.facts)
		un, unok := query.aux_named_for(&plan, "unused")
		testing.expect(t, unok && un.demand.mode == .None && !un.demand.facts)
	}
}

// `analyze` with `ext_vars` and `plan_extra_sources` does not leak `sources` on `destroy_plan`.
@(test)
analyze_with_vars_does_not_leak_sources :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	Case :: struct {
		expr: string,
		opts: jq.Analyze_Options,
	}
	cases := [?]Case{
		{`[inputs | .a] + [$users.x]`, {ext_vars = {"users"}}},
		{`[.[].a] + [$users.x]`, {slurp = true, ext_vars = {"users"}}},
		{`. + $users.x`, {raw_input = true, ext_vars = {"users"}}},
	}
	for c in cases {
		prog, errs := jq.compile(c.expr, {variables = {"users"}})
		testing.expectf(t, len(errs) == 0, "%s: %v", c.expr, errs)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog, c.opts, alloc)
		extra_buf: [len(jq.Source_Kind)]query.Named_Demand
		extra := jq.plan_extra_sources(&plan, &extra_buf)
		testing.expect_value(t, len(extra), 1)
		jq.destroy_plan(&plan)
	}
	testing.expectf(
		t,
		len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
		"leaks=%d bad_frees=%d",
		len(track.allocation_map),
		len(track.bad_free_array),
	)
}
