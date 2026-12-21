package sq_tests

import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lang/sq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

// ---- Helpers

@(private)
plan_of :: proc(t: ^testing.T, src: string, loc := #caller_location) -> (^sq.Program, query.Plan) {
	prog := expect_ok(t, src, loc = loc)
	if prog == nil {
		return nil, {}
	}
	plan := sq.analyze_plan(prog, context.allocator)
	return prog, plan
}

@(private)
destroy_plan_prog :: proc(prog: ^sq.Program, plan: ^query.Plan) {
	query.destroy_plan(plan)
	sq.destroy_program(prog)
}

@(private)
steps_are :: proc(steps: []tape.Step, want: []tape.Step) -> bool {
	return tape.steps_equal(steps, want)
}

@(private)
has_path :: proc(paths: []query.Demand_Path, want: []tape.Step) -> bool {
	for p in paths {
		if tape.steps_equal(p.steps, want) {
			return true
		}
	}
	return false
}

@(private)
path_with_grain :: proc(paths: []query.Demand_Path, want: []tape.Step, grain: tape.Grain) -> bool {
	for p in paths {
		if p.grain == grain && tape.steps_equal(p.steps, want) {
			return true
		}
	}
	return false
}

@(private)
has_serial :: proc(plan: ^query.Plan, why: string) -> bool {
	for s in plan.serial_why {
		if s == why {
			return true
		}
	}
	return false
}

@(private)
expect_steps_name :: proc(t: ^testing.T, steps: []tape.Step, name: string, loc := #caller_location) {
	testing.expectf(t, len(steps) >= 1, "expected non-empty steps for %q", name, loc = loc)
	if len(steps) == 0 {
		return
	}
	nm, ok := steps[0].(tape.Name)
	testing.expectf(t, ok && string(nm) == name, "expected first step Name(%q), got %v", name, steps[0], loc = loc)
}

// ---- Demand analysis

@(test)
demand_narrowing_and_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Static paths narrow to `.Partial` with no facts.
	prog, plan := plan_of(t, `input.a.b`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect_value(t, plan.main.facts, false)
	testing.expect_value(t, len(plan.main.paths), 1)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("a"), tape.Name("b")}))
	destroy_plan_prog(prog, &plan)

	// Bare input is whole identity, still without facts.
	prog, plan = plan_of(t, `input`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
	testing.expect_value(t, plan.main.reason, query.Whole_Reason.Identity)
	testing.expect_value(t, plan.main.facts, false)
	destroy_plan_prog(prog, &plan)

	// Indexed path.
	prog, plan = plan_of(t, `input[0].x`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Index(0), tape.Name("x")}))
	destroy_plan_prog(prog, &plan)

	// Slice + projection path.
	prog, plan = plan_of(t, `input.users[:10][*].email`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	want := []tape.Step{tape.Name("users"), tape.Slice{lo = 0, hi = i32(10)}, tape.All{}, tape.Name("email")}
	testing.expect(t, has_path(plan.main.paths, want))
	destroy_plan_prog(prog, &plan)

	// Comprehension row field demand.
	prog, plan = plan_of(t, `for r in input.items { yield r.id }`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("items"), tape.All{}, tape.Name("id")}))
	destroy_plan_prog(prog, &plan)

	// Facts stay false for value comparisons, true only for fact/attribute/same/is/with.
	prog, plan = plan_of(t, `input.a == input.b`)
	testing.expect_value(t, plan.main.facts, false)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("a")}))
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("b")}))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input.a.@style`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("a")}))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input.a.&id`)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input.a with { @comment: 'x' }`)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("a")}))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input.a same input.b`)
	testing.expect_value(t, plan.main.facts, true)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input.a is input.b`)
	testing.expect_value(t, plan.main.facts, true)
	destroy_plan_prog(prog, &plan)

	// Facts builtins.
	prog, plan = plan_of(t, `facts(input.a)`)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("a")}))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `fact(input.a, 'style')`)
	testing.expect_value(t, plan.main.facts, true)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `attr(input.a, 'id')`)
	testing.expect_value(t, plan.main.facts, true)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `loc()`)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `source_format()`)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
	destroy_plan_prog(prog, &plan)

	// count(input) needs only keys.
	prog, plan = plan_of(t, `count(input)`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect_value(t, plan.main.facts, false)
	testing.expect(t, path_with_grain(plan.main.paths, nil, .Keys))
	destroy_plan_prog(prog, &plan)
}

@(test)
demand_aux_sources :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Quoted file literal source marks is_uri and narrows paths through direct binding.
	prog, plan := plan_of(t, `source customers = 'customers.csv'; customers[0].name`)
	testing.expect_value(t, len(plan.aux), 1)
	if len(plan.aux) == 1 {
		testing.expect_value(t, plan.aux[0].name, "customers")
		testing.expect_value(t, plan.aux[0].is_uri, true)
		testing.expect_value(t, plan.aux[0].demand.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.aux[0].demand.paths, []tape.Step{tape.Index(0), tape.Name("name")}))
	}
	destroy_plan_prog(prog, &plan)

	// Provider call source is not a bare quoted URI; `sources.<name>` access works.
	prog, plan = plan_of(t, `source remote = csv('remote.csv'); count(sources.remote[*].id)`)
	testing.expect_value(t, len(plan.aux), 1)
	if len(plan.aux) == 1 {
		testing.expect_value(t, plan.aux[0].name, "remote")
		testing.expect_value(t, plan.aux[0].is_uri, false)
		testing.expect_value(t, plan.aux[0].demand.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.aux[0].demand.paths, []tape.Step{tape.All{}, tape.Name("id")}))
	}
	destroy_plan_prog(prog, &plan)

	// Unknown `sources.extra` creates an auxiliary demand entry.
	prog, plan = plan_of(t, `sources.extra[0].id`)
	testing.expect_value(t, len(plan.aux), 1)
	if len(plan.aux) == 1 {
		testing.expect_value(t, plan.aux[0].name, "extra")
		testing.expect_value(t, plan.aux[0].is_uri, false)
		testing.expect(t, has_path(plan.aux[0].demand.paths, []tape.Step{tape.Index(0), tape.Name("id")}))
	}
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.None)
	destroy_plan_prog(prog, &plan)

	// Unused source declarations still appear with `.None` demand.
	prog, plan = plan_of(t, `source unused = 'unused.csv'; input.a`)
	testing.expect_value(t, len(plan.aux), 1)
	if len(plan.aux) == 1 {
		testing.expect_value(t, plan.aux[0].name, "unused")
		testing.expect_value(t, plan.aux[0].is_uri, true)
		testing.expect_value(t, plan.aux[0].demand.mode, query.Demand_Mode.None)
	}
	destroy_plan_prog(prog, &plan)
}

@(test)
demand_sequence_let_and_def_inlining :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Sequence let alias is inlined into demand.
	prog, plan := plan_of(t, `
let paid = for o in input { where o.paid; yield o };
for o in paid { yield o.id }
`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.All{}, tape.Name("paid")}))
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.All{}, tape.Name("id")}))
	testing.expect_value(t, plan.main.facts, false)
	destroy_plan_prog(prog, &plan)

	// Value let alias inlined through a path expression.
	prog, plan = plan_of(t, `let x = input.a; x.b`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("a"), tape.Name("b")}))
	destroy_plan_prog(prog, &plan)

	// Def parameter inlined through a field access.
	prog, plan = plan_of(t, `def idof(o) = o.id; for r in input.items { yield idof(r) }`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("items"), tape.All{}, tape.Name("id")}))
	destroy_plan_prog(prog, &plan)

	// Def parameter inlined into a keys-only aggregate.
	prog, plan = plan_of(t, `def n(xs) = count(xs); n(input.items)`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, path_with_grain(plan.main.paths, []tape.Step{tape.Name("items")}, .Keys))
	destroy_plan_prog(prog, &plan)
}

@(test)
demand_update_check_and_raw_only :: proc(t: ^testing.T) {
	testkit.deadline(t)

	prog, plan := plan_of(t, `update { set input.title = 'x' }`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect(t, has_serial(&plan, "update"))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `check { assert input.ok }`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect(t, has_serial(&plan, "check"))
	destroy_plan_prog(prog, &plan)

	// Raw-only search marks main minimally (partial root exists) and reports raw_only.
	prog, plan = plan_of(t, `search(raw(input), ~r/^#/m)`)
	testing.expect(t, sq.program_raw_only(prog))
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect(t, path_with_grain(plan.main.paths, nil, .Exists))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `count(search(raw(input), ~r/x/))`)
	testing.expect(t, sq.program_raw_only(prog))
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	destroy_plan_prog(prog, &plan)

	// Using input outside raw(input) disables raw-only and forces whole facts demand.
	prog, plan = plan_of(t, `if count(search(raw(input), ~r/x/)) > 0 then input.n else 0`)
	testing.expect(t, !sq.program_raw_only(prog))
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
	testing.expect_value(t, plan.main.facts, true)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input.a`)
	testing.expect(t, !sq.program_raw_only(prog))
	destroy_plan_prog(prog, &plan)
}

@(test)
serial_why_tokens :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := []struct {
		src: string,
		why: string,
	} {
		{`for o in input { order by o.x; yield o }`, "order by"},
		{`for o in input { limit 2; yield o }`, "limit"},
		{`for o in input { offset 1; yield o }`, "offset"},
		{`group o in input by k = o.region into rows { yield k }`, "group"},
		{`distinct(input.nums)`, "distinct"},
		{`sort(input.nums)`, "sort"},
		{`reverse(input.nums)`, "reverse"},
		{`first(for x in input { where x > 0; yield x + 1 })`, "first"},
		{`last(for x in input { where x > 0; yield x + 1 })`, "last"},
		{`cumsum(input.nums[*])`, "cumsum"},
		{`cummin(input.nums[*])`, "cummin"},
		{`cummax(input.nums[*])`, "cummax"},
		{`deltas(input.nums[*])`, "deltas"},
		{`moving_avg(input.nums[*], 3)`, "moving_avg"},
		{`pct_change(input.nums[*])`, "pct_change"},
		{`windows(input.nums[*], 2)`, "windows"},
		{`fill_forward(input.nums[*])`, "fill_forward"},
		{`fill_backward(input.nums[*])`, "fill_backward"},
		{`dedup(input.nums[*])`, "dedup"},
		{`fractions(input.nums[*])`, "fractions"},
		{`pivot(input.rows[*], ['id'], 'k', 'v')`, "pivot"},
		{`unsparsify(input.rows[*])`, "unsparsify"},
	}
	for tc in cases {
		prog, plan := plan_of(t, tc.src)
		testing.expectf(t, has_serial(&plan, tc.why), "expected serial_why %q for %s", tc.why, tc.src)
		destroy_plan_prog(prog, &plan)
	}
}

// ---- Fold hints

@(test)
fold_hints_count_and_aggregates :: proc(t: ^testing.T) {
	testkit.deadline(t)

	prog, plan := plan_of(t, `count(input[*])`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Count)
	testing.expect_value(t, plan.hints.fold.source, query.Fold_Source.Array_Prefix)
	testing.expect_value(t, len(plan.hints.fold.prefix), 0)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `count(input)`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Count)
	testing.expect_value(t, plan.hints.fold.source, query.Fold_Source.Array_Prefix)
	testing.expect_value(t, len(plan.hints.fold.prefix), 0)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `count(input.items)`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Count)
	testing.expect_value(t, plan.hints.fold.source, query.Fold_Source.Array_Prefix)
	testing.expect(t, steps_are(plan.hints.fold.prefix, []tape.Step{tape.Name("items")}))
	destroy_plan_prog(prog, &plan)

	// Count_If with Conditional_Whole predicate (`o.paid == true` gets fast Cond_Op; bare `o.paid` uses eval_pred).
	prog, plan = plan_of(t, `count(for o in input { where o.paid == true; yield o })`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Count_If)
	testing.expect_value(t, plan.hints.fold.source, query.Fold_Source.Array_Prefix)
	testing.expect(t, plan.hints.fold.pred != nil)
	if plan.hints.fold.pred != nil {
		fp := plan.hints.fold.pred
		testing.expect(t, query.conditional_has_fast_pred(fp))
		testing.expect_value(t, len(fp.pred_ops), 1)
		if len(fp.pred_ops) == 1 {
			testing.expect_value(t, fp.pred_ops[0].kind, query.Cond_Op_Kind.Compare)
			testing.expect_value(t, fp.pred_ops[0].cmp.op, query.Compare_Op.Eq)
			testing.expect(t, steps_are(fp.pred_ops[0].cmp.path, []tape.Step{tape.Name("paid")}))
		}
		testing.expect_value(t, fp.pred_demand.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(fp.pred_demand.paths, []tape.Step{tape.Name("paid")}))
	}
	destroy_plan_prog(prog, &plan)

	// Bare boolean condition does not emit jq `.Truthy` bytecode; falls back to eval_pred with partial pred_demand.
	prog, plan = plan_of(t, `count(for o in input { where o.paid; yield o })`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Count_If)
	testing.expect(t, plan.hints.fold.pred != nil)
	if plan.hints.fold.pred != nil {
		testing.expect(t, !query.conditional_has_fast_pred(plan.hints.fold.pred))
		testing.expect_value(t, plan.hints.fold.pred.pred_demand.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.hints.fold.pred.pred_demand.paths, []tape.Step{tape.Name("paid")}))
	}
	destroy_plan_prog(prog, &plan)

	// Sum with field_path from projection and comprehension.
	for src in ([]string{`sum(input[*].amt)`, `sum(for o in input { yield o.amt })`}) {
		prog, plan = plan_of(t, src)
		testing.expectf(t, plan.hints.fold.kind == query.Fold_Kind.Sum, "sum kind for %s", src)
		testing.expectf(t, plan.hints.fold.source == query.Fold_Source.Array_Prefix, "sum source for %s", src)
		testing.expectf(t, steps_are(plan.hints.fold.field_path, []tape.Step{tape.Name("amt")}), "sum field for %s", src)
		destroy_plan_prog(prog, &plan)
	}

	// Avg/Min/Max with nested array prefix.
	agg_cases := []struct {
		src:  string,
		kind: query.Fold_Kind,
	} {
		{`avg(input.items[*].amt)`, .Avg},
		{`min(input.items[*].amt)`, .Min},
		{`max(input.items[*].amt)`, .Max},
	}
	for tc in agg_cases {
		prog, plan = plan_of(t, tc.src)
		testing.expect_value(t, plan.hints.fold.kind, tc.kind)
		testing.expect_value(t, plan.hints.fold.source, query.Fold_Source.Array_Prefix)
		testing.expect(t, steps_are(plan.hints.fold.prefix, []tape.Step{tape.Name("items")}))
		testing.expect(t, steps_are(plan.hints.fold.field_path, []tape.Step{tape.Name("amt")}))
		destroy_plan_prog(prog, &plan)
	}

	// Whole-element aggregate over a prefixed array.
	prog, plan = plan_of(t, `sum(input.items)`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Sum)
	testing.expect_value(t, plan.hints.fold.source, query.Fold_Source.Array_Prefix)
	testing.expect(t, steps_are(plan.hints.fold.prefix, []tape.Step{tape.Name("items")}))
	testing.expect_value(t, len(plan.hints.fold.field_path), 0)
	destroy_plan_prog(prog, &plan)
}

@(test)
fold_hints_first_last_index_and_first_if :: proc(t: ^testing.T) {
	testkit.deadline(t)

	prog, plan := plan_of(t, `first(input[*])`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.First)
	testing.expect_value(t, plan.hints.fold.source, query.Fold_Source.Array_Prefix)
	testing.expect_value(t, plan.hints.fold.absent_on_empty, true)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `first(input)`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.First)
	testing.expect_value(t, plan.hints.fold.absent_on_empty, true)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input[0]`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.First)
	testing.expect_value(t, plan.hints.fold.absent_on_empty, true)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input[2]`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Index)
	testing.expect_value(t, plan.hints.fold.index, i64(2))
	testing.expect_value(t, plan.hints.fold.absent_on_empty, true)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `last(input[*])`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Last)
	testing.expect_value(t, plan.hints.fold.absent_on_empty, true)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `last(input)`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Last)
	testing.expect_value(t, plan.hints.fold.absent_on_empty, true)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `first(input.items)`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.First)
	testing.expect_value(t, plan.hints.fold.source, query.Fold_Source.Array_Prefix)
	testing.expect(t, steps_are(plan.hints.fold.prefix, []tape.Step{tape.Name("items")}))
	destroy_plan_prog(prog, &plan)

	// First_If via `first(for ...)` (`==` scalar gets fast Cond_Op; ordered `>` falls back to eval_pred).
	prog, plan = plan_of(t, `first(for o in input { where o.x == 5; yield o })`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.First_If)
	testing.expect_value(t, plan.hints.fold.source, query.Fold_Source.Array_Prefix)
	testing.expect_value(t, plan.hints.fold.absent_on_empty, true)
	testing.expect(t, plan.hints.fold.pred != nil)
	if plan.hints.fold.pred != nil {
		pred := plan.hints.fold.pred
		testing.expect(t, query.conditional_has_fast_pred(pred))
		testing.expect_value(t, pred.pred_demand.mode, query.Demand_Mode.Partial)
		if len(pred.pred_ops) == 1 {
			op := pred.pred_ops[0]
			testing.expect_value(t, op.kind, query.Cond_Op_Kind.Compare)
			testing.expect_value(t, op.cmp.op, query.Compare_Op.Eq)
			testing.expect(t, steps_are(op.cmp.path, []tape.Step{tape.Name("x")}))
			iv, iok := query.as_i64(op.cmp.literal)
			testing.expect(t, iok && iv == 5)
		}
	}
	destroy_plan_prog(prog, &plan)

	// First_If with ordered comparison uses eval_pred fallback (no sql_nulls bytecode).
	prog, plan = plan_of(t, `first(for o in input { where o.x > 5; yield o })`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.First_If)
	testing.expect_value(t, plan.hints.fold.absent_on_empty, true)
	testing.expect(t, plan.hints.fold.pred != nil && !query.conditional_has_fast_pred(plan.hints.fold.pred))
	destroy_plan_prog(prog, &plan)
}

// ---- Projection and conditional hints

@(test)
projection_templates :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `for` comprehensions bind row-relative fields (not document-relative paths), so they
	// must never become projection templates and instead split per element.
	prog, plan := plan_of(t, `for r in input { yield { k1: r.a, k2: r.b.c } }`)
	pr := &plan.hints.projection
	testing.expect_value(t, pr.shape, query.Projection_Shape.None)
	destroy_plan_prog(prog, &plan)

	// `.Object` literals decline Projection_Template (sq omits absent keys rather than writing null).
	prog, plan = plan_of(t, `{ k1: input.a, k2: input.b }`)
	pr = &plan.hints.projection
	testing.expect_value(t, pr.shape, query.Projection_Shape.None)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input.a.b`)
	testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.Single)
	testing.expect_value(t, len(plan.hints.projection.fields), 1)
	if len(plan.hints.projection.fields) == 1 {
		testing.expect(t, steps_are(plan.hints.projection.fields[0].path, []tape.Step{tape.Name("a"), tape.Name("b")}))
	}
	destroy_plan_prog(prog, &plan)

	// Filtered comprehensions are not pure projections.
	prog, plan = plan_of(t, `for r in input { where r.a; yield { k: r.a } }`)
	testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.None)
	destroy_plan_prog(prog, &plan)

	// Computed values are not projections.
	prog, plan = plan_of(t, `{ k: input.a + 1 }`)
	testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.None)
	destroy_plan_prog(prog, &plan)

	// Fact-carrying values are not projections.
	prog, plan = plan_of(t, `for r in input { yield { k: r.a with { @comment: 'x' } } }`)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.None)
	destroy_plan_prog(prog, &plan)
}

@(test)
conditional_whole_bytecode :: proc(t: ^testing.T) {
	testkit.deadline(t)

	prog, plan := plan_of(t, `if input.x == 100 then input`)
	cw := &plan.hints.conditional
	testing.expect(t, cw.active)
	testing.expect(t, query.conditional_has_fast_pred(cw))
	testing.expect_value(t, cw.pred_demand.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(cw.pred_demand.paths, []tape.Step{tape.Name("x")}))
	testing.expect_value(t, len(cw.pred_ops), 1)
	if len(cw.pred_ops) == 1 {
		op := cw.pred_ops[0]
		testing.expect_value(t, op.kind, query.Cond_Op_Kind.Compare)
		testing.expect_value(t, op.cmp.op, query.Compare_Op.Eq)
		testing.expect_value(t, op.cmp.sql_nulls, false)
		testing.expect(t, steps_are(op.cmp.path, []tape.Step{tape.Name("x")}))
		iv, iok := query.as_i64(op.cmp.literal)
		testing.expect(t, iok && iv == 100)
	}
	destroy_plan_prog(prog, &plan)

	// Compound And/Or/Not with `==` non-string scalar literals and flipped operands (`!=` stays off fast path).
	prog, plan = plan_of(t, `if (input.a == 1 or input.b == true) and not 5 == input.c then input`)
	cw = &plan.hints.conditional
	testing.expect(t, cw.active)
	testing.expect(t, query.conditional_has_fast_pred(cw))
	testing.expect_value(t, len(cw.pred_ops), 6)
	if len(cw.pred_ops) >= 6 {
		// post-order: Compare(a), Compare(b), Or, Compare(c), Not, And
		testing.expect_value(t, cw.pred_ops[0].kind, query.Cond_Op_Kind.Compare)
		testing.expect_value(t, cw.pred_ops[1].kind, query.Cond_Op_Kind.Compare)
		testing.expect_value(t, cw.pred_ops[2].kind, query.Cond_Op_Kind.Or)
		testing.expect_value(t, cw.pred_ops[3].kind, query.Cond_Op_Kind.Compare)
		testing.expect_value(t, cw.pred_ops[3].cmp.op, query.Compare_Op.Eq)
		testing.expect_value(t, cw.pred_ops[4].kind, query.Cond_Op_Kind.Not)
		testing.expect_value(t, cw.pred_ops[5].kind, query.Cond_Op_Kind.And)
	}
	testing.expect(t, has_path(cw.pred_demand.paths, []tape.Step{tape.Name("a")}))
	testing.expect(t, has_path(cw.pred_demand.paths, []tape.Step{tape.Name("b")}))
	testing.expect(t, has_path(cw.pred_demand.paths, []tape.Step{tape.Name("c")}))
	destroy_plan_prog(prog, &plan)

	// Ordered comparisons and non-extractable predicates fall back to eval_pred with partial pred_demand.
	for src in ([]string{`if input.x > 100 then input`, `if input.a + 1 > 2 then input`}) {
		prog, plan = plan_of(t, src)
		cw = &plan.hints.conditional
		testing.expect(t, cw.active)
		testing.expect(t, !query.conditional_has_fast_pred(cw))
		testing.expect_value(t, cw.pred_demand.mode, query.Demand_Mode.Partial)
		destroy_plan_prog(prog, &plan)
	}
}

// ---- Split hint

@(test)
per_element_split_hints :: proc(t: ^testing.T) {
	testkit.deadline(t)

	prog, plan := plan_of(t, `for r in input.items { yield r.email }`)
	sp := &plan.hints.split
	testing.expect_value(t, sp.kind, query.Split_Kind.Stream)
	testing.expect(t, steps_are(sp.prefix, []tape.Step{tape.Name("items")}))
	testing.expect_value(t, sp.has_each, true)
	testing.expect_value(t, sp.each_demand.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(sp.each_demand.paths, []tape.Step{tape.Name("email")}))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input.items[*].email`)
	sp = &plan.hints.split
	testing.expect_value(t, sp.kind, query.Split_Kind.Stream)
	testing.expect(t, steps_are(sp.prefix, []tape.Step{tape.Name("items")}))
	testing.expect_value(t, sp.has_each, true)
	testing.expect_value(t, sp.each_demand.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(sp.each_demand.paths, []tape.Step{tape.Name("email")}))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `input.users[:10][*].email`)
	sp = &plan.hints.split
	testing.expect_value(t, sp.kind, query.Split_Kind.Stream)
	testing.expect(t, steps_are(sp.prefix, []tape.Step{tape.Name("users"), tape.Slice{lo = 0, hi = i32(10)}}))
	testing.expect(t, has_path(sp.each_demand.paths, []tape.Step{tape.Name("email")}))
	destroy_plan_prog(prog, &plan)

	// Per-element predicate demand is folded into each_demand.
	prog, plan = plan_of(t, `for r in input.items { where r.ok; yield r.email }`)
	sp = &plan.hints.split
	testing.expect_value(t, sp.kind, query.Split_Kind.Stream)
	testing.expect(t, has_path(sp.each_demand.paths, []tape.Step{tape.Name("ok")}))
	testing.expect(t, has_path(sp.each_demand.paths, []tape.Step{tape.Name("email")}))
	destroy_plan_prog(prog, &plan)

	// Ordering barriers cannot be split per element.
	prog, plan = plan_of(t, `for r in input.items { order by r.email; yield r }`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.None)
	destroy_plan_prog(prog, &plan)
}

// ---- Column predicates and algebraic grouping

@(test)
column_preds_and_column_agg :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Single-row framed `for o in [input]` emits column_preds.
	prog, plan := plan_of(t, `for o in [input] { where o.x == 100 and o.ok == true; yield o }`)
	testing.expect_value(t, len(plan.hints.column_preds), 2)
	if len(plan.hints.column_preds) == 2 {
		p0 := plan.hints.column_preds[0]
		testing.expect_value(t, p0.column, "x")
		testing.expect_value(t, p0.op, query.Compare_Op.Eq)
		iv, iok := query.as_i64(p0.literal)
		testing.expect(t, iok && iv == 100)
		p1 := plan.hints.column_preds[1]
		testing.expect_value(t, p1.column, "ok")
		testing.expect_value(t, p1.op, query.Compare_Op.Eq)
		testing.expect_value(t, p1.literal.kind, query.Kind.True)
	}
	destroy_plan_prog(prog, &plan)

	// Swapped equality operand keeps Eq.
	prog, plan = plan_of(t, `for o in [input] { where 100 == o.x; yield o }`)
	testing.expect_value(t, len(plan.hints.column_preds), 1)
	if len(plan.hints.column_preds) == 1 {
		testing.expect_value(t, plan.hints.column_preds[0].column, "x")
		testing.expect_value(t, plan.hints.column_preds[0].op, query.Compare_Op.Eq)
	}
	destroy_plan_prog(prog, &plan)

	// Whole-array `for o in input`, `let`/non-where clauses, `first`, nested `group`, and outer `input` refuse column_preds.
	for src in ([]string{
		`for o in input { where o.x == 100; yield o }`,
		`for o in [input] { let bad = 1 / 0; where o.x == 100; yield o }`,
		`first(for o in [input] { where o.x == 100; yield o })`,
		`for o in [input] { where o.x == 100; yield input.other }`,
		`for o in [input] { where o.x == 100; group o by k = o.y into rows { yield k } }`,
		`for o in [input] { where o.x > 100; yield o }`,
		`for o in [input] { where o.status == 'paid'; yield o }`,
	}) {
		prog, plan = plan_of(t, src)
		testing.expectf(t, len(plan.hints.column_preds) == 0, "expected no column_preds for %s", src)
		destroy_plan_prog(prog, &plan)
	}

	// Grouping does not emit column_agg hints and retains "group" serial_why.
	prog, plan = plan_of(t, `group o in input by k = o.region into rows { yield { k, n: count(rows), s: sum(rows[*].amount) } }`)
	testing.expect_value(t, plan.hints.column_agg.active, false)
	testing.expect(t, has_serial(&plan, "group"))
	destroy_plan_prog(prog, &plan)
}

// ---- Residual metadata, invalid inputs, and allocation cleanup

@(test)
residual_metadata_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	empty_plan := sq.analyze_plan(nil, context.allocator)
	testing.expect_value(t, empty_plan.main.mode, query.Demand_Mode.None)
	query.destroy_plan(&empty_plan)

	prog, plan := plan_of(t, `for r in input.items { yield r.email }`)
	info := sq.program_extract_each_subprog(prog, &plan)
	testing.expect(t, info.loop != nil)
	testing.expect(t, info.pattern != nil && info.pattern.kind == .Bind && info.pattern.slot >= 0)
	testing.expect(t, info.expr != nil)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `for o in input { where o.x > 5; yield o }`)
	info = sq.program_extract_each_subprog(prog, &plan)
	testing.expect(t, info.loop != nil)
	testing.expect(t, info.predicate != nil)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `if input.x > 1 then input`)
	info = sq.program_extract_each_subprog(prog, &plan)
	testing.expect(t, info.loop == nil)
	testing.expect(t, info.predicate != nil)
	destroy_plan_prog(prog, &plan)
}

@(test)
plans_destroy_without_leaks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	sources := []string{
		`input.a.b`,
		`input.users[:10][*].email`,
		`for r in input.items { yield r.id }`,
		`for r in input { yield { k1: r.a, k2: r.b.c } }`,
		`first(for o in input { where o.x > 5; yield o })`,
		`count(for o in input { where o.x > 5; yield o })`,
		`count(input)`,
		`sum(input[*].amt)`,
		`avg(input.items[*].amt)`,
		`input[2]`,
		`first(input)`,
		`last(input)`,
		`input.items[*].email`,
		`for o in input { where o.status == 'paid' and o.x > 100; yield o }`,
		`group o in input by k = o.region into rows { yield { k, n: count(rows), s: sum(rows[*].amount) } }`,
		`for o in input { where o.status == 'paid'; group o by k = o.region into rows { yield { k, n: count(rows), s: sum(rows[*].amount) } } }`,
		`source customers = 'customers.csv'; customers[0].name`,
		`source remote = csv('remote.csv'); sources.remote[*].id`,
		`search(raw(input), ~r/^#/m)`,
		`for r in input { where (r.a == 1 or r.b) and not 5 < r.c; yield r }`,
		`update { set input.title = 'x' }`,
		`check { assert input.ok }`,
	}
	for src in sources {
		prog, errs := sq.compile(src, {}, context.allocator)
		testing.expectf(t, len(errs) == 0 && prog != nil, "compile failed for %s", src)
		if len(errs) > 0 {
			sq.destroy_errors(errs, context.allocator)
			continue
		}
		plan := sq.analyze_plan(prog, alloc)
		query.destroy_plan(&plan)
		sq.destroy_program(prog)
	}
	testing.expectf(t, len(track.allocation_map) == 0, "plan allocations leaked: %d", len(track.allocation_map))
	testing.expectf(t, len(track.bad_free_array) == 0, "plan bad frees: %d", len(track.bad_free_array))
}

// ---- Review regression: computed keys, spreads, split/conditional, folds, residual

@(test)
review_fixes_planner_hints_and_residual :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Computed object keys demand the key expression's input paths.
	prog, plan := plan_of(t, `{ [input.k]: 1 }`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("k")}))
	destroy_plan_prog(prog, &plan)

	// Spreads and computed keys refuse projection templates.
	prog, plan = plan_of(t, `{ ...input, a: input.a }`)
	testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.None)
	destroy_plan_prog(prog, &plan)
	prog, plan = plan_of(t, `{ [input.k]: input.a }`)
	testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.None)
	destroy_plan_prog(prog, &plan)
	prog, plan = plan_of(t, `for r in input { yield { ...r } }`)
	testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.None)
	destroy_plan_prog(prog, &plan)

	// Root-array for comprehensions split over bare `input` and never emit the
	// single-record Conditional_Whole hint.
	prog, plan = plan_of(t, `for r in input { where r.ok; yield { a: r.a } }`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.Stream)
	testing.expect_value(t, len(plan.hints.split.prefix), 0)
	testing.expect(t, plan.hints.split.has_each)
	testing.expect(t, !plan.hints.conditional.active)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `for r in input { where r.x > 1; yield r }`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.Stream)
	testing.expect_value(t, len(plan.hints.split.prefix), 0)
	testing.expect(t, !plan.hints.conditional.active)
	destroy_plan_prog(prog, &plan)

	// Splits are refused when the where/body references outer `input`.
	prog, plan = plan_of(t, `for r in input.items { where input.flag; yield r.email }`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.None)
	destroy_plan_prog(prog, &plan)
	prog, plan = plan_of(t, `for r in input.items { yield { x: input.other } }`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.None)
	destroy_plan_prog(prog, &plan)
	prog, plan = plan_of(t, `for r in input.a[2][:5] { yield r }`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.Stream)
	destroy_plan_prog(prog, &plan)
	prog, plan = plan_of(t, `for r in input[-1] { yield r }`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.None)
	destroy_plan_prog(prog, &plan)

	// Slurp folds recognize the `inputs` host sequence and mark them slurp-only.
	prog, plan = plan_of(t, `count(inputs)`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Count)
	testing.expect_value(t, plan.hints.fold.source, query.Fold_Source.Records)
	testing.expect(t, plan.hints.fold.slurp_only)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `count(input)`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.Count)
	testing.expect(t, !plan.hints.fold.slurp_only)
	destroy_plan_prog(prog, &plan)

	// First_If strips the `first` serial why; group keeps `group`.
	prog, plan = plan_of(t, `first(for o in input { where o.id == 1; yield o })`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.First_If)
	testing.expect(t, !has_serial(&plan, "first"))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `group o in input by k = o.region into rows { yield { k, n: count(rows) } }`)
	testing.expect_value(t, plan.hints.column_agg.active, false)
	testing.expect(t, has_serial(&plan, "group"))
	destroy_plan_prog(prog, &plan)

	// Projection chains evaluate the postfix AST chain directly from the matched `.Projection` stop node.
	prog, plan = plan_of(t, `input.items[*].email`)
	info := sq.program_extract_each_subprog(prog, &plan)
	testing.expect(t, info.expr != nil && info.proj_stop != nil && info.proj_stop.kind == .Projection)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	elem, ok := build_json_input(&h, `{"email":"a@x"}`)
	testing.expect(t, ok)
	if ok {
		sink: Test_Sink
		st := sq.residual_eval_each(prog, &info, &h, elem, sq.Eval_Options{}, test_sink, &sink)
		testing.expect_value(t, st, query.Status.Ok)
		testing.expect_value(t, len(sink.vals), 1)
		if len(sink.vals) == 1 {
			testing.expect_value(t, query.text_of(sink.vals[0]), "a@x")
			query.release(&h, sink.vals[0])
		}
		delete(sink.vals)
		query.release(&h, elem)
	}
	destroy_plan_prog(prog, &plan)

	// Non-for select folds emit the selected element directly.
	for src in ([]string{`input.items[0]`, `first(input.items)`, `last(input.items)`}) {
		prog, plan = plan_of(t, src)
		info = sq.program_extract_each_subprog(prog, &plan)
		testing.expectf(t, info.identity_emit, "identity_emit for %s", src)
		elem, ok = build_json_input(&h, `42`)
		testing.expect(t, ok)
		if ok {
			sink: Test_Sink
			st := sq.residual_eval_each(prog, &info, &h, elem, sq.Eval_Options{}, test_sink, &sink)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(sink.vals), 1)
			if len(sink.vals) == 1 {
				iv, iok := query.as_i64(sink.vals[0])
				testing.expect(t, iok && iv == 42)
				query.release(&h, sink.vals[0])
			}
			delete(sink.vals)
			query.release(&h, elem)
		}
		destroy_plan_prog(prog, &plan)
	}

	// Conditional_Whole single-record guard evaluates predicates directly on elem
	// and never unwraps array elements.
	prog, plan = plan_of(t, `if input.x > 1 then input`)
	info = sq.program_extract_each_subprog(prog, &plan)
	testing.expect(t, info.predicate != nil)
	match_elem, mok := build_json_input(&h, `{"x":5}`)
	testing.expect(t, mok)
	if mok {
		matched, mst := sq.residual_eval_pred(prog, &info, &h, match_elem, sq.Eval_Options{})
		testing.expect_value(t, mst, query.Status.Ok)
		testing.expect(t, matched)
		query.release(&h, match_elem)
	}
	arr_elem, aok := build_json_input(&h, `[{"x":5}]`)
	testing.expect(t, aok)
	if aok {
		matched, _ := sq.residual_eval_pred(prog, &info, &h, arr_elem, sq.Eval_Options{})
		testing.expect(t, !matched)
		query.release(&h, arr_elem)
	}
	destroy_plan_prog(prog, &plan)
}

@(test)
review_round2_residual_alias_and_optional_suffix :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Top-level let alias passed to `first`/`count` keeps the loop metadata.
	prog, plan := plan_of(t, `let xs = for o in input { where o.x > 5; yield o }; first(xs)`)
	info := sq.program_extract_each_subprog(prog, &plan)
	testing.expect(t, info.loop != nil)
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `let xs = for o in input { where o.x > 5; yield o }; count(xs)`)
	info = sq.program_extract_each_subprog(prog, &plan)
	testing.expect(t, info.loop != nil)
	destroy_plan_prog(prog, &plan)

	// Optional suffix steps preserve per-step optionality.
	prog, plan = plan_of(t, `input.items[*]?.email`)
	info = sq.program_extract_each_subprog(prog, &plan)
	testing.expect(t, info.expr != nil && info.expr.kind == .Opt_Member && info.proj_stop != nil && info.proj_stop.kind == .Projection)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	scalar_elem, sok := build_json_input(&h, `42`)
	testing.expect(t, sok)
	if sok {
		sink: Test_Sink
		st := sq.residual_eval_each(prog, &info, &h, scalar_elem, sq.Eval_Options{}, test_sink, &sink)
		testing.expect_value(t, st, query.Status.Ok)
		testing.expect_value(t, len(sink.vals), 0)
		delete(sink.vals)
		query.release(&h, scalar_elem)
	}
	obj_elem, ook := build_json_input(&h, `{"email":"a@x"}`)
	testing.expect(t, ook)
	if ook {
		sink: Test_Sink
		st := sq.residual_eval_each(prog, &info, &h, obj_elem, sq.Eval_Options{}, test_sink, &sink)
		testing.expect_value(t, st, query.Status.Ok)
		testing.expect_value(t, len(sink.vals), 1)
		if len(sink.vals) == 1 {
			testing.expect_value(t, query.text_of(sink.vals[0]), "a@x")
			query.release(&h, sink.vals[0])
		}
		delete(sink.vals)
		query.release(&h, obj_elem)
	}
	destroy_plan_prog(prog, &plan)
}

@(test)
deep_nesting_plan_analysis_stays_bounded :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Compile a deeply nested expression with a raised compile cap, then ensure
	// planner/hint walkers degrade gracefully instead of overflowing the stack.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< 300 { strings.write_byte(&sb, '(') }
	strings.write_string(&sb, "input")
	for _ in 0 ..< 300 { strings.write_byte(&sb, ')') }
	src := strings.to_string(sb)
	prog, errs := sq.compile(src, {max_depth = 512}, context.allocator)
	if len(errs) > 0 {
		sq.destroy_errors(errs, context.allocator)
		testing.expect(t, false, "deep parens should compile under raised max_depth")
		return
	}
	defer sq.destroy_program(prog)
	plan := sq.analyze_plan(prog, context.allocator)
	query.destroy_plan(&plan)
}

@(test)
array_literal_source_preserves_partial_demand :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Wrapping `input` in a single-item array literal preserves partial column demand.
	prog, plan := plan_of(t, `for r in [input] { where r.qty > 5000 and r.ok; yield { id: r.id, code: r.code, qty: r.qty } }`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("qty")}))
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("ok")}))
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("id")}))
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("code")}))
	destroy_plan_prog(prog, &plan)

	// Spread items stay conservative (whole demand).
	prog, plan = plan_of(t, `for r in [input, ...input.extra] { yield r.id }`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
	destroy_plan_prog(prog, &plan)

	// Leading `Slice` steps on an array literal strip the slice before peeling the element step.
	prog, plan = plan_of(t, `([input])[0:1][0].id`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("id")}))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `for r in ([input])[:1] { yield r.id }`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("id")}))
	destroy_plan_prog(prog, &plan)
}

@(test)
planner_soundness_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `.Fact`/`.Attr` does not forward downstream steps into its base.
	prog, plan := plan_of(t, `input.a.@comment[0]`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect_value(t, plan.main.facts, true)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("a")}))
	testing.expect(t, !has_path(plan.main.paths, []tape.Step{tape.Name("a"), tape.Index(0)}))
	destroy_plan_prog(prog, &plan)

	// Pattern checks demand non-binding literal fields as well as bound slots.
	prog, plan = plan_of(t, `for { a: 1, b: x } in input { yield x }`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.All{}, tape.Name("a")}))
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.All{}, tape.Name("b")}))
	destroy_plan_prog(prog, &plan)

	// Lateral joins propagate downstream join demand back to earlier joins.
	prog, plan = plan_of(t, `for o in input { join a in o.as on true; join b in a.bs on true; yield b.id }`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.All{}, tape.Name("as"), tape.All{}, tape.Name("bs"), tape.All{}, tape.Name("id")}))
	destroy_plan_prog(prog, &plan)

	// `type(input.a)` requests facts to preserve YAML/TOML temporal types.
	prog, plan = plan_of(t, `type(input.a)`)
	testing.expect_value(t, plan.main.facts, true)
	destroy_plan_prog(prog, &plan)

	// Non-fold `inputs` queries record SERIAL_WHY_INPUTS.
	prog, plan = plan_of(t, `for o in inputs { yield o.id }`)
	testing.expect(t, has_serial(&plan, query.SERIAL_WHY_INPUTS))
	destroy_plan_prog(prog, &plan)

	// `input: T` forces whole demand and suppresses bypass hints.
	prog, plan = plan_of(t, `input: int; input.a`)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
	testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.None)
	destroy_plan_prog(prog, &plan)

	// Split hints decline when a top-level `let` alias or `def` references outer `input`.
	prog, plan = plan_of(t, `let flag = input.flag; for r in input.items { where flag; yield r.email }`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.None)
	destroy_plan_prog(prog, &plan)
	prog, plan = plan_of(t, `def other() = input.other; for r in input.items { yield other() }`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.None)
	destroy_plan_prog(prog, &plan)

	// Identity projection `input.logs[*]` sets `has_each = false` (enables fast_json_each).
	prog, plan = plan_of(t, `input.logs[*]`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.Stream)
	testing.expect_value(t, plan.hints.split.has_each, false)
	destroy_plan_prog(prog, &plan)

	// Deep projection chains (>8 steps) split cleanly and evaluate via direct AST chain walking.
	prog, plan = plan_of(t, `input.a[*].b.c.d.e.f.g.h.i.j`)
	testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.Stream)
	testing.expect_value(t, plan.hints.split.has_each, true)
	deep_info := sq.program_extract_each_subprog(prog, &plan)
	testing.expect(t, deep_info.expr != nil && deep_info.proj_stop != nil && deep_info.proj_stop.kind == .Projection)
	{
		dh: query.Heap
		query.heap_init(&dh, context.allocator)
		defer query.heap_destroy(&dh)
		delem, dok := build_json_input(&dh, `{"b":{"c":{"d":{"e":{"f":{"g":{"h":{"i":{"j":99}}}}}}}}}`)
		testing.expect(t, dok)
		if dok {
			dsink: Test_Sink
			dst := sq.residual_eval_each(prog, &deep_info, &dh, delem, sq.Eval_Options{}, test_sink, &dsink)
			testing.expect_value(t, dst, query.Status.Ok)
			testing.expect_value(t, len(dsink.vals), 1)
			if len(dsink.vals) == 1 {
				iv, iok := query.as_i64(dsink.vals[0])
				testing.expect(t, iok && iv == 99)
				query.release(&dh, dsink.vals[0])
			}
			delete(dsink.vals)
			query.release(&dh, delem)
		}
	}
	destroy_plan_prog(prog, &plan)

	// P0-3: Fold hints decline when for body/where references outer `input` (directly or via let alias).
	for src in ([]string{
		`count(for o in input.items { where o.score > input.limit; yield o })`,
		`let t = input.limit; first(for o in input.items { where o.score > t; yield o })`,
		`sum(for o in input.items { where o.score > input.limit; yield o.score })`,
	}) {
		prog, plan = plan_of(t, src)
		testing.expectf(t, plan.hints.fold.kind == query.Fold_Kind.None, "expected no fold for outer-input query %s", src)
		destroy_plan_prog(prog, &plan)
	}

	// P0-4: `inputs[0]` and `inputs?[0]` apply element-wise to each record and never emit First/Index folds.
	for src in ([]string{`inputs[0]`, `inputs?[0]`, `inputs[2]`}) {
		prog, plan = plan_of(t, src)
		testing.expectf(t, plan.hints.fold.kind == query.Fold_Kind.None, "expected no fold for %s", src)
		destroy_plan_prog(prog, &plan)
	}
	prog, plan = plan_of(t, `first(inputs)`)
	testing.expect_value(t, plan.hints.fold.kind, query.Fold_Kind.First)
	testing.expect(t, plan.hints.fold.slurp_only)
	destroy_plan_prog(prog, &plan)

	// P1-6: raw-only rejects `inputs`, 0-arg `loc()`, and 0-arg `source_format()`.
	for src in ([]string{
		`[count(search(raw(input), ~r/x/)), count(inputs)]`,
		`{ m: count(search(raw(input), ~r/x/)), l: loc() }`,
		`{ m: count(search(raw(input), ~r/x/)), f: source_format() }`,
	}) {
		prog, plan = plan_of(t, src)
		testing.expectf(t, !sq.program_raw_only(prog), "expected raw_only=false for %s", src)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
		testing.expect_value(t, plan.main.facts, true)
		destroy_plan_prog(prog, &plan)
	}

	// P1-7: bare `sources` widens all aux demands to `.Whole`; typed/unused `let` inside for/group captures demand.
	prog, plan = plan_of(t, `source a = 'a.json'; let s = sources; [a.x, s]`)
	testing.expect_value(t, len(plan.aux), 1)
	if len(plan.aux) == 1 {
		testing.expect_value(t, plan.aux[0].demand.mode, query.Demand_Mode.Whole)
	}
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `for r in input.items { let x: int = r.a; yield r.b }`)
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("items"), tape.All{}, tape.Name("a")}))
	testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("items"), tape.All{}, tape.Name("b")}))
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `for r in input.items { let unused = sources.extra.k; yield r.b }`)
	testing.expect_value(t, len(plan.aux), 1)
	if len(plan.aux) == 1 {
		testing.expect_value(t, plan.aux[0].name, "extra")
		testing.expect(t, has_path(plan.aux[0].demand.paths, []tape.Step{tape.Name("k")}))
	}
	destroy_plan_prog(prog, &plan)

	prog, plan = plan_of(t, `group r in input by k = r.k into rows { let unused = sources.extra.k; yield k }`)
	testing.expect_value(t, len(plan.aux), 1)
	if len(plan.aux) == 1 {
		testing.expect_value(t, plan.aux[0].name, "extra")
		testing.expect(t, has_path(plan.aux[0].demand.paths, []tape.Step{tape.Name("k")}))
	}
	destroy_plan_prog(prog, &plan)

	// P1-9: embed provider scans `args.<name>` / `args["name"]`, sets `uses_facts` cheaply,
	// and composes `.Exists` demand for direct paths when `out_need.mode == .None`.
	prov := sq.embed_provider()
	{
		res, cerr := prov.compile({src = `input.x > args.min and args["max"] > args.min`, allocator = context.allocator})
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer {
			prov.destroy(res.handle, context.allocator)
			for v in res.referenced_vars { delete(v, context.allocator) }
			delete(res.referenced_vars, context.allocator)
		}
		testing.expect_value(t, res.uses_facts, false)
		testing.expect_value(t, len(res.referenced_vars), 2)
		if len(res.referenced_vars) == 2 {
			testing.expect_value(t, res.referenced_vars[0], "min")
			testing.expect_value(t, res.referenced_vars[1], "max")
		}
	}
	{
		res, cerr := prov.compile({src = `input.a.@comment`, allocator = context.allocator})
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer {
			prov.destroy(res.handle, context.allocator)
			for v in res.referenced_vars { delete(v, context.allocator) }
			delete(res.referenced_vars, context.allocator)
		}
		testing.expect_value(t, res.uses_facts, true)
	}
	{
		res, cerr := prov.compile({src = `input.a.b`, allocator = context.allocator})
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer {
			prov.destroy(res.handle, context.allocator)
			for v in res.referenced_vars { delete(v, context.allocator) }
			delete(res.referenced_vars, context.allocator)
		}
		ep, ok := prov.compose_plan(res.handle, {mode = .None}, nil, context.allocator)
		testing.expect(t, ok)
		defer query.destroy_plan(&ep)
		testing.expect_value(t, ep.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, path_with_grain(ep.main.paths, []tape.Step{tape.Name("a"), tape.Name("b")}, .Exists))
	}
}

@(test)
demand_source_path_format_hint_call_map_and_destructuring_let :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Bug #3: `source owners = 'owners.csv'` and `source people = csv('owners.csv')` populate path & format_hint.
	{
		prog, plan := plan_of(t, `source owners = 'owners.csv'; source people = csv('people.csv'); [owners[0].id, people[0].name]`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, len(plan.aux), 2)
		if len(plan.aux) == 2 {
			testing.expect_value(t, plan.aux[0].name, "owners")
			testing.expect_value(t, plan.aux[0].path, "owners.csv")
			testing.expect_value(t, plan.aux[0].format_hint, "")
			testing.expect_value(t, plan.aux[0].is_uri, true)
			testing.expect_value(t, plan.aux[1].name, "people")
			testing.expect_value(t, plan.aux[1].path, "people.csv")
			testing.expect_value(t, plan.aux[1].format_hint, "csv")
			testing.expect_value(t, plan.aux[1].is_uri, false)
		}
	}

	// Auto-mapped calls propagate partial element demand cleanly (builtin and def, any arg index).
	{
		prog, plan := plan_of(t, `trim(input.items[*].name)`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("items"), tape.All{}, tape.Name("name")}))
	}
	{
		prog, plan := plan_of(t, `def label(p, u) = p + u.name; label('hi:', input.items[*])`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("items"), tape.All{}, tape.Name("name")}))
	}

	// Destructuring `let` lifts only demanded fields into partial demand.
	{
		prog, plan := plan_of(t, `let { host, port } = input.db; host`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("db"), tape.Name("host")}))
	}
}

@(test)
header_where_matches_body_where_plan_and_pushdown :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `for r in input where r.status >= 400 { yield r.id }` gets the exact same partial demand,
	// split/Each plan, and scan predicate pushdown as body `where`.
	{
		p_hdr, pl_hdr := plan_of(t, `for r in input where r.status >= 400 { yield r.id }`)
		defer destroy_plan_prog(p_hdr, &pl_hdr)
		p_body, pl_body := plan_of(t, `for r in input { where r.status >= 400; yield r.id }`)
		defer destroy_plan_prog(p_body, &pl_body)

		testing.expect_value(t, pl_hdr.main.mode, pl_body.main.mode)
		testing.expect_value(t, pl_hdr.main.mode, query.Demand_Mode.Partial)
		testing.expect_value(t, len(pl_hdr.main.paths), len(pl_body.main.paths))
		testing.expect(t, has_path(pl_hdr.main.paths, []tape.Step{tape.All{}, tape.Name("status")}))
		testing.expect(t, has_path(pl_hdr.main.paths, []tape.Step{tape.All{}, tape.Name("id")}))

		testing.expect_value(t, pl_hdr.hints.split.kind, pl_body.hints.split.kind)
		testing.expect_value(t, pl_hdr.hints.split.kind, query.Split_Kind.Stream)
		testing.expect_value(t, pl_hdr.hints.split.has_each, pl_body.hints.split.has_each)
		testing.expect_value(t, pl_hdr.hints.split.each_demand.mode, pl_body.hints.split.each_demand.mode)
		testing.expect_value(t, len(pl_hdr.hints.split.each_demand.paths), len(pl_body.hints.split.each_demand.paths))
		testing.expect(t, has_path(pl_hdr.hints.split.each_demand.paths, []tape.Step{tape.Name("status")}))
		testing.expect(t, has_path(pl_hdr.hints.split.each_demand.paths, []tape.Step{tape.Name("id")}))

		info_hdr := sq.program_extract_each_subprog(p_hdr, &pl_hdr)
		info_body := sq.program_extract_each_subprog(p_body, &pl_body)
		testing.expect(t, info_hdr.loop != nil && info_body.loop != nil)
		testing.expect(t, info_hdr.pattern != nil && info_body.pattern != nil)
		testing.expect_value(t, info_hdr.pattern.slot, info_body.pattern.slot)
	}

	// Single-row framed `for o in [input] where ...` emits identical `column_preds` pushdown.
	{
		p_hdr, pl_hdr := plan_of(t, `for o in [input] where o.x == 100 and o.ok == true { yield o.id }`)
		defer destroy_plan_prog(p_hdr, &pl_hdr)
		p_body, pl_body := plan_of(t, `for o in [input] { where o.x == 100 and o.ok == true; yield o.id }`)
		defer destroy_plan_prog(p_body, &pl_body)

		testing.expect_value(t, len(pl_hdr.hints.column_preds), len(pl_body.hints.column_preds))
		testing.expect_value(t, len(pl_hdr.hints.column_preds), 2)
		if len(pl_hdr.hints.column_preds) == 2 && len(pl_body.hints.column_preds) == 2 {
			for i in 0 ..< 2 {
				testing.expect_value(t, pl_hdr.hints.column_preds[i].column, pl_body.hints.column_preds[i].column)
				testing.expect_value(t, pl_hdr.hints.column_preds[i].op, pl_body.hints.column_preds[i].op)
			}
		}
	}

	// Fold `First_If` pushdown works identically with header `where`.
	{
		p_hdr, pl_hdr := plan_of(t, `first(for o in input where o.x == 5 { yield o })`)
		defer destroy_plan_prog(p_hdr, &pl_hdr)
		p_body, pl_body := plan_of(t, `first(for o in input { where o.x == 5; yield o })`)
		defer destroy_plan_prog(p_body, &pl_body)

		testing.expect_value(t, pl_hdr.hints.fold.kind, pl_body.hints.fold.kind)
		testing.expect_value(t, pl_hdr.hints.fold.kind, query.Fold_Kind.First_If)
		testing.expect(t, pl_hdr.hints.fold.pred != nil && query.conditional_has_fast_pred(pl_hdr.hints.fold.pred))
		testing.expect_value(t, len(pl_hdr.hints.fold.pred.pred_ops), len(pl_body.hints.fold.pred.pred_ops))
	}

	// Inline object `input: { ... }` forces whole demand and suppresses bypass hints.
	{
		p_in, pl_in := plan_of(t, `shape Svc { name: string } input: { services: [Svc] }; input.services`)
		defer destroy_plan_prog(p_in, &pl_in)
		testing.expect_value(t, pl_in.main.mode, query.Demand_Mode.Whole)
		testing.expect_value(t, pl_in.hints.projection.shape, query.Projection_Shape.None)
	}

	// Top-level `let` inside `check { ... }` propagates aux source demand.
	{
		p_chk, pl_chk := plan_of(t, `source ref = 'ref.json'; check { let lim = ref.max_r; assert input.r <= lim }`)
		defer destroy_plan_prog(p_chk, &pl_chk)
		testing.expect_value(t, len(pl_chk.aux), 1)
		if len(pl_chk.aux) == 1 {
			testing.expect_value(t, pl_chk.aux[0].name, "ref")
			testing.expect(t, pl_chk.aux[0].demand.mode != .None)
			testing.expect(t, has_path(pl_chk.aux[0].demand.paths, []tape.Step{tape.Name("max_r")}))
		}
	}
}

@(test)
typed_unused_def_params_and_mapped_facts_demand :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Typed `def` parameter demands the whole object, not just fields read by the body.
	{
		prog, plan := plan_of(t, `shape User { name: string, age: int } def get_name(u: User) = u.name; get_name(input)`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
	}
	{
		prog, plan := plan_of(t, `shape User { name: string, age: int } def get_name(u: User) = u.name; get_name(input.users[*])`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, path_with_grain(plan.main.paths, []tape.Step{tape.Name("users"), tape.All{}}, .Whole))
		testing.expect(t, !has_path(plan.main.paths, []tape.Step{tape.Name("users"), tape.All{}, tape.Name("name")}))
	}

	// Unused typed, value, and array-to-seq arguments are still demanded; unused lazy seq args are not.
	{
		prog, plan := plan_of(t, `def f(x: int) = 1; f(input.x)`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("x")}))
	}
	{
		prog, plan := plan_of(t, `def f(x) = 1; f(input.x)`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("x")}))
	}
	{
		prog, plan := plan_of(t, `def f(xs: seq) = 1; f(input.xs)`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("xs")}))
	}
	{
		prog, plan := plan_of(t, `def f(xs: seq) = 1; f(input.xs[*])`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.None)
	}
	{
		prog, plan := plan_of(t, `def f(a, b: int) = a; f(input.items[*], input.n)`)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("n")}))
	}

	// Auto-mapped `.Needs_Facts` builtins propagate `facts = true` to non-mapped source arguments.
	for src in ([?]string{
		`source other = 'other.yaml'; fact(sources.other.node, input.keys[*])`,
		`source other = 'other.yaml'; copy_facts(input.targets[*], sources.other.src)`,
	}) {
		prog, plan := plan_of(t, src)
		defer destroy_plan_prog(prog, &plan)
		testing.expect_value(t, len(plan.aux), 1)
		if len(plan.aux) == 1 {
			testing.expect_value(t, plan.aux[0].name, "other")
			testing.expect_value(t, plan.aux[0].demand.facts, true)
		}
	}
	// G116-F02: top-level host-input let suppresses split; G116-F01: `!=` emits no column preds; G109-F01: whole `args` exposes visible vars.
	{ p, pl := plan_of(t, `let a = input.items; for x in a { yield x }`); testing.expect_value(t, pl.hints.split.kind, query.Split_Kind.None); destroy_plan_prog(p, &pl) }
	{ p, pl := plan_of(t, `for r in input { where r.a != 1; yield r }`); testing.expect_value(t, len(pl.hints.column_preds), 0); destroy_plan_prog(p, &pl) }
	{ res, cerr := sq.embed_provider().compile({src = `[args, args.min]`, visible_vars = []string{"min", "other"}, allocator = context.allocator}); testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None); testing.expect_value(t, len(res.referenced_vars), 2); sq.embed_provider().destroy(res.handle, context.allocator); for v in res.referenced_vars { delete(v, context.allocator) }; delete(res.referenced_vars, context.allocator) }
}
