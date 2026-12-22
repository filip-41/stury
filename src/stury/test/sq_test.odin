package stury_tests

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "stury:engine"
import "stury:formats/dsv"
import "stury:formats/html"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:host"
import "stury:formats/bstury"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

@(private = "file")
compile_ok :: proc(t: ^testing.T, src: string, loc := #caller_location) -> ^stury.Sq_Program {
	prog, err, msg := stury.sq_compile(src)
	testing.expectf(t, err == .None && prog != nil, "sq_compile(%s) failed: %v %s", src, err, msg, loc = loc)
	if err != .None && msg != "" { delete(msg, context.allocator) }
	return prog
}

@(private = "file")
eval_sq_items :: proc(
	t: ^testing.T,
	prog: ^stury.Sq_Program,
	src: []u8,
	spec: stury.Spec,
	opts := stury.Query_Options{},
	loc := #caller_location,
) -> (items: []string, res: stury.Query_Result) {
	col: Test_Collect
	defer test_collect_destroy(&col)
	r := stury.sq_eval(prog, src, spec, test_emit, &col, opts)
	testing.expectf(t, r.err == .None, "sq_eval failed: %v %s", r.err, r.message, loc = loc)
	out := make([]string, len(col.items))
	for it, i in col.items { out[i] = it }
	return out, r
}

@(test)
sq_facade_eval_across_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	blob, _, ferr := stury.format(transmute([]u8)string(`{"user":{"name":"ada"}}`), json.Spec.Json, bstury.Spec.Bstury)
	testing.expect_value(t, ferr, stury.Format_Error(nil))
	defer delete(blob)
	cases := [?]struct {
		query, src: string,
		raw:        []u8,
		spec:       engine.Spec,
		framing:    engine.Framing,
		want:       []string,
	}{
		{`input.user.name`, `{"user":{"name":"ada"}}`, nil, json.Spec.Json, .Single, {`"ada"`}},
		{`input.name`, "{\"name\":\"ada\"}\n{\"name\":\"bob\"}\n", nil, json.Spec.Json, .Lines, {`"ada"`, `"bob"`}},
		{`input.user.name`, "user:\n  name: ada\n  score: 99\n", nil, yaml.Spec.Yaml_1_2, .Single, {`"ada"`}},
		{`input.user.name`, "[user]\nname = \"ada\"\nscore = 99\n", nil, toml.Spec.Toml_1_0, .Single, {`"ada"`}},
		{`input.root.user.name`, `<root><user><name>ada</name></user></root>`, nil, xml.Spec.Xml, .Single, {`"ada"`}},
		{`input.html.body.div.p`, `<!DOCTYPE html><html><body><div><p>ada</p></div></body></html>`, nil, html.Spec.Html, .Single, {`"ada"`}},
		{`input[0].name`, "name,score\nada,99\n", nil, dsv.Spec.Csv, .Single, {`"ada"`}},
		{`input.user.name`, "", blob, bstury.Spec.Bstury, .Single, {`"ada"`}},
	}
	for c in cases {
		prog := compile_ok(t, c.query)
		defer stury.sq_destroy(prog)
		src := c.raw if c.raw != nil else transmute([]u8)c.src
		items, res := eval_sq_items(t, prog, src, c.spec, {framing = c.framing})
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, c.want)
	}
}

@(test)
sq_eval_args_keep_direct_projection_and_parallel :: proc(t: ^testing.T) {
	testkit.deadline(t)

	vars := [1]stury.Session_Var{{name = "n", kind = .Text, text = "1"}}

	// Passing `--arg` variables must not disable `.Projection_Direct`: direct projection bypasses
	// per-document evaluation, so `worker_prep` runs zero times.
	{
		prep_count := 0
		hooks := stury.Session_Hooks{
			ctx = &prep_count,
			worker_prep = proc(ctx: rawptr, _: ^stury.Query_Worker, _: ^tape.Document, _: engine.Record_Meta) -> engine.Exec_Error {
				(^int)(ctx)^ += 1
				return .None
			},
		}
		prog := compile_ok(t, `input.a`)
		defer stury.sq_destroy(prog)
		col: Test_Collect
		defer test_collect_destroy(&col)
		r := stury.sq_eval(prog, transmute([]u8)string("{\"a\":1,\"b\":2}\n{\"a\":3,\"b\":4}\n"), json.Spec.Json, test_emit, &col, {
			framing = .Lines,
			vars    = vars[:],
			hooks   = hooks,
		})
		defer stury.query_result_destroy(&r)
		testing.expect_value(t, r.err, stury.Query_Error.None)
		testing.expect_value(t, col.items[0] if len(col.items) > 0 else "", `1`)
		testing.expect_value(t, prep_count, 0)
	}

	// Passing `--arg` variables must not force serial evaluation: large NDJSON runs on child workers.
	{
		created := i32(0)
		hooks := stury.Session_Hooks{
			ctx = &created,
			worker_setup = proc(ctx: rawptr, _: ^stury.Query_Worker) -> bool {
				sync.atomic_add((^i32)(ctx), 1)
				return true
			},
		}
		pool: host.Pool
		testing.expect_value(t, host.pool_init(&pool, 4), nil)
		defer host.pool_destroy(&pool)
		prog := compile_ok(t, `input.a + 1`)
		defer stury.sq_destroy(prog)
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for i in 0 ..< 20000 {
			strings.write_string(&sb, "{\"a\":")
			fmt.sbprintf(&sb, "%d", i)
			strings.write_string(&sb, "}\n")
		}
		src := transmute([]u8)strings.to_string(sb)
		col: Test_Collect
		defer test_collect_destroy(&col)
		r := stury.sq_eval(prog, src, json.Spec.Json, test_emit, &col, {
			framing = .Lines,
			read    = {runner = &pool.runner},
			vars    = vars[:],
			hooks   = hooks,
		})
		defer stury.query_result_destroy(&r)
		testing.expect_value(t, r.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.items), 20000)
		testing.expect(t, created > 1, "expected parallel workers to be created when args are present")
	}
}

@(test)
sq_route_decisions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	decide_for :: proc(
		t: ^testing.T,
		prog: ^stury.Sq_Program,
		spec: stury.Spec,
		framing: engine.Framing,
		runner: ^tape.Runner,
		input_bytes: int,
		slurp := false,
		loc := #caller_location,
	) -> engine.Route_Kind {
		plan := stury.sq_plan(prog)
		avail := stury.sq_avail_callbacks(prog, plan)
		dec := engine.decide(plan, spec, framing, stury.build_route_options({
			read            = {runner = runner},
			runner          = runner,
			input_bytes     = input_bytes,
			slurp           = slurp,
			avail_callbacks = avail,
		}))
		return dec.kind
	}

	// `.Fold` count on slurped NDJSON (`inputs`) and single-doc root JSON array (`input`),
	// while unslurped NDJSON `count(input)` never misroutes to cross-record `.Fold`.
	{
		prog := compile_ok(t, `count(inputs)`)
		defer stury.sq_destroy(prog)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Lines, nil, 128, slurp = true), engine.Route_Kind.Fold)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Lines, nil, 128, slurp = false), engine.Route_Kind.Records_Serial)
	}
	{
		prog := compile_ok(t, `count(input)`)
		defer stury.sq_destroy(prog)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Single, nil, 128), engine.Route_Kind.Fold)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Lines, nil, 128, slurp = true), engine.Route_Kind.Fold)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Lines, nil, 128), engine.Route_Kind.Records_Serial)
	}
	{
		prog := compile_ok(t, `first(input)`)
		defer stury.sq_destroy(prog)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Lines, nil, 128, slurp = true), engine.Route_Kind.Fold)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Lines, nil, 128), engine.Route_Kind.Records_Serial)
	}
	{
		prog := compile_ok(t, `first(for o in input { where o.id == 42; yield o })`)
		defer stury.sq_destroy(prog)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Lines, nil, 128, slurp = true), engine.Route_Kind.Fold)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Lines, nil, 128), engine.Route_Kind.Records_Serial)
	}
	// `.Fold` array sum over slurped records or root array.
	{
		prog := compile_ok(t, `sum(inputs[*].amt)`)
		defer stury.sq_destroy(prog)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Concatenated, nil, 128, slurp = true), engine.Route_Kind.Fold)
	}
	// `.Fold` first-if over slurped records.
	{
		prog := compile_ok(t, `first(for o in inputs { where o.id == 42; yield o })`)
		defer stury.sq_destroy(prog)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Lines, nil, 128, slurp = true), engine.Route_Kind.Fold)
	}
	// `.Projection_Direct` (`.Single` path).
	{
		prog := compile_ok(t, `input.a.b`)
		defer stury.sq_destroy(prog)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Single, nil, 64), engine.Route_Kind.Projection_Direct)
	}
	// `.Scan` (narrow demand).
	{
		prog := compile_ok(t, `input.a + 1`)
		defer stury.sq_destroy(prog)
		testing.expect_value(t, decide_for(t, prog, json.Spec.Json, .Single, nil, 64), engine.Route_Kind.Scan)
	}
	// `.Spine_Parallel`.
	{
		pool: host.Pool
		testing.expect_value(t, host.pool_init(&pool, 4), nil)
		defer host.pool_destroy(&pool)
		prog := compile_ok(t, `input[*].v`)
		defer stury.sq_destroy(prog)
		kind := decide_for(t, prog, json.Spec.Json, .Single, &pool.runner, int(engine.SPINE_PARALLEL_FROM))
		testing.expect_value(t, kind, engine.Route_Kind.Spine_Parallel)
	}
	// `.Records_Parallel`.
	{
		pool: host.Pool
		testing.expect_value(t, host.pool_init(&pool, 4), nil)
		defer host.pool_destroy(&pool)
		prog := compile_ok(t, `input.a + 1`)
		defer stury.sq_destroy(prog)
		kind := decide_for(t, prog, json.Spec.Json, .Lines, &pool.runner, int(engine.RECORDS_PARALLEL_FROM))
		testing.expect_value(t, kind, engine.Route_Kind.Records_Parallel)
	}
}

@(test)
sq_eval_routes_execute_correctly :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Fold count/sum/first_if actually execute on slurped NDJSON (`inputs`) and root JSON arrays (`input`).
	{
		prog := compile_ok(t, `count(inputs)`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string("{\"x\":1}\n{\"x\":2}\n{\"x\":3}\n"), json.Spec.Json, {framing = .Lines, slurp = true})
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`3`})
	}
	{
		prog := compile_ok(t, `count(input)`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`[{"x":1},{"x":2},{"x":3}]`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`3`})
	}
	{
		prog := compile_ok(t, `first(for o in inputs { where o.id == 42; yield o })`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string("{\"id\":1}\n{\"id\":42}\n{\"id\":43}\n"), json.Spec.Json, {framing = .Lines, slurp = true})
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`{"id":42}`})
	}
	{
		prog := compile_ok(t, `first(input)`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string("{\"id\":1}\n{\"id\":2}\n"), json.Spec.Json, {framing = .Lines, slurp = true})
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`{"id":1}`})
		empty, eres := eval_sq_items(t, prog, nil, json.Spec.Json, {framing = .Lines, slurp = true})
		defer delete(empty)
		defer stury.query_result_destroy(&eres)
		testing.expect_value(t, len(empty), 0)
	}
	{
		prog := compile_ok(t, `first(for o in input { where o.id == 42; yield o })`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string("{\"id\":1}\n{\"id\":42}\n{\"id\":43}\n"), json.Spec.Json, {framing = .Lines, slurp = true})
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`{"id":42}`})
	}
	// Complex predicate routes through residual `.Eval_Pred`.
	{
		prog := compile_ok(t, `first(for o in inputs { where lower(o.name) == "bob"; yield o })`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string("{\"name\":\"Ada\"}\n{\"name\":\"bob\"}\n"), json.Spec.Json, {framing = .Lines, slurp = true})
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`{"name":"bob"}`})
	}
	// Object literals omit absent keys rather than writing null.
	{
		prog := compile_ok(t, `{ a: input.a, b: input.b }`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`{"a":1,"c":3}`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`{"a":1}`})
	}
	// Conditional whole with complex predicate on a single JSON array.
	{
		prog := compile_ok(t, `for o in input { where lower(o.name) == "bob"; yield o.name }`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`[{"name":"Ada"},{"name":"bob"}]`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`"bob"`})
	}
}

// Fold, conditional-whole, and residual predicate routes raise the same positioned error as plain evaluation.
@(test)
sq_absent_ordering_raises_on_every_route :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		src, data, want: string,
		opts:            stury.Query_Options,
	}
	rows := "{\"x\":5}\n{\"y\":1}\n{\"x\":7}\n"
	for c in ([?]Case{
		{`count(for o in input { where o.x > 1; yield o })`, `[{"x":5},{"y":1}]`, "1:34: absent is not allowed in comparison '>'", {}},
		{`first(for o in input { where o.x > 6; yield o })`, `[{"x":5},{"y":1},{"x":7}]`, "1:34: absent is not allowed in comparison '>'", {}},
		{`first(for o in inputs { where o.x > 6; yield o })`, rows, "1:35: absent is not allowed in comparison '>'", {framing = .Lines, slurp = true}},
		{`first(for o in input { where o.x > 6; yield o })`, rows, "1:34: absent is not allowed in comparison '>'", {framing = .Lines, slurp = true}},
		{`for o in input { where o.x > 1; yield o }`, `[{"x":5},{"y":1}]`, "1:28: absent is not allowed in comparison '>'", {}},
		{`count([for o in input { where o.x > 1; yield o }])`, `[{"x":5},{"y":1}]`, "1:35: absent", {}},
		{`if input.x > 1 then input`, `{}`, "1:12: absent is not allowed in comparison '>'", {}},
		{`if input.x > 1 then input`, rows, "1:12: absent is not allowed in comparison '>'", {framing = .Lines}},
		{`for o in [input] { where o.x > 1; yield o }`, rows, "1:30: absent", {framing = .Lines}},
		{`for o in [input] { where o.y == 1 and o.x > 1; yield o }`, rows, "1:43: absent is not allowed in comparison '>'", {framing = .Lines}},
		{`count(for o in inputs { where o.x > 1; yield o })`, rows, "1:35: absent", {framing = .Lines, slurp = true}},
	}) {
		prog := compile_ok(t, c.src)
		col: Test_Collect
		r := stury.sq_eval(prog, transmute([]u8)c.data, json.Spec.Json, test_emit, &col, c.opts)
		testing.expectf(t, r.err != .None && strings.contains(r.message, c.want), "%s: %v %q", c.src, r.err, r.message)
		stury.query_result_destroy(&r)
		test_collect_destroy(&col)
		stury.sq_destroy(prog)
	}

	// >320 KiB parallel NDJSON exercises parallel Count_If and Conditional_Whole error reporting
	// and deterministic earliest-row (`order_key`) tie-breaking across worker chunks.
	pool: host.Pool
	testing.expect_value(t, host.pool_init(&pool, 4), nil)
	defer host.pool_destroy(&pool)
	min_bytes := max(int(engine.RECORDS_PARALLEL_FROM) + 64 * 1024, 320 * 1024)
	build_big := proc(early_bad, late_bad: string, target: int) -> string {
		sb := strings.builder_make(context.allocator)
		for i := 0; strings.builder_len(sb) < target; i += 1 {
			if i == 25 {
				strings.write_string(&sb, early_bad)
			} else {
				strings.write_string(&sb, "{\"x\":5,\"pad\":\"0123456789abcdef0123456789abcdef\"}\n")
			}
		}
		strings.write_string(&sb, late_bad)
		return strings.to_string(sb)
	}
	// Early chunk fails with absent comparison, late chunk fails with string/int type error -> absent wins.
	big_absent_first := build_big("{\"y\":1}\n", "{\"x\":\"bad\"}\n", min_bytes)
	defer delete(big_absent_first)
	// Early chunk fails with string/int type error, late chunk fails with absent comparison -> type error wins.
	big_type_first := build_big("{\"x\":\"bad\"}\n", "{\"y\":1}\n", min_bytes)
	defer delete(big_type_first)
	for pc in ([?]struct {
		src, data, want: string,
		slurp:           bool,
	}{
		{`count(for o in inputs { where o.x > 1; yield o })`, big_absent_first, "absent is not allowed in comparison '>'", true},
		{`count(for o in inputs { where o.x > 1; yield o })`, big_type_first, "cannot compare", true},
		{`if input.x > 1 then input`, big_absent_first, "absent is not allowed in comparison '>'", false},
		{`if input.x > 1 then input`, big_type_first, "cannot compare", false},
	}) {
		prog := compile_ok(t, pc.src)
		col: Test_Collect
		r := stury.sq_eval(prog, transmute([]u8)pc.data, json.Spec.Json, test_emit, &col, {
			framing = .Lines,
			slurp   = pc.slurp,
			read    = {runner = &pool.runner},
		})
		testing.expectf(t, r.err != .None && strings.contains(r.message, pc.want), "parallel %s: %v %q", pc.src, r.err, r.message)
		stury.query_result_destroy(&r)
		test_collect_destroy(&col)
		stury.sq_destroy(prog)
	}
}

// Typed `def` parameters demand whole objects under partial-build routing so extra bogus keys fail validation.
@(test)
sq_typed_def_param_validates_under_partial_routing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	{
		prog := compile_ok(t, `shape User { name: string, age: int } def get_name(u: User) = u.name; get_name(input)`)
		defer stury.sq_destroy(prog)
		items, ok_res := eval_sq_items(t, prog, transmute([]u8)string(`{"name":"alice","age":30}`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&ok_res)
		assert_items_equal(t, items, {`"alice"`})

		col: Test_Collect
		defer test_collect_destroy(&col)
		bad_res := stury.sq_eval(prog, transmute([]u8)string(`{"name":"alice","age":30,"bogus":1}`), json.Spec.Json, test_emit, &col)
		defer stury.query_result_destroy(&bad_res)
		testing.expectf(t, bad_res.err != .None, "expected validation error on bogus key, got ok")
	}
	{
		prog := compile_ok(t, `shape User { name: string, age: int } def get_name(u: User) = u.name; get_name(input.users[*])`)
		defer stury.sq_destroy(prog)
		items, ok_res := eval_sq_items(t, prog, transmute([]u8)string(`{"users":[{"name":"a","age":1},{"name":"b","age":2}]}`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&ok_res)
		assert_items_equal(t, items, {`"a"`, `"b"`})

		col: Test_Collect
		defer test_collect_destroy(&col)
		bad_res := stury.sq_eval(prog, transmute([]u8)string(`{"users":[{"name":"a","age":1},{"name":"b","age":2,"bogus":1}]}`), json.Spec.Json, test_emit, &col)
		defer stury.query_result_destroy(&bad_res)
		testing.expectf(t, bad_res.err != .None, "expected validation error on mapped bogus key, got ok")
	}
}

@(test)
sq_round2_regressions_and_persistent_run :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `for ... yield { ... }` is row-relative: never Projection_Direct, routes to Spine_Parallel.
	{
		prog := compile_ok(t, `for r in input { yield { a: r.a } }`)
		defer stury.sq_destroy(prog)
		plan := stury.sq_plan(prog)
		testing.expect_value(t, plan.hints.projection.shape, query.Projection_Shape.None)
		pool: host.Pool
		testing.expect_value(t, host.pool_init(&pool, 4), nil)
		defer host.pool_destroy(&pool)
		dec := engine.decide(plan, json.Spec.Json, .Single, stury.build_route_options({
			read            = {runner = &pool.runner},
			runner          = &pool.runner,
			input_bytes     = int(engine.SPINE_PARALLEL_FROM),
			avail_callbacks = stury.sq_avail_callbacks(prog, plan),
		}))
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)
	}
	// Row comprehension executes correctly on arrays and rejects scalar access.
	{
		prog := compile_ok(t, `for r in input { yield r[0] }`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`[[10,20],[30,40]]`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`10`, `30`})
	}
	{
		prog := compile_ok(t, `for r in input { yield { k: r.a } }`)
		defer stury.sq_destroy(prog)
		col: Test_Collect
		defer test_collect_destroy(&col)
		res := stury.sq_eval(prog, transmute([]u8)string(`{"a":1}`), json.Spec.Json, test_emit, &col)
		defer stury.query_result_destroy(&res)
		testing.expect(t, res.err != .None, "expected error indexing scalar rows in for comprehension")
	}
	// `inputs` is absent without slurp and populated with `-s`.
	{
		prog := compile_ok(t, `count(inputs)`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`[1,2,3]`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`0`})
	}
	{
		prog := compile_ok(t, `count(inputs)`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n"), json.Spec.Json, {framing = .Lines, slurp = true})
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`2`})
	}
	// Aliased `for` keeps loop metadata through the Fold callback path.
	{
		prog := compile_ok(t, `let xs = for o in input { where o.x > 5; yield o }; first(xs)`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`[{"x":1},{"x":7},{"x":9}]`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`{"x":7}`})
	}
	{
		prog := compile_ok(t, `let xs = for o in input { where o.x > 5; yield o }; count(xs)`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`[{"x":1},{"x":7},{"x":9}]`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`2`})
	}
	// Chained projections flatten nested arrays and optional suffix skips scalar items.
	{
		prog := compile_ok(t, `input.groups[*].items[*].id`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`{"groups":[{"items":[{"id":1},{"id":2}]},{"items":[{"id":3}]}]}`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`1`, `2`, `3`})
	}
	{
		prog := compile_ok(t, `input.items[*]?.email`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`{"items":[{"email":"a@x"},42,{"email":"b@x"}]}`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`"a@x"`, `"b@x"`})
	}
}

@(test)
sq_edit_lossless_yaml_json_xml :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// YAML comments and untouched bytes preserved.
	{
		src := "# top comment\nuser:\n  name: ada # inline\n  age: 36\n"
		prog := compile_ok(t, `update { set input.user.name = "grace" }`)
		defer stury.sq_destroy(prog)
		out, res := stury.sq_edit(prog, transmute([]u8)src, yaml.Spec.Yaml_1_2)
		testing.expectf(t, res.err == .None, "edit failed: %v %s", res.err, res.message)
		defer stury.query_result_destroy(&res)
		defer delete(out, context.allocator)
		testing.expect_value(t, string(out), "# top comment\nuser:\n  name: grace # inline\n  age: 36\n")
	}
	// JSON whitespace/order preserved.
	{
		src := "{\n  \"a\": 1,\n  \"b\": 2\n}\n"
		prog := compile_ok(t, `update { set input.a = 9 }`)
		defer stury.sq_destroy(prog)
		out, res := stury.sq_edit(prog, transmute([]u8)src, json.Spec.Json)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		defer stury.query_result_destroy(&res)
		defer delete(out, context.allocator)
		testing.expect_value(t, string(out), "{\n  \"a\": 9,\n  \"b\": 2\n}\n")
	}
	// JSONC comments preserved.
	{
		src := "// header\n{\"a\": 1 /* keep */, \"b\": 2}\n"
		prog := compile_ok(t, `update { set input.a = 9 }`)
		defer stury.sq_destroy(prog)
		out, res := stury.sq_edit(prog, transmute([]u8)src, json.Spec.Jsonc)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		defer stury.query_result_destroy(&res)
		defer delete(out, context.allocator)
		testing.expect_value(t, string(out), "// header\n{\"a\": 9 /* keep */, \"b\": 2}\n")
	}
	// XML comments and structure preserved.
	{
		src := `<root><!-- keep --><item id="1">old</item><other>stay</other></root>`
		prog := compile_ok(t, `update { set input.root.item = "new" }`)
		defer stury.sq_destroy(prog)
		out, res := stury.sq_edit(prog, transmute([]u8)src, xml.Spec.Xml)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		defer stury.query_result_destroy(&res)
		defer delete(out, context.allocator)
		testing.expect_value(t, string(out), `<root><!-- keep --><item id="1">new</item><other>stay</other></root>`)
	}
}

@(test)
sq_check_findings_and_provenance :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := "{\n  \"name\": \"\",\n  \"services\": [\n    {\"name\": \"api\", \"replicas\": 0}\n  ]\n}\n"
	prog := compile_ok(t, `
check {
	assert on input.name: input.name != '' else 'name is empty'
	for s in input.services {
		assert s.replicas >= 1 else 'bad ' + s.name
		warn s.replicas > 0 else 'warning only'
	}
}
`)
	defer stury.sq_destroy(prog)
	findings, res := stury.sq_check(prog, transmute([]u8)src, json.Spec.Jsonc, {source_file = "x.json"})
	defer stury.query_result_destroy(&res)
	testing.expect_value(t, res.err, stury.Query_Error.None)
	testing.expect_value(t, len(findings), 3)
	if len(findings) == 3 {
		testing.expect_value(t, findings[0].severity, stury.Sq_Check_Severity.Error)
		testing.expect_value(t, findings[0].message, "name is empty")
		testing.expect(t, findings[0].has_loc && findings[0].line == 2 && findings[0].col > 0)
		testing.expect_value(t, findings[0].file, "x.json")
		testing.expect_value(t, findings[0].format, "jsonc")
		testing.expect_value(t, findings[1].severity, stury.Sq_Check_Severity.Error)
		testing.expect_value(t, findings[1].message, "bad api")
		testing.expect(t, findings[1].has_loc && findings[1].line == 4)
		testing.expect_value(t, findings[2].severity, stury.Sq_Check_Severity.Warning)
		testing.expect_value(t, findings[2].message, "warning only")
	}
	stury.sq_destroy_check_findings(findings, context.allocator)

	// Passing check emits zero findings.
	pass_prog := compile_ok(t, `check { assert 1 + 1 == 2 }`)
	defer stury.sq_destroy(pass_prog)
	pf, pres := stury.sq_check(pass_prog, transmute([]u8)src, json.Spec.Jsonc)
	defer stury.query_result_destroy(&pres)
	testing.expect_value(t, pres.err, stury.Query_Error.None)
	testing.expect_value(t, len(pf), 0)
	if len(pf) > 0 { stury.sq_destroy_check_findings(pf, context.allocator) }
}

@(test)
sq_raw_search_and_tilde_sq_embed :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `search(raw(input), ...)` runs without building a DOM over non-JSON source bytes.
	{
		prog := compile_ok(t, `search(raw(input), ~r/TODO:\s+(?<who>\w+)/)`)
		defer stury.sq_destroy(prog)
		testing.expect(t, stury.sq_program_raw_only(prog))
		col: Test_Collect
		defer test_collect_destroy(&col)
		src := transmute([]u8)string("intro\nhello TODO: bob\n")
		res := stury.sq_eval(prog, src, json.Spec.Json, test_emit, &col, {source_file = "notes.md"})
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.items), 1)
		if len(col.items) == 1 {
			testing.expect(t, strings.contains(col.items[0], `"who":"bob"`), col.items[0])
			testing.expect(t, strings.contains(col.items[0], `"file":"notes.md"`), col.items[0])
		}
	}

	// `~sq(...)` and `~sq{...}` inside jq.
	{
		jp, errs := stury.jq_compile(`~sq("input.a + 1")`)
		testing.expect_value(t, len(errs), 0)
		defer stury.jq_destroy(jp)
		col: Test_Collect
		defer test_collect_destroy(&col)
		jres := stury.jq_run(jp, transmute([]u8)string(`{"a":2}`), json.Spec.Json, test_emit, &col)
		defer stury.query_result_destroy(&jres)
		testing.expect_value(t, jres.err, stury.Query_Error.None)
		assert_items_equal(t, col.items[:], {`3`})
	}
	{
		jp, errs := stury.jq_compile(`~sq{ input.a * 2 }`)
		testing.expect_value(t, len(errs), 0)
		defer stury.jq_destroy(jp)
		col: Test_Collect
		defer test_collect_destroy(&col)
		jres := stury.jq_run(jp, transmute([]u8)string(`{"a":2}`), json.Spec.Json, test_emit, &col)
		defer stury.query_result_destroy(&jres)
		testing.expect_value(t, jres.err, stury.Query_Error.None)
		assert_items_equal(t, col.items[:], {`4`})
	}

	// `~sq(...)` and `~sq{...}` inside SQL.
	{
		sp, serr := stury.sql_compile(`SELECT ~sq('input.a + 1') AS x FROM _`)
		defer query.destroy_compile_error(&serr)
		testing.expect_value(t, serr.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(sp)
		col: Test_Collect
		defer test_collect_destroy(&col)
		sres := stury.sql_eval(sp, transmute([]u8)string(`{"a":2}`), json.Spec.Json, test_emit, &col)
		defer stury.query_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)
		testing.expect(t, len(col.items) == 1 && strings.contains(col.items[0], `"x":3`), col.items[0] if len(col.items) > 0 else "")
	}
	{
		sp, serr := stury.sql_compile(`SELECT ~sq{ input.a * 2 } AS x FROM _`)
		defer query.destroy_compile_error(&serr)
		testing.expect_value(t, serr.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(sp)
		col: Test_Collect
		defer test_collect_destroy(&col)
		sres := stury.sql_eval(sp, transmute([]u8)string(`{"a":2}`), json.Spec.Json, test_emit, &col)
		defer stury.query_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)
		testing.expect(t, len(col.items) == 1 && strings.contains(col.items[0], `"x":4`), col.items[0] if len(col.items) > 0 else "")
	}

	// `~sq(...)` preserves raised and runtime error messages instead of a generic string.
	{
		jp, errs := stury.jq_compile(`~sq{ 1 / 0 }`)
		testing.expect_value(t, len(errs), 0)
		defer stury.jq_destroy(jp)
		col: Test_Collect
		defer test_collect_destroy(&col)
		jres := stury.jq_run(jp, transmute([]u8)string(`{}`), json.Spec.Json, test_emit, &col)
		defer stury.query_result_destroy(&jres)
		testing.expect(t, jres.err != .None)
		testing.expect(t, strings.has_prefix(jres.message, "~sq: "), jres.message)
		testing.expect(t, strings.contains(jres.message, "division by zero"), jres.message)
	}
	{
		jp, errs := stury.jq_compile(`~sq{ hex_decode("zz") }`)
		testing.expect_value(t, len(errs), 0)
		defer stury.jq_destroy(jp)
		col: Test_Collect
		defer test_collect_destroy(&col)
		jres := stury.jq_run(jp, transmute([]u8)string(`{}`), json.Spec.Json, test_emit, &col)
		defer stury.query_result_destroy(&jres)
		testing.expect(t, jres.err != .None)
		testing.expect(t, strings.has_prefix(jres.message, "~sq: "), jres.message)
		testing.expect(t, strings.contains(jres.message, "not valid hex"), jres.message)
	}
}

@(test)
sq_source_file_and_codec_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Non-raw `sq_eval` propagates `opts.source_file` to `loc(input).file`.
	{
		prog := compile_ok(t, `loc(input).file`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`{"a":1}`), json.Spec.Json, {source_file = "cfg.json"})
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`"cfg.json"`})
	}

	// Default codec hooks work in `sq_edit` and `sq_check`.
	{
		prog := compile_ok(t, `update { set input.n = decode(input.raw, 'json').x }`)
		defer stury.sq_destroy(prog)
		out, res := stury.sq_edit(prog, transmute([]u8)string(`{"raw":"{\"x\":42}","n":0}`), json.Spec.Json)
		defer delete(out)
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect(t, strings.contains(string(out), `"n":42`) || strings.contains(string(out), `"n": 42`), string(out))
	}
	{
		prog := compile_ok(t, `check { assert decode(input.raw, 'json').x == 42 else 'bad decoded value' }`)
		defer stury.sq_destroy(prog)
		findings, res := stury.sq_check(prog, transmute([]u8)string(`{"raw":"{\"x\":42}"}`), json.Spec.Json)
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(findings), 0)
		if len(findings) > 0 { stury.sq_destroy_check_findings(findings, context.allocator) }
	}
}

@(test)
sq_review_batch5b_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// P0-3: Fold over `for` referencing outer `input` (directly or via let alias) evaluates accurately.
	{
		doc := transmute([]u8)string(`{"limit": 10, "items": [{"score": 5}, {"score": 20}]}`)
		p1 := compile_ok(t, `count(for o in input.items { where o.score > input.limit; yield o })`)
		defer stury.sq_destroy(p1)
		items1, r1 := eval_sq_items(t, p1, doc, json.Spec.Json)
		defer delete(items1)
		defer stury.query_result_destroy(&r1)
		assert_items_equal(t, items1, {`1`})

		p2 := compile_ok(t, `let t = input.limit; first(for o in input.items { where o.score > t; yield o })`)
		defer stury.sq_destroy(p2)
		items2, r2 := eval_sq_items(t, p2, doc, json.Spec.Json)
		defer delete(items2)
		defer stury.query_result_destroy(&r2)
		assert_items_equal(t, items2, {`{"score":20}`})
	}

	// P0-4: `inputs[0]` indexes each record element-wise under slurp, never selecting the 0-th record.
	{
		prog := compile_ok(t, `inputs[0]`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`[[10, 20], [30, 40]]`), json.Spec.Json, {slurp = true})
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`10`, `30`})

		col: Test_Collect
		defer test_collect_destroy(&col)
		rerr := stury.sq_eval(prog, transmute([]u8)string(`[{"a":1},{"a":2}]`), json.Spec.Json, test_emit, &col, {slurp = true})
		defer stury.query_result_destroy(&rerr)
		testing.expect(t, rerr.err != .None, "expected error indexing object records with inputs[0]")
	}

	// P1-5: `yield xs` of a `seq` parameter inside a `def` streams all elements.
	{
		prog := compile_ok(t, `def f(xs: seq) = for r in [1] { yield xs }; f(input.items[*].name)`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, transmute([]u8)string(`{"items":[{"name":"ada"},{"name":"bob"}]}`), json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`"ada"`, `"bob"`})
	}

	// P1-9: `~sq` inside jq receives outer lexical `$var` via `args.<name>`.
	{
		jp, errs := stury.jq_compile(`10 as $min | ~sq{ input.x > args.min }`)
		testing.expect_value(t, len(errs), 0)
		defer stury.jq_destroy(jp)
		col1: Test_Collect
		defer test_collect_destroy(&col1)
		r1 := stury.jq_run(jp, transmute([]u8)string(`{"x":20}`), json.Spec.Json, test_emit, &col1)
		defer stury.query_result_destroy(&r1)
		testing.expect_value(t, r1.err, stury.Query_Error.None)
		assert_items_equal(t, col1.items[:], {`true`})

		col2: Test_Collect
		defer test_collect_destroy(&col2)
		r2 := stury.jq_run(jp, transmute([]u8)string(`{"x":5}`), json.Spec.Json, test_emit, &col2)
		defer stury.query_result_destroy(&r2)
		testing.expect_value(t, r2.err, stury.Query_Error.None)
		assert_items_equal(t, col2.items[:], {`false`})
	}

	// P2: Stopping emit does not increment output count.
	{
		Stop_After_One :: struct {
			n: int,
		}
		stop_emit :: proc(ctx: rawptr, _: []u8) -> bool {
			s := (^Stop_After_One)(ctx)
			if s.n >= 1 { return false }
			s.n += 1
			return true
		}
		prog := compile_ok(t, `for x in input { yield x }`)
		defer stury.sq_destroy(prog)
		st := Stop_After_One{}
		res := stury.sq_eval(prog, transmute([]u8)string(`[true, false]`), json.Spec.Json, stop_emit, &st)
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.Stopped)
		testing.expect_value(t, res.emitted, u64(1))
	}
}

@(test)
sq_partial_scan_taint_warnings_and_check_path :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Bug #1b: XML partial scan taint reruns whole cleanly without emitting partial `{}` or failing `with { ... }`.
	xml_src := transmute([]u8)string(`<catalog><book id="b1"><title>A</title></book><book id="b2"><title>B</title></book></catalog>`)
	{
		prog := compile_ok(t, `input.catalog.book[1]`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, xml_src, xml.Spec.Xml)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`{"title":"B"}`})
	}
	{
		prog := compile_ok(t, `(input.catalog.book[0] with { &id: "b9" }).&id`)
		defer stury.sq_destroy(prog)
		items, res := eval_sq_items(t, prog, xml_src, xml.Spec.Xml)
		defer delete(items)
		defer stury.query_result_destroy(&res)
		assert_items_equal(t, items, {`"b9"`})
	}

	// 4-level shadow_policy exposed by `sq_compile` and `sq_warnings`.
	{
		prog, err, msg := stury.sq_compile(`let count = 1; count`)
		testing.expect_value(t, err, stury.Query_Error.None)
		if msg != "" { delete(msg) }
		defer stury.sq_destroy(prog)
		ws := stury.sq_warnings(prog)
		testing.expect(t, len(ws) == 1, "expected builtin shadowing warning in default Warn mode")
		if len(ws) > 0 {
			testing.expect(t, strings.contains(ws[0].message, "count"), ws[0].message)
		}
	}
	{
		prog, err, msg := stury.sq_compile(`let order = 1; order`)
		testing.expect_value(t, err, stury.Query_Error.None)
		if msg != "" { delete(msg) }
		defer stury.sq_destroy(prog)
		testing.expect_value(t, len(stury.sq_warnings(prog)), 0)
	}
	{
		prog, err, msg := stury.sq_compile(`let count = 1; count`, {shadow_policy = .Disabled})
		testing.expect_value(t, err, stury.Query_Error.None)
		if msg != "" { delete(msg) }
		defer stury.sq_destroy(prog)
		testing.expect_value(t, len(stury.sq_warnings(prog)), 0)
	}
	{
		prog, err, msg := stury.sq_compile(`let count = 1; count`, {shadow_policy = .Enforce})
		defer stury.sq_destroy(prog)
		defer if msg != "" { delete(msg) }
		testing.expect_value(t, err, stury.Query_Error.Bad_Option)
		testing.expect(t, strings.contains(msg, "count"), msg)
	}
	{
		prog, err, msg := stury.sq_compile(`let order = 1; order`, {shadow_policy = .Enforce})
		testing.expect_value(t, err, stury.Query_Error.None)
		if msg != "" { delete(msg) }
		defer stury.sq_destroy(prog)
		testing.expect_value(t, len(stury.sq_warnings(prog)), 0)
	}
	{
		prog, err, msg := stury.sq_compile(`let order = 1; order`, {shadow_policy = .Strict_Enforce})
		defer stury.sq_destroy(prog)
		defer if msg != "" { delete(msg) }
		testing.expect_value(t, err, stury.Query_Error.Bad_Option)
		testing.expect(t, strings.contains(msg, "order"), msg)
	}

	// #1: `sq_check` propagates RFC 6901 `path` on `input: Shape` findings.
	{
		prog := compile_ok(t, `shape S { id: string, count: int } input: S; check {}`)
		defer stury.sq_destroy(prog)
		findings, res := stury.sq_check(prog, transmute([]u8)string(`{"id":"a","count":"bad"}`), json.Spec.Json)
		defer stury.query_result_destroy(&res)
		defer stury.sq_destroy_check_findings(findings)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(findings), 1)
		if len(findings) == 1 {
			testing.expect_value(t, findings[0].severity, stury.Sq_Check_Severity.Error)
			testing.expect_value(t, findings[0].path, "/count")
			testing.expect(t, findings[0].has_loc, "expected source location on shape error finding")
			testing.expect(t, len(findings[0].message) > 0, "expected non-empty shape error message")
		}
	}
}

@(test)
sq_round2_raw_spans_and_sibling_edit_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `raw(view)` returns the node's own byte span for XML, HTML, JSON, and TOML sub-nodes,
	// while `raw(input)` preserves the full document source.
	{
		xml_src := transmute([]u8)string(`<catalog><book id="b1"><title>A</title></book></catalog>`)
		p_title := compile_ok(t, `raw(input.catalog.book.title)`)
		defer stury.sq_destroy(p_title)
		items1, r1 := eval_sq_items(t, p_title, xml_src, xml.Spec.Xml)
		defer delete(items1)
		defer stury.query_result_destroy(&r1)
		assert_items_equal(t, items1, {`"<title>A</title>"`})

		p_book := compile_ok(t, `raw(input.catalog.book)`)
		defer stury.sq_destroy(p_book)
		items2, r2 := eval_sq_items(t, p_book, xml_src, xml.Spec.Xml)
		defer delete(items2)
		defer stury.query_result_destroy(&r2)
		assert_items_equal(t, items2, {`"<book id=\"b1\"><title>A</title></book>"`})

		p_root := compile_ok(t, `raw(input)`)
		defer stury.sq_destroy(p_root)
		items3, r3 := eval_sq_items(t, p_root, xml_src, xml.Spec.Xml)
		defer delete(items3)
		defer stury.query_result_destroy(&r3)
		assert_items_equal(t, items3, {`"<catalog><book id=\"b1\"><title>A</title></book></catalog>"`})
	}
	{
		html_src := transmute([]u8)string(`<div><p class="x">Hi</p><span>Ok</span></div>`)
		p_p := compile_ok(t, `raw(input.html.body.div.p)`)
		defer stury.sq_destroy(p_p)
		items1, r1 := eval_sq_items(t, p_p, html_src, html.Spec.Html)
		defer delete(items1)
		defer stury.query_result_destroy(&r1)
		assert_items_equal(t, items1, {`"<p class=\"x\">Hi</p>"`})

		p_div := compile_ok(t, `raw(input.html.body.div)`)
		defer stury.sq_destroy(p_div)
		items2, r2 := eval_sq_items(t, p_div, html_src, html.Spec.Html)
		defer delete(items2)
		defer stury.query_result_destroy(&r2)
		assert_items_equal(t, items2, {`"<div><p class=\"x\">Hi</p><span>Ok</span></div>"`})
	}
	{
		json_src := transmute([]u8)string(`{"a":{"b":1},"c":"hi"}`)
		p_a := compile_ok(t, `[raw(input.a), raw(input.c), raw(input)]`)
		defer stury.sq_destroy(p_a)
		items, r := eval_sq_items(t, p_a, json_src, json.Spec.Json)
		defer delete(items)
		defer stury.query_result_destroy(&r)
		assert_items_equal(t, items, {`["{\"b\":1}","\"hi\"","{\"a\":{\"b\":1},\"c\":\"hi\"}"]`})
	}
	{
		toml_src := transmute([]u8)string("# hdr\n[server]\nhost = \"x\"\nport = 8080\n")
		p_t := compile_ok(t, `[raw(input.server.port), raw(input)]`)
		defer stury.sq_destroy(p_t)
		items, r := eval_sq_items(t, p_t, toml_src, toml.Spec.Toml_1_0)
		defer delete(items)
		defer stury.query_result_destroy(&r)
		assert_items_equal(t, items, {`["8080","# hdr\n[server]\nhost = \"x\"\nport = 8080\n"]`})
	}

	// 2. Sibling `set` + `insert after` commits losslessly across TOML, YAML, and JSON.
	{
		prog := compile_ok(t, `update { set input.server.port = 9090; insert tls = true after input.server.port }`)
		defer stury.sq_destroy(prog)

		toml_in := transmute([]u8)string("[server]\nhost = \"api.example\"\nport = 8080\n")
		toml_out, tres := stury.sq_edit(prog, toml_in, toml.Spec.Toml_1_0)
		defer delete(toml_out)
		defer stury.query_result_destroy(&tres)
		testing.expect_value(t, tres.err, stury.Query_Error.None)
		testing.expect(t, strings.contains(string(toml_out), "port = 9090\ntls = true"), string(toml_out))

		yaml_in := transmute([]u8)string("server:\n  host: api.example\n  port: 8080\n")
		yaml_out, yres := stury.sq_edit(prog, yaml_in, yaml.Spec.Yaml_1_2)
		defer delete(yaml_out)
		defer stury.query_result_destroy(&yres)
		testing.expect_value(t, yres.err, stury.Query_Error.None)
		testing.expect(t, strings.contains(string(yaml_out), "port: 9090\n  tls: true"), string(yaml_out))

		json_in := transmute([]u8)string(`{"server":{"host":"api.example","port":8080}}`)
		json_out, jres := stury.sq_edit(prog, json_in, json.Spec.Json)
		defer delete(json_out)
		defer stury.query_result_destroy(&jres)
		testing.expect_value(t, jres.err, stury.Query_Error.None)
		testing.expect_value(t, string(json_out), `{"server":{"host":"api.example","port":9090,"tls":true}}`)
	}
}

@(test)
sq_embed_shadow_policy_prefix_and_uses_inputs :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `stury.embed_registry(shadow_policy)` enforces shadowing policy in embedded `~sq{}` (both jq and SQL).
	{
		reg_enf := stury.embed_registry(.Enforce)
		jp_bad, jerrs := stury.jq_compile(`~sq{ let count = 1; count }`, {embed = &reg_enf})
		testing.expect(t, len(jerrs) > 0, "expected compile error for shadowed builtin under .Enforce")
		stury.jq_destroy(jp_bad)

		sp_bad, serr := stury.sql_compile(`SELECT ~sq{ let count = 1; count } AS x FROM _`, {embed = &reg_enf})
		testing.expect(t, serr.kind != .None, "expected SQL ~sq compile error under .Enforce")
		query.destroy_compile_error(&serr)
		stury.sql_destroy(sp_bad)

		reg_strict := stury.embed_registry(.Strict_Enforce)
		jp_strict, jserrs := stury.jq_compile(`~sq{ let order = 1; order }`, {embed = &reg_strict})
		testing.expect(t, len(jserrs) > 0, "expected compile error for contextual keyword under .Strict_Enforce")
		stury.jq_destroy(jp_strict)

		reg_dis := stury.embed_registry(.Disabled)
		jp_ok, ok_errs := stury.jq_compile(`~sq{ let count = 1; count }`, {embed = &reg_dis})
		testing.expect_value(t, len(ok_errs), 0)
		stury.jq_destroy(jp_ok)
	}

	// 2. `stury.sq_uses_inputs` detects both fold-optimized and non-fold `inputs` references.
	{
		p_fold := compile_ok(t, `count(inputs)`)
		defer stury.sq_destroy(p_fold)
		testing.expect(t, stury.sq_uses_inputs(p_fold))

		p_seq := compile_ok(t, `for r in inputs { yield r.a }`)
		defer stury.sq_destroy(p_seq)
		testing.expect(t, stury.sq_uses_inputs(p_seq))

		p_chk := compile_ok(t, `check { assert count(inputs) > 0 }`)
		defer stury.sq_destroy(p_chk)
		testing.expect(t, stury.sq_uses_inputs(p_chk))

		p_plain := compile_ok(t, `input.a + 1`)
		defer stury.sq_destroy(p_plain)
		testing.expect(t, !stury.sq_uses_inputs(p_plain))
	}
}

@(test)
sq_edit_options_target_spec_and_session_workers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `sq_edit` forwards `opts.edit` (`reflow`, `edit_anchors`) and `opts.target_spec`.
	{
		prog := compile_ok(t, `update { set input.b.x = 9 }`)
		defer stury.sq_destroy(prog)
		yaml_alias := transmute([]u8)string("a: &a\n  x: 1\nb: *a\n")

		// Refused without `--reflow` (error message includes `--reflow` hint via `edit.format_error`).
		out_ref, res_ref := stury.sq_edit(prog, yaml_alias, yaml.Spec.Yaml_1_2)
		defer delete(out_ref)
		defer stury.query_result_destroy(&res_ref)
		testing.expect_value(t, res_ref.err, stury.Query_Error.Failed)
		testing.expect(t, strings.contains(res_ref.message, "--reflow"), res_ref.message)

		// Succeeds with `edit = {reflow = true}`.
		out_ok, res_ok := stury.sq_edit(prog, yaml_alias, yaml.Spec.Yaml_1_2, {edit = {reflow = true}})
		defer delete(out_ok)
		defer stury.query_result_destroy(&res_ok)
		testing.expect_value(t, res_ok.err, stury.Query_Error.None)
		testing.expect(t, strings.contains(string(out_ok), "x: 9"), string(out_ok))

		// Cross-format commit via `target_spec`.
		p_set := compile_ok(t, `update { set input.a = 2 }`)
		defer stury.sq_destroy(p_set)
		out_y, res_y := stury.sq_edit(p_set, transmute([]u8)string(`{"a":1}`), json.Spec.Json, {edit = {indent = 2}, target_spec = yaml.Spec.Yaml_1_2})
		defer delete(out_y)
		defer stury.query_result_destroy(&res_y)
		testing.expect_value(t, res_y.err, stury.Query_Error.None)
		testing.expect_value(t, string(out_y), "a: 2\n")
	}

	// 2. Worker-backed `session_sq_edit_doc` and `session_sq_check_doc` reuse one worker across docs.
	{
		p_upd := compile_ok(t, `update { set input.v = input.v + 1 }`)
		defer stury.sq_destroy(p_upd)
		s: stury.Query_Session
		stury.session_init_sq(&s, p_upd, {}, context.allocator)
		defer stury.session_destroy(&s)
		w, wok := stury.session_new_worker(&s, context.allocator)
		testing.expect(t, wok)
		defer stury.session_free_worker(w)

		for pair in ([2][2]string{{`{"v":1}`, `{"v":2}`}, {`{"v":41}`, `{"v":42}`}}) {
			doc, berr := stury.build(transmute([]u8)pair[0], json.Spec.Json)
			testing.expect_value(t, berr, nil)
			defer stury.destroy(&doc)
			cres, res := stury.session_sq_edit_doc(w, &doc, json.Spec.Json, {})
			defer stury.destroy(&cres)
			defer stury.query_result_destroy(&res)
			testing.expect_value(t, res.err, stury.Query_Error.None)
			testing.expect_value(t, string(cres.bytes), pair[1])
		}
	}
	{
		p_chk := compile_ok(t, `check { assert input.v > 0 else "non-positive" }`)
		defer stury.sq_destroy(p_chk)
		s: stury.Query_Session
		stury.session_init_sq(&s, p_chk, {}, context.allocator)
		defer stury.session_destroy(&s)
		w, wok := stury.session_new_worker(&s, context.allocator)
		testing.expect(t, wok)
		defer stury.session_free_worker(w)

		doc, berr := stury.build(transmute([]u8)string(`[{"v":1},{"v":0}]`), json.Spec.Json)
		testing.expect_value(t, berr, nil)
		defer stury.destroy(&doc)
		f0, r0 := stury.session_sq_check_doc(w, &doc, source_file = "arr.json", node = 1)
		defer stury.sq_destroy_check_findings(f0)
		defer stury.query_result_destroy(&r0)
		testing.expect_value(t, r0.err, stury.Query_Error.None)
		testing.expect_value(t, len(f0), 0)

		f1, r1 := stury.session_sq_check_doc(w, &doc, source_file = "arr.json", node = 4)
		defer stury.sq_destroy_check_findings(f1)
		defer stury.query_result_destroy(&r1)
		testing.expect_value(t, r1.err, stury.Query_Error.None)
		testing.expect_value(t, len(f1), 1)
		testing.expect_value(t, f1[0].message, "non-positive")
	}
	// G210-F01: sq max-steps is cumulative across framed records (non-leaf expr ticks ctx_step).
	{
		p_step := compile_ok(t, `input.a + 1`)
		defer stury.sq_destroy(p_step)
		nd := strings.repeat("{\"a\":1}\n", 40)
		defer delete(nd)
		col: Test_Collect; defer test_collect_destroy(&col)
		r := stury.sq_eval(p_step, transmute([]u8)nd, json.Spec.Json, test_emit, &col, {framing = .Lines, budget = {steps = 2}})
		defer stury.query_result_destroy(&r)
		testing.expect_value(t, r.err, stury.Query_Error.Exceeded)
		testing.expect(t, len(col.items) < 40)
	}
	// G236-F01: RS-separated single-line stream computes accurate loc(input) origins.
	{
		p_loc := compile_ok(t, `loc(input).column`)
		defer stury.sq_destroy(p_loc)
		rs_src := "\x1e{\"a\":1}\n\x1e{\"a\":2}\n"
		items, r := eval_sq_items(t, p_loc, transmute([]u8)rs_src, json.Spec.Json, {framing = .Seq})
		defer delete(items); defer stury.query_result_destroy(&r)
		assert_items_equal(t, items, {`2`, `2`})
	}
}

@(test)
sq_compile_source_name_and_err_span :: proc(t: ^testing.T) {
	testkit.deadline(t)
	span: stury.Sq_Span
	p, err, msg := stury.sq_compile("let x = 1;\nunknown_fn(x)", {source_name = "demo.sq"}, err_span = &span)
	testing.expect(t, p == nil && err == .Bad_Option)
	defer if msg != "" { delete(msg) }
	testing.expect_value(t, span.file_id, u32(0))
	testing.expect_value(t, span.lo, 11)
	testing.expect_value(t, span.hi, 24)
	testing.expect(t, !strings.has_prefix(msg, "2:1:"), msg)

	p2, err2, msg2 := stury.sq_compile("sources.cfg", {source_name = "refs.sq"})
	testing.expect_value(t, err2, stury.Query_Error.None)
	if msg2 != "" { delete(msg2) }
	defer stury.sq_destroy(p2)
	spans := stury.sq_referenced_source_spans(p2)
	testing.expect_value(t, len(spans), 1)
	if len(spans) == 1 {
		nm, txt, ok := stury.sq_source_for(p2, spans[0])
		testing.expect(t, ok && nm == "refs.sq" && txt == "sources.cfg")
		testing.expect_value(t, txt[spans[0].lo:spans[0].hi], "sources.cfg")
	}

	// Included `source` declarations carry their declaring file path in `plan.aux`.
	resolve_mod :: proc(_: rawptr, _, inc: string, alloc: runtime.Allocator) -> (canon_id, disp_name, source_text, err_msg: string, ok: bool) {
		if inc == "sub/mod.sq" {
			return strings.clone(inc, alloc), strings.clone(inc, alloc), strings.clone("source rows = \"rows.csv\"\ndef first_row() = rows[0]\n", alloc), "", true
		}
		return "", "", "", strings.clone("not found", alloc), false
	}
	p3, err3, msg3 := stury.sq_compile("include \"sub/mod.sq\"\nfirst_row()", {source_name = "main.sq", resolver = {resolve = resolve_mod}})
	testing.expect_value(t, err3, stury.Query_Error.None)
	if msg3 != "" { delete(msg3) }
	if p3 != nil {
		defer stury.sq_destroy(p3)
		plan := stury.sq_plan(p3)
		testing.expect_value(t, len(plan.aux), 1)
		if len(plan.aux) == 1 {
			testing.expect_value(t, plan.aux[0].name, "rows")
			testing.expect_value(t, plan.aux[0].path, "rows.csv")
			testing.expect_value(t, plan.aux[0].source_file, "sub/mod.sq")
		}
	}
}
