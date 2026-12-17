package jq_tests

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
analyze_src :: proc(t: ^testing.T, src: string, opts := jq.Analyze_Options{}) -> (^jq.Program, jq.Plan) {
	prog, errs := jq.compile(src)
	testing.expectf(t, len(errs) == 0, "compile %q failed: %v", src, errs)
	return prog, jq.analyze(prog, opts)
}

@(private)
has_path :: proc(s: ^query.Source_Demand, want_steps: []tape.Step, want_grain := tape.Grain.Whole, want_limit := 0) -> bool {
	if s == nil { return false }
	for p in s.paths {
		if p.grain == want_grain && p.limit == want_limit && tape.steps_equal(p.steps, want_steps) { return true }
	}
	return false
}

@(test)
plan_demand_paths_grains_and_limits :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	Path_Expect :: struct {
		steps: []tape.Step,
		grain: tape.Grain,
		limit: int,
	}
	Demand_Case :: struct {
		src:        string,
		opts:       jq.Analyze_Options,
		mode:       query.Demand_Mode,
		reason:     query.Whole_Reason,
		path_count: int, // >0 to assert exact count
		paths:      []Path_Expect,
	}
	for tc in ([?]Demand_Case{
		{src = `42`, mode = .None},
		{src = `{a: .user.name, b: .scores[0]}`, mode = .Partial, path_count = 2, paths = {
			{{tape.Name("user"), tape.Name("name")}, .Whole, 0},
			{{tape.Name("scores"), tape.Index(0)}, .Whole, 0},
		}},
		{src = `(.a | type), (.b | length), (.c | keys), has("d")`, mode = .Partial, paths = {
			{{tape.Name("a")}, .Exists, 0}, {{tape.Name("b")}, .Keys, 0},
			{{tape.Name("c")}, .Keys, 0}, {{tape.Name("d")}, .Exists, 0},
		}},
		{src = `. as $r | $r.x + $r.y`, mode = .Partial, path_count = 2, paths = {
			{{tape.Name("x")}, .Whole, 0}, {{tape.Name("y")}, .Whole, 0},
		}},
		{src = `. as {a: $x, b: [$y]} | $x + $y`, mode = .Partial, paths = {
			{{tape.Name("a")}, .Whole, 0}, {{tape.Name("b"), tape.Index(0)}, .Whole, 0},
		}},
		{src = `first(.items[].id)`, mode = .Partial, paths = {
			{{tape.Name("items"), tape.All{limit = 1}, tape.Name("id")}, .Whole, 1},
		}},
		{src = `first(.items[] | select(.ok) | .id)`, mode = .Partial, paths = {
			{{tape.Name("items"), tape.All{}, tape.Name("id")}, .Whole, 0},
			{{tape.Name("items"), tape.All{}, tape.Name("ok")}, .Exists, 0},
		}},
		{src = `reduce .items[] as $x (0; . + $x.price)`, mode = .Partial, paths = {
			{{tape.Name("items"), tape.All{}, tape.Name("price")}, .Whole, 0},
		}},
		{src = `def pick_id: .id; .items | map(pick_id)`, mode = .Partial, paths = {
			{{tape.Name("items"), tape.All{}, tape.Name("id")}, .Whole, 0},
		}},
		{src = `.[]`, mode = .Whole, reason = .All_Steps_Only},
		{src = `.logs[] | select(.status == 500) | {id, ts, level, msg}`, mode = .Whole, reason = .Too_Wide},
		{src = `.logs[] | select(.status == 500) | .id`, mode = .Partial},
		{src = `.statuses[] | {id, text, name: .user.name, count: .retweet_count, lang}`, mode = .Partial},
		{src = `.items[] | {a: (.a | length), b, c, d, e}`, mode = .Partial},
		{src = `.a`, opts = {stream = true}, mode = .Whole, reason = .Stream_Mode},
	}) {
		prog, plan := analyze_src(t, tc.src, tc.opts)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		s := &plan.main
		testing.expectf(t, s.mode == tc.mode, "%q: mode=%v want %v", tc.src, s.mode, tc.mode)
		if tc.mode == .Whole { testing.expect_value(t, s.reason, tc.reason) }
		if tc.path_count > 0 { testing.expect_value(t, len(s.paths), tc.path_count) }
		for pe in tc.paths {
			testing.expectf(t, has_path(s, pe.steps, pe.grain, pe.limit), "%q: missing expected path", tc.src)
		}
	}
}

@(test)
plan_sources_serial_hints_and_explain :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// `-n` (`null_input`) and `-s` (`slurp`) sources + serial flags.
	{
		prog, plan := analyze_src(t, `[inputs | .id]`, {null_input = true})
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.None)
		testing.expect_value(t, plan.sources[.Inputs].mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&plan.sources[.Inputs], {tape.Name("id")}, .Whole))
		testing.expect(t, .Inputs in plan.serial)
	}
	{
		prog, plan := analyze_src(t, `map(.price) | add`, {slurp = true})
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expect_value(t, plan.sources[.Slurp].mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&plan.sources[.Slurp], {tape.Name("price")}, .Whole))
	}
	for sc in ([?]struct{ src: string, want: type_of(jq.Plan{}.serial) }{
		{`def f: if . > 0 then (. - 1 | f) else . end; input_filename, (debug | halt)`, {.Position, .Messages, .Halts}},
		{`def f: if . > 0 then (. - 1 | f) else . end; f`, {.Recurses}},
	}) {
		prog, plan := analyze_src(t, sc.src)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expect(t, sc.want <= plan.serial, sc.src)
	}

	// Hint 1: Per_Element_Split (Stream, Collect, Length, Reduce, multi-stage pipe).
	Split_Case :: struct {
		src:       string,
		kind:      query.Split_Kind,
		prefix:    []tape.Step,
		has_each:  bool,
		has_tail:  bool,
		want_body: bool,
		demands:   []struct{ name: string, grain: tape.Grain },
	}
	for tc in ([?]Split_Case{
		{`.items[] | .id`, .Stream, {tape.Name("items")}, true, false, true, {{"id", .Whole}}},
		{`[.items[] | .val] | add`, .Collect, nil, true, true, false, {{"val", .Whole}}},
		{`.items | length`, .Length, {tape.Name("items")}, false, false, false, nil},
		{`reduce .items[] as $x (0; . + $x.n)`, .Reduce, nil, false, false, false, {{"n", .Whole}}},
		{`.items[] | select(.ok) | .id`, .Stream, nil, true, false, false, {{"ok", .Exists}, {"id", .Whole}}},
	}) {
		prog, plan := analyze_src(t, tc.src)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expect_value(t, plan.hints.split.kind, tc.kind)
		if tc.prefix != nil { testing.expect(t, tape.steps_equal(plan.hints.split.prefix, tc.prefix)) }
		if tc.has_each { testing.expect(t, plan.hints.split.has_each) }
		if tc.has_tail { testing.expect(t, plan.hints.split.has_tail) }
		if tc.want_body { testing.expect(t, plan.each_body != nil) }
		for d in tc.demands { testing.expect(t, has_path(&plan.hints.split.each_demand, {tape.Name(d.name)}, d.grain)) }
	}

	// Hint 2: Projection_Template + duplicate object keys bailout.
	{
		prog, plan := analyze_src(t, `{a: .x, b: .y.z}`)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.Object)
		testing.expect_value(t, len(plan.hints.projection.fields), 2)
		testing.expect_value(t, plan.hints.projection.fields[0].key, "a")
		testing.expect(t, tape.steps_equal(plan.hints.projection.fields[0].path, {tape.Name("x")}))
		testing.expect_value(t, plan.hints.projection.fields[1].key, "b")
		testing.expect(t, tape.steps_equal(plan.hints.projection.fields[1].path, {tape.Name("y"), tape.Name("z")}))
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	}
	{
		prog, plan := analyze_src(t, `{a: .x[0], a: .y}`)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.None)
	}

	// Hint 3: Conditional_Whole (simple compare and general predicate).
	{
		prog, plan := analyze_src(t, `select(.status == "ok")`)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expect(t, plan.hints.conditional.active && plan.pred_body != nil)
		testing.expect_value(t, plan.hints.conditional.cmp.op, query.Compare_Op.Eq)
		testing.expect(t, tape.steps_equal(plan.hints.conditional.cmp.path, {tape.Name("status")}))
		testing.expect(t, has_path(&plan.hints.conditional.pred_demand, {tape.Name("status")}, .Whole))
		testing.expect_value(t, query.text_of(plan.hints.conditional.cmp.literal), "ok")
	}
	{
		prog, plan := analyze_src(t, `select(.qty | tonumber >= 9000)`)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expect(t, plan.hints.conditional.active)
		testing.expect_value(t, plan.hints.conditional.cmp.op, query.Compare_Op.None)
		testing.expect(t, has_path(&plan.hints.conditional.pred_demand, {tape.Name("qty")}, .Whole))
	}
}

@(test)
plan_heap_allocator_no_leaks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for src in ([?]string{`42`, `.logs[0].service`, `first(.logs[].id)`, `[.logs[] | {id, status}]`, `select(.status == 500)`, `{a: .x, b: .y} | .a`}) {
		prog, errs := jq.compile(src)
		testing.expect(t, len(errs) == 0)
		plan := jq.analyze(prog)
		jq.destroy_plan(&plan)
		jq.destroy_program(prog)
	}
}

@(test)
plan_postfix_splits_identity_and_run_count :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `is_identity` accurately distinguishes `.` from any other program.
	for tc in ([?]struct{ src: string, want: bool }{{`.`, true}, {`42`, false}, {`.a`, false}}) {
		p, _ := jq.compile(tc.src); defer jq.destroy_program(p)
		testing.expect_value(t, jq.is_identity(p), tc.want)
	}
	testing.expect(t, !jq.is_identity(nil))

	// 2. Postfix chain Hint 1 splits.
	for tc in ([?]struct{ src: string, prefix: []tape.Step, want_body: bool, field: string }{
		{`.logs[].msg | ascii_upcase`, {tape.Name("logs")}, true, "msg"},
		{`.[].msg | arrays | .[-1]`, nil, true, ""},
		{`.logs[][]`, {tape.Name("logs")}, false, ""},
	}) {
		p, pl := analyze_src(t, tc.src, {materialize_each = true})
		defer jq.destroy_program(p); defer jq.destroy_plan(&pl)
		testing.expect_value(t, pl.hints.split.kind, query.Split_Kind.Stream)
		testing.expect(t, tape.steps_equal(pl.hints.split.prefix, tc.prefix))
		testing.expect(t, pl.hints.split.has_each)
		if tc.want_body { testing.expect(t, pl.each_body != nil) }
		if tc.field != "" { testing.expect(t, has_path(&pl.hints.split.each_demand, {tape.Name(tc.field)}, .Whole)) }
	}

	// 3. `[.logs[].msg | splits(" +")] | length` emits `.Length` + `each_body` and `run_count` matches `run_value`.
	{
		prog, plan := analyze_src(t, `[.logs[].msg | splits(" +")] | length`, {materialize_each = true})
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.Length)
		testing.expect(t, plan.hints.split.has_each && plan.each_body != nil)
		testing.expect(t, tape.steps_equal(plan.hints.split.prefix, {tape.Name("logs")}))

		each_prog := prog^; each_prog.body = plan.each_body
		h: query.Heap; query.heap_init(&h, context.allocator); defer query.heap_destroy(&h)
		run_cnt, run_val: jq.Run
		jq.run_init(&run_cnt, &each_prog, &h, nil); defer jq.run_destroy(&run_cnt)
		jq.run_init(&run_val, &each_prog, &h, nil); defer jq.run_destroy(&run_val)

		inp1, ok1 := read_owned_json(&h, `{"msg":"alpha beta  gamma"}`); testing.expect(t, ok1)
		cnt, end1 := jq.run_count(&run_cnt, inp1)
		testing.expect_value(t, end1, jq.Run_End.Done)
		testing.expect_value(t, cnt, u64(3))

		inp2, ok2 := read_owned_json(&h, `{"msg":"alpha beta  gamma"}`); testing.expect(t, ok2)
		outs := Outputs{h = &h, vals = make([dynamic]query.Value, context.allocator)}
		defer { for v in outs.vals { query.release(&h, v) }; delete(outs.vals) }
		testing.expect_value(t, jq.run_value(&run_val, inp2, collect, &outs), jq.Run_End.Done)
		testing.expect_value(t, u64(len(outs.vals)), cnt)
	}
}

@(test)
jq_fast_paths_sub_group_by_and_tally_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	eval_oracle :: proc(t: ^testing.T, filter, input_json: string, steps_budget := 0) -> (string, jq.Run_End) {
		prog, errs := jq.compile(filter)
		testing.expectf(t, len(errs) == 0, "compile %q failed: %v", filter, errs)
		defer jq.destroy_program(prog)

		h: query.Heap; query.heap_init(&h, context.allocator); defer query.heap_destroy(&h)
		inp, ok := read_owned_json(&h, input_json); testing.expect(t, ok)

		run: jq.Run; jq.run_init(&run, prog, &h, nil, steps = steps_budget); defer jq.run_destroy(&run)
		outs := Outputs{h = &h, vals = make([dynamic]query.Value, context.allocator)}
		defer { for v in outs.vals { query.release(&h, v) }; delete(outs.vals) }
		end := jq.run_value(&run, inp, collect, &outs)
		if end != .Done { return "", end }
		sb := strings.builder_make(); defer strings.builder_destroy(&sb)
		for v, i in outs.vals {
			if i > 0 { strings.write_byte(&sb, '\n') }
			s := show(&h, v); defer delete(s)
			strings.write_string(&sb, s)
		}
		return strings.clone(strings.to_string(sb)), end
	}

	// 1. Differential parity for `eval_sub_fast` (`steps = 0`) vs VM `def sub`/`gsub` (`steps = 1_000_000`).
	for sc in ([?][2]string{
		{`gsub("zzz"; "x")`, `"hello world"`},
		{`gsub("a"; "_")`, `"abracadabra"`},
		{`sub("a"; "_")`, `"abracadabra"`},
		{`gsub("\\b(?<w>[a-z])"; "\(.w | ascii_upcase)")`, `"auth timeout retrying request 42"`},
		{`gsub("(?<w>x)|(?<w>y)"; "[\(.w)]")`, `"x1y2z"`},
		{`gsub(""; "!")`, `"ab"`},
		{`gsub("(?<c>[a-z])"; "\(.c | ascii_upcase)"; "i")`, `"café résumé"`},
		{`sub("a"; "X"; "g")`, `"banana"`},
		{`gsub("a"; empty)`, `"banana"`},
		{`gsub("a"; "X"; "Q")`, `"banana"`},
		{`gsub("a"; "b")`, `123`},
	}) {
		fast_out, fast_end := eval_oracle(t, sc[0], sc[1], 0); defer delete(fast_out)
		vm_out, vm_end := eval_oracle(t, sc[0], sc[1], 1_000_000); defer delete(vm_out)
		testing.expect_value(t, fast_end, vm_end)
		testing.expectf(t, fast_out == vm_out, "%s on %s: fast=%q != vm=%q", sc[0], sc[1], fast_out, vm_out)
	}

	// 2. Differential parity for `group_by_string_keys`: low-cardinality, high-cardinality, mixed types.
	{
		sb, mb, xb := strings.builder_make(), strings.builder_make(), strings.builder_make()
		defer { strings.builder_destroy(&sb); strings.builder_destroy(&mb); strings.builder_destroy(&xb) }
		strings.write_byte(&sb, '['); strings.write_byte(&mb, '['); strings.write_byte(&xb, '[')
		keys := [?]string{"db", "auth", "", "api", "a\\nb"}
		for i in 0 ..< 90 {
			if i > 0 { strings.write_byte(&sb, ',') }
			fmt.sbprintf(&sb, "{{\"k\":\"%s\",\"id\":%d}}", keys[i % len(keys)], i)
		}
		for i in 0 ..< 80 {
			if i > 0 { strings.write_byte(&mb, ',') }
			fmt.sbprintf(&mb, "{{\"k\":\"u_%d\",\"i\":%d}}", i, i)
		}
		for i in 0 ..< 70 {
			if i > 0 { strings.write_byte(&xb, ',') }
			if i % 5 == 0 { fmt.sbprintf(&xb, "{{\"k\":%d}}", i) } else { fmt.sbprintf(&xb, "{{\"k\":\"s%d\"}}", i % 3) }
		}
		strings.write_byte(&sb, ']'); strings.write_byte(&mb, ']'); strings.write_byte(&xb, ']')

		for gc in ([?][3]string{
			{`group_by(.k) | map([.[0].k, length, .[0].id, .[-1].id])`, `_group_by_impl(map([.k])) | map([.[0].k, length, .[0].id, .[-1].id])`, strings.to_string(sb)},
			{`group_by(.k) | length`, `_group_by_impl(map([.k])) | length`, strings.to_string(mb)},
			{`group_by(.k) | map(length)`, `_group_by_impl(map([.k])) | map(length)`, strings.to_string(xb)},
		}) {
			of, ef := eval_oracle(t, gc[0], gc[2]); defer delete(of)
			or_, er := eval_oracle(t, gc[1], gc[2]); defer delete(or_)
			testing.expect_value(t, ef, jq.Run_End.Done)
			testing.expect_value(t, ef, er)
			testing.expect_value(t, of, or_)
		}
	}

	// 3. Differential parity for `tally_container_length`.
	tally_doc := `{"features":[{"coords":[[[1,2],[3,4]],[[5,6]]]},{"coords":[[[7,8]]]}]}`
	for expr in ([?]string{`[.features[].coords[][]] | length`, `[.features[].coords[][]?] | length`, `[(1, 2, 3) | .[]?] | length`, `[(1, empty) | .[]] | length`}) {
		tf, te := eval_oracle(t, expr, tally_doc, 0); defer delete(tf)
		tv, tve := eval_oracle(t, expr, tally_doc, 100_000); defer delete(tv)
		testing.expect_value(t, te, tve)
		testing.expectf(t, tf == tv, "tally %s: fast=%q != vm=%q", expr, tf, tv)
	}

	// 4. B5: `eval_sub_fast` must not UAF `re` when `rep_node` compiles >= 64 regexes.
	{
		rb := strings.builder_make(); defer strings.builder_destroy(&rb)
		strings.write_string(&rb, `if ([`)
		for i in 0 ..< 68 {
			if i > 0 { strings.write_byte(&rb, ',') }
			fmt.sbprintf(&rb, `("x" | test("p%d"))`, i)
		}
		strings.write_string(&rb, `][67]) then "b" else "c" end`)
		rep := strings.to_string(rb)
		for pat in ([?]string{`"a"`, `"(?<x>a)"`}) {
			f := fmt.aprintf(`gsub(%s; %s)`, pat, rep); defer delete(f)
			of, ef := eval_oracle(t, f, `"aa"`, 0); defer delete(of)
			ov, ev := eval_oracle(t, f, `"aa"`, 1_000_000); defer delete(ov)
			testing.expect_value(t, ef, jq.Run_End.Done)
			testing.expect_value(t, ev, jq.Run_End.Done)
			testing.expect_value(t, of, `"cc"`)
			testing.expect_value(t, of, ov)
		}
	}
}

@(test)
plan_used_globals_iterative_deep_filter :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sb := strings.builder_make(); defer strings.builder_destroy(&sb)
	for _ in 0 ..< 20_000 { strings.write_string(&sb, ".a") }
	strings.write_string(&sb, " | $g")

	ext := [?]string{"unused", "g"}
	prog, errs := jq.compile(strings.to_string(sb), {variables = ext[:]})
	defer jq.destroy_program(prog)
	testing.expect_value(t, len(errs), 0)

	used := jq.used_globals_of(prog); defer delete(used)
	testing.expect(t, len(used) == 4 && !used[0] && !used[1] && !used[2] && used[3])

	cplan, ok := jq.analyze_with_vars(prog, ext[:]); defer query.destroy_plan(&cplan)
	testing.expect(t, ok)
	testing.expect_value(t, cplan.main.mode, query.Demand_Mode.Whole)
}

@(test)
plan_wide_75_field_projection_stays_partial :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	sb := strings.builder_make()
	strings.write_byte(&sb, '{')
	for i in 0 ..< 75 {
		if i > 0 { strings.write_string(&sb, ", ") }
		fmt.sbprintf(&sb, "f%d: .f%d", i, i)
	}
	strings.write_byte(&sb, '}')

	prog, plan := analyze_src(t, strings.to_string(sb))
	defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
	s := &plan.main
	testing.expect_value(t, s.mode, query.Demand_Mode.Partial)
	testing.expect_value(t, len(s.paths), 75)
	testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.Object)
	testing.expect_value(t, len(plan.hints.projection.fields), 75)
	testing.expect(t, has_path(s, {tape.Name("f0")}, .Whole) && has_path(s, {tape.Name("f74")}, .Whole))
}

@(test)
plan_conditional_numeric_pred_from_ast :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	Case :: struct {
		src, field: string,
		op:         query.Compare_Op,
		rhs_is_int: bool,
		rhs_i64:    i64,
		rhs_f64:    f64,
	}
	for c in ([?]Case{
		{`select(.qty | tonumber >= 100)`, "qty", .Ge, true, 100, 100},
		{`select((.qty | tonumber) < -5)`, "qty", .Lt, true, -5, -5},
		{`# comment before filter` + "\n" + `select(.["unit price"] | tonumber > 9.5)`, "unit price", .Gt, false, 0, 9.5},
		{`select(."total-usd" | tonumber == -0.25)`, "total-usd", .Eq, false, 0, -0.25},
		{`select(100 <= (.qty | tonumber))`, "qty", .Ge, true, 100, 100},
		{`select(.qty | 50 > tonumber)`, "qty", .Lt, true, 50, 50},
	}) {
		prog, plan := analyze_src(t, c.src)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		cw := &plan.hints.conditional
		testing.expectf(t, cw.active && cw.num_pred.active, "expected num_pred for %q", c.src)
		testing.expect_value(t, cw.num_pred.field, c.field)
		testing.expect_value(t, cw.num_pred.op, c.op)
		testing.expect_value(t, cw.num_pred.rhs_is_int, c.rhs_is_int)
		if c.rhs_is_int { testing.expect_value(t, cw.num_pred.rhs_i64, c.rhs_i64) } else { testing.expect_value(t, cw.num_pred.rhs_f64, c.rhs_f64) }
	}

	for src in ([?]string{
		`def tonumber: 0; select(.qty | tonumber >= 100)`,
		`select(.qty? | tonumber >= 100)`,
		`select(.a.b | tonumber >= 100)`,
		`select(.qty | tonumber == "100")`,
		`select(.qty >= 100)`,
	}) {
		prog, plan := analyze_src(t, src)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expectf(t, !plan.hints.conditional.num_pred.active, "unexpected num_pred for %q", src)
	}
}

@(private = "file")
read_owned_json :: proc(h: ^query.Heap, text: string) -> (query.Value, bool) {
	src := transmute([]u8)strings.clone(text)
	doc, err := json.build(src, .Json, {}, context.allocator)
	if err != nil { delete(src); return query.NULL, false }
	doc.flags += {.Owns_Src}
	v, s := query.document_value(h, doc, true)
	return v, s == .Ok
}

@(test)
embed_tilde_guardrails_and_split_purity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for bad in ([?]string{`{~sql: 1}`, `{~sql}`, `def f(~sql): .; f(1)`, `def ~sql: .; 1`, `{~sql: $x} | $x`}) {
		p, errs := jq.compile(bad); defer jq.destroy_program(p)
		testing.expectf(t, len(errs) > 0, "expected compile error for %s", bad)
	}

	reg: query.Embed_Registry
	reg.providers[.Jq] = jq.embed_provider()

	for tc in ([?]struct{ src: string, want_split: query.Split_Kind, want_each: bool }{
		{".items[]", .Stream, true},
		{".items[] | select(.ok)", .None, false},
	}) {
		ep, err := query.compile_embed(&reg, .Jq, {src = tc.src, allocator = context.allocator})
		defer query.destroy_compile_error(&err); defer query.destroy_embed_program(&ep)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		plan, ok := ep.provider.compose_plan(ep.handle, query.whole_demand(false, .Identity), nil, context.allocator)
		defer query.destroy_plan(&plan)
		testing.expect(t, ok)
		testing.expect_value(t, plan.hints.split.kind, tc.want_split)
		if tc.want_each { testing.expect(t, plan.hints.split.has_each) }
	}

	// Runtime embed depth cap + `halt_error(3)` vs `halt`.
	h: query.Heap; query.heap_init(&h, context.allocator); defer query.heap_destroy(&h)
	{
		p_emb, errs_emb := jq.compile(`~jq(". + 1")`, {embed = &reg}); defer jq.destroy_program(p_emb)
		testing.expect_value(t, len(errs_emb), 0)
		r: jq.Run; jq.run_init(&r, p_emb, &h, nil, jq.Run_Options{embed_depth = 8, max_embed_depth = 8}); defer jq.run_destroy(&r)
		end := jq.run_value(&r, query.int_value(1), proc(_: rawptr, v: query.Value, hh: ^query.Heap) -> bool { query.release(hh, v); return true }, nil)
		testing.expect_value(t, end, jq.Run_End.Failed)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)
	}
	for tc in ([?]struct{ src: string, want: query.Run_End }{{`halt_error(3)`, .Failed}, {`halt`, .Stopped}}) {
		ep, err := query.compile_embed(&reg, .Jq, {src = tc.src, allocator = context.allocator})
		defer query.destroy_compile_error(&err); defer query.destroy_embed_program(&ep)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		err_s := ""; err_owned := false
		end := ep.provider.run({handle = ep.handle, h = &h, input = query.NULL, err_msg = &err_s, err_msg_owned = &err_owned}, proc(_: rawptr, _: query.Value) -> bool { return true }, nil)
		if err_owned && len(err_s) > 0 { delete(err_s, query.heap_allocator(&h)) }
		testing.expect_value(t, end, tc.want)
	}
}

@(test)
column_preds_short_circuit_purity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for src in ([?]string{
		`select((error("boom") | true) and .a == 1)`, `select((debug | true) and .a == 1)`,
		`select((halt | true) and .a == 1)`, `select((stderr | true) and .a == 1)`,
		`select((.x / 0 == 1) and .a == 1)`, `select((.x.y == 1) and .a == 1)`,
		`select((.x | tonumber == 1) and .a == 1)`, `select((.x | contains("k")) and .a == 1)`,
		`def f: error("boom") | true; select(f and .a == 1)`, `select(error("boom") | true) | select(.a == 1)`,
		`select(debug | true) | select(.a == 1)`, `select(.a == 1) | debug`,
		`select(.a == 1) | input_line_number`, `error("boom") | select(.a == 1)`, `debug | select(.a == 1)`,
	}) {
		prog, plan := analyze_src(t, src)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expectf(t, len(plan.hints.column_preds) == 0, "expected 0 column_preds for %q, got %d", src, len(plan.hints.column_preds))
	}

	Pred_Expect :: struct { col: string, op: query.Compare_Op }
	for tc in ([?]struct{ src: string, preds: []Pred_Expect }{
		{`select(.a == 1 and (error("boom") | true) and .b == 2)`, {{"a", .Eq}}},
		{`select(.a == 1) | select((error("boom") | true) and .b == 2) | select(.c == 3)`, {{"a", .None}}},
		{`select(.a == 1 and .b > 2)`, {{"a", .None}, {"b", .Gt}}},
		{`select((.ok | not) and .status >= 500)`, {{"status", .Ge}}},
		{`select(.a < 10 and .b == 2)`, {{"b", .None}}},
		{`select(.a == 1) | select(.b >= 5) | .c`, {{"a", .None}, {"b", .None}}},
	}) {
		prog, plan := analyze_src(t, tc.src)
		defer jq.destroy_program(prog); defer jq.destroy_plan(&plan)
		testing.expect_value(t, len(plan.hints.column_preds), len(tc.preds))
		for pe, i in tc.preds {
			if i >= len(plan.hints.column_preds) { break }
			testing.expect_value(t, plan.hints.column_preds[i].column, pe.col)
			if pe.op != .None { testing.expect_value(t, plan.hints.column_preds[i].op, pe.op) }
		}
	}
}

@(test)
plan_fold_hints :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Slurp patterns (`source = .Records`).
	Slurp_Case :: struct {
		src:      string,
		kind:     query.Fold_Kind,
		index:    i64,
		has_fast: bool,
		has_pred: bool,
	}
	slurp_cases := [?]Slurp_Case{
		{`length`, .Count, 0, false, false},
		{`map(.) | length`, .Count, 0, false, false},
		{`[.[]] | length`, .Count, 0, false, false},
		{`[.[] | .] | length`, .Count, 0, false, false},
		{`first`, .First, 0, false, false},
		{`.[0]`, .First, 0, false, false},
		{`last`, .Last, 0, false, false},
		{`.[-1]`, .Last, 0, false, false},
		{`.[3]`, .Index, 3, false, false},
		{`map(select(.x > 5)) | length`, .Count_If, 0, true, true},
		{`[.[] | select(.x == "ok")] | length`, .Count_If, 0, true, true},
		{`map(select(.x | length > 2)) | length`, .Count_If, 0, false, true},
		// Must NOT lower:
		{`.[-2]`, .None, 0, false, false},
		{`.[0]?`, .None, 0, false, false},
		{`first(.[])`, .None, 0, false, false},
		{`last(.[])`, .None, 0, false, false},
		{`map(.x) | length`, .None, 0, false, false},
		{`[.[] | .x] | length`, .None, 0, false, false},
		{`map(select(true, true)) | length`, .None, 0, false, false},
		{`[.[] | select(true, false)] | length`, .None, 0, false, false},
	}
	for c in slurp_cases {
		p, errs := jq.compile(c.src)
		testing.expectf(t, len(errs) == 0, "%s: compile errs %v", c.src, errs)
		defer jq.destroy_program(p)
		plan := jq.analyze(p, {slurp = true})
		defer jq.destroy_plan(&plan)
		fh := &plan.hints.fold
		testing.expectf(t, fh.kind == c.kind, "%s: expected fold.kind=%v got %v", c.src, c.kind, fh.kind)
		if c.kind != .None {
			testing.expect_value(t, fh.source, query.Fold_Source.Records)
		}
		if c.kind == .Index {
			testing.expect_value(t, fh.index, c.index)
		}
		if c.kind == .Count_If {
			testing.expect(t, fh.pred != nil, c.src)
			if fh.pred != nil {
				testing.expect_value(t, fh.pred.pred_demand.mode, query.Demand_Mode.Partial)
				testing.expect_value(t, query.conditional_has_fast_pred(fh.pred), c.has_fast)
			}
			testing.expect(t, (plan.pred_body != nil) == c.has_pred, c.src)
		}
	}

	// 2. Non-slurp array-prefix patterns (`source = .Array_Prefix`).
	Arr_Case :: struct {
		src:      string,
		kind:     query.Fold_Kind,
		pfx_len:  int,
		has_fast: bool,
	}
	arr_cases := [?]Arr_Case{
		{`length`, .Count, 0, false},
		{`.items | length`, .Count, 1, false},
		{`.a.b | length`, .Count, 2, false},
		{`map(select(.x > 5)) | length`, .Count_If, 0, true},
		{`[.items[] | select(.x == "ok")] | length`, .Count_If, 1, true},
		{`.items | map(select(.x > 0)) | length`, .Count_If, 1, true},
		{`[.items[]] | length`, .Count, 1, false},
		{`map(select(true, true)) | length`, .None, 0, false},
		{`map(.x) | length`, .None, 0, false},
	}
	for c in arr_cases {
		p, errs := jq.compile(c.src)
		testing.expectf(t, len(errs) == 0, "%s: compile errs %v", c.src, errs)
		defer jq.destroy_program(p)
		plan := jq.analyze(p)
		defer jq.destroy_plan(&plan)
		fh := &plan.hints.fold
		testing.expectf(t, fh.kind == c.kind, "%s: expected fold.kind=%v got %v", c.src, c.kind, fh.kind)
		if c.kind != .None {
			testing.expect_value(t, fh.source, query.Fold_Source.Array_Prefix)
			testing.expect_value(t, len(fh.prefix), c.pfx_len)
		}
		if c.kind == .Count_If {
			testing.expect(t, fh.pred != nil, c.src)
			if fh.pred != nil {
				testing.expect_value(t, fh.pred.pred_demand.mode, query.Demand_Mode.Partial)
				testing.expect_value(t, query.conditional_has_fast_pred(fh.pred), c.has_fast)
			}
			testing.expect(t, plan.pred_body != nil, c.src)
		}
	}
}
