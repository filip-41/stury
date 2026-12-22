package sq_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lang/sq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"
import "stury:testkit/util"

@(private)
Test_Sink :: struct {
	vals: [dynamic]query.Value,
}

@(private)
test_sink :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
	s := (^Test_Sink)(raw)
	append(&s.vals, v)
	return true, .Ok
}

@(private)
Test_Result :: struct {
	vals:       [dynamic]query.Value,
	status:     query.Status,
	err_kind:   query.Error_Kind,
	err_budget: tape.Budget_Kind,
	compile_ok: bool,
}

@(private)
build_json_input :: proc(h: ^query.Heap, src: string) -> (query.Value, bool) {
	doc, err := json.build(transmute([]u8)src, .Json)
	if err != nil {
		return query.ABSENT, false
	}
	v, st := query.document_value(h, doc, owned = true)
	if st != .Ok {
		tape.destroy_document(&doc)
		return query.ABSENT, false
	}
	return v, true
}

@(private)
run_eval_src :: proc(t: ^testing.T, src: string, h: ^query.Heap, input: query.Value, opts := sq.Eval_Options{}) -> Test_Result {
	res: Test_Result
	prog, errs := sq.compile(src, {}, context.allocator)
	if len(errs) > 0 {
		testing.expectf(t, false, "compile failed: %v at %d:%d: %s", errs[0].kind, errs[0].line, errs[0].col, errs[0].message)
		sq.destroy_errors(errs, context.allocator)
		res.compile_ok = false
		return res
	}
	res.compile_ok = true
	defer sq.destroy_program(prog)
	o := opts
	o.input = input
	sink: Test_Sink
	st := sq.eval(prog, h, o, test_sink, &sink)
	res.status = st
	res.vals = sink.vals
	res.err_kind = h.err.kind
	res.err_budget = h.err.budget
	return res
}

@(private)
release_result :: proc(h: ^query.Heap, res: ^Test_Result) {
	for v in res.vals {
		query.release(h, v)
	}
	delete(res.vals)
	res.vals = nil
}

@(private)
expect_json_values :: proc(t: ^testing.T, h: ^query.Heap, res: ^Test_Result, expected: []string, loc := #caller_location) {
	testing.expectf(t, res.status == .Ok, "eval failed: kind=%v budget=%v", res.err_kind, res.err_budget, loc = loc)
	testing.expectf(t, len(res.vals) == len(expected), "got %d outputs, want %d", len(res.vals), len(expected), loc = loc)
	n := min(len(res.vals), len(expected))
	for i in 0 ..< n {
		out: [dynamic]u8
		out.allocator = context.allocator
		defer delete(out)
		st := query.write_json(h, &out, res.vals[i], {})
		testing.expectf(t, st == .Ok, "write_json failed", loc = loc)
		got := string(out[:])
		testing.expectf(t, got == expected[i], "output %d: got %s, want %s", i, got, expected[i], loc = loc)
	}
}

@(private)
expect_one :: proc(t: ^testing.T, src: string, input_src: string, expected_json: string, opts := sq.Eval_Options{}, loc := #caller_location) {
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	input: query.Value = query.NULL
	if input_src != "" {
		ok: bool
		input, ok = build_json_input(&h, input_src)
		testing.expect(t, ok, "failed to build input", loc = loc)
		if !ok { return }
	}
	defer query.release(&h, input)
	res := run_eval_src(t, src, &h, input, opts)
	defer release_result(&h, &res)
	expect_json_values(t, &h, &res, []string{expected_json}, loc)
}

@(private)
expect_seq :: proc(t: ^testing.T, src: string, input_src: string, expected: []string, opts := sq.Eval_Options{}, loc := #caller_location) {
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	input: query.Value = query.NULL
	if input_src != "" {
		ok: bool
		input, ok = build_json_input(&h, input_src)
		testing.expect(t, ok, "failed to build input", loc = loc)
		if !ok { return }
	}
	defer query.release(&h, input)
	res := run_eval_src(t, src, &h, input, opts)
	defer release_result(&h, &res)
	expect_json_values(t, &h, &res, expected, loc)
}

// ---------------------------------------------------------------------------
// Arithmetic, absent/null, equality, conditions
// ---------------------------------------------------------------------------

@(test)
arithmetic_and_absent_null :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `1 + 2 * 3`, `null`, `7`)
	expect_one(t, `'a' + 'b' + 'c'`, `null`, `"abc"`)
	expect_one(t, `[1, 2] + [3]`, `null`, `[1,2,3]`)
	expect_one(t, `1 + null`, `null`, `null`)
	expect_one(t, `absent ?? 5`, `null`, `5`)
	expect_one(t, `null ?? 5`, `null`, `5`)
	expect_one(t, `0 ?? 5`, `null`, `0`)
	expect_one(t, `1 / 2`, `null`, `0.5`)
	expect_one(t, `-2`, `null`, `-2`)
	expect_one(t, `not false`, `null`, `true`)
	expect_one(t, `not null`, `null`, `true`)
	expect_one(t, `true and false`, `null`, `false`)
	expect_one(t, `false or true`, `null`, `true`)
}

@(test)
absent_errors_in_arithmetic_and_conditions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	res := run_eval_src(t, `absent + 1`, &h, query.NULL)
	testing.expect_value(t, res.status, query.Status.Error)
	release_result(&h, &res)
	res = run_eval_src(t, `if 42 then 1 else 2`, &h, query.NULL)
	testing.expect_value(t, res.status, query.Status.Error)
	release_result(&h, &res)
	res = run_eval_src(t, `absent`, &h, query.NULL)
	testing.expect_value(t, res.status, query.Status.Ok)
	testing.expect_value(t, len(res.vals), 0)
	release_result(&h, &res)
}

@(test)
remainder_from_members_and_absent_ordering :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `[7 % 2.5, 7.5 % 2, -7 % 3, 7 % 3, -7.5 % 2, 7 % 0.5]`, `null`, `[2,1.5,-1,1,-1.5,0]`)
	expect_one(t, `from_members([for {key, value} in members(input) { yield { key: upper(key), value: value * 10 } }])`, `{"b":1,"a":2}`, `{"B":10,"A":20}`)
	expect_one(t, `from_members(members(input))`, `{"b":1,"a":{"c":[2]}}`, `{"b":1,"a":{"c":[2]}}`)
	expect_one(t, `from_members(for m in members(input) { yield m })`, `{"b":1,"a":null}`, `{"b":1,"a":null}`)
	expect_one(t, `from_members([{key: 'a', value: 1}, {key: 'b', value: 2}, {key: 'a', value: 3}, {key: 'b'}, {key: 'c'}])`, `null`, `{"a":3,"b":2}`)
	expect_one(t, `from_members([]) == {}`, `null`, `true`)
	expect_one(t, `[null < 3, 3 >= null, (input.x ?? 0) < 3, present(input.x) and input.x < 3, input.x == 3]`, `{}`, `[false,false,true,false,false]`)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	input, ok := build_json_input(&h, `{"a":1}`)
	testing.expect(t, ok)
	defer query.release(&h, input)
	for c in ([?][2]string{
		{`7 % 0.0`, "division by zero"},
		{`from_members(input)`, "from_members requires an array or sequence, got object"},
		{`from_members(input.none)`, "absent is not allowed for from_members"},
		{`from_members([1])`, "from_members requires {key, value} objects, got number"},
		{`from_members([{value: 1}])`, "from_members record has no 'key'"},
		{`from_members([{key: 1, value: 1}])`, "from_members key must be a string, got number"},
		{`input.none < 3`, "1:12: absent is not allowed in comparison '<' (coalesce with '??' or test with present())"},
		{`3 >= absent`, "absent is not allowed in comparison '>='"},
		{`not (input.none <= 3)`, "absent is not allowed in comparison '<='"},
		{`[for x in [{a: 1}, {}] { where x.a > 0; yield x }]`, "1:36: absent is not allowed in comparison '>'"},
	}) {
		res := run_eval_src(t, c[0], &h, input)
		testing.expectf(t, res.status == .Error, "expected error for %s", c[0])
		msg := query.text_of(h.err.a) if (h.err.kind == .Raised && query.type_of(h.err.a) == .String) else h.err.detail
		testing.expectf(t, strings.contains(msg, c[1]), "expected %q in %q for %s", c[1], msg, c[0])
		release_result(&h, &res)
		query.clear_error(&h)
	}
}

@(test)
equality_same_is_and_temporal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `1 == 1.0`, `null`, `true`)
	expect_one(t, `absent == absent`, `null`, `true`)
	expect_one(t, `absent == null`, `null`, `false`)
	expect_one(t, `1 == '1'`, `null`, `false`)
	expect_one(t, `[1,2] == [1,2]`, `null`, `true`)
	expect_one(t, `{a: 1, b: 2} == {b: 2, a: 1}`, `null`, `true`)
	expect_one(t, `null in [null]`, `null`, `true`)
	expect_one(t, `absent in [1,2]`, `null`, `false`)
	expect_one(t, `2 in [1,2,3]`, `null`, `true`)
	expect_one(t, `2 not in [1,3]`, `null`, `true`)
	expect_one(t, `1 < 2`, `null`, `true`)
	expect_one(t, `null < 2`, `null`, `false`)
	expect_one(t, `null <= 2`, `null`, `false`)
	expect_one(t, `to_datetime('2026-01-01T01:00:00+01:00') == to_datetime('2026-01-01T00:00:00Z')`, `null`, `true`)
	expect_one(t, `to_datetime('2026-01-01T01:00:00+01:00') < to_datetime('2026-01-01T00:00:00.000000002Z')`, `null`, `true`)
	expect_one(t, `to_datetime('2026-01-01T00:00:00.000000001Z') < to_datetime('2026-01-01T00:00:00.000000002Z')`, `null`, `true`)
	// View identity and facts equality.
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, ok := build_json_input(&h, `{"a":{"x":1},"b":[10,20]}`)
	testing.expect(t, ok)
	defer query.release(&h, inp)
	res := run_eval_src(t, `input.a is input.a`, &h, inp)
	expect_json_values(t, &h, &res, []string{"true"})
	release_result(&h, &res)
	res = run_eval_src(t, `input.a is {x:1}`, &h, inp)
	expect_json_values(t, &h, &res, []string{"false"})
	release_result(&h, &res)
	res = run_eval_src(t, `input.a same {x:1}`, &h, inp)
	expect_json_values(t, &h, &res, []string{"true"})
	release_result(&h, &res)
}

// ---------------------------------------------------------------------------
// Paths, slicing, projection, interpolation, constructors, with
// ---------------------------------------------------------------------------

@(test)
paths_slices_projections_and_strings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_seq(t, `input.users[:2][*].email`, `{"users":[{"email":"a@x"},{"email":"b@x"},{"email":"c@x"}]}`, []string{`"a@x"`, `"b@x"`})
	expect_seq(t, `input[*].v`, `[{"v":1},{"v":2},{"v":3}]`, []string{`1`, `2`, `3`})
	expect_one(t, `input.nums[1:3]`, `{"nums":[10,20,30,40]}`, `[20,30]`)
	expect_one(t, `input.nums[-2:]`, `{"nums":[10,20,30,40]}`, `[30,40]`)
	expect_one(t, `'héllo'[1:4]`, `null`, `"éll"`)
		expect_one(t, `input.arr[0]`, `{"arr":[9,8]}`, `9`)
	expect_one(t, `input.arr[-1]`, `{"arr":[9,8]}`, `8`)
	expect_one(t, `input.arr[99] ?? null`, `{"arr":[9,8]}`, `null`)
	expect_one(t, `input.m?.missing ?? 'fallback'`, `{"m":{"a":1}}`, `"fallback"`)
	expect_one(t, `f"n={1 + 2} s={'x'} {{lit}}"`, `null`, `"n=3 s=x {lit}"`)
	expect_one(t, `f'raw {input.v} ''q'''`, `{"v":7}`, `"raw 7 'q'"`)
	expect_one(t, `[1, ...[2, 3], 4]`, `null`, `[1,2,3,4]`)
	expect_one(t, `{a: 1, ['k' + 'ey']: 2, ...input.o}`, `{"o":{"x":3}}`, `{"a":1,"key":2,"x":3}`)
	expect_one(t, `{a: 1, b: absent, c: null}`, `null`, `{"a":1,"c":null}`)
	expect_one(t, `8080 with { @comment: 'listen port' }`, `null`, `8080`)
	expect_one(t, `(8080 with { @comment: 'listen port' }).@comment`, `null`, `["listen port"]`)
	expect_one(t, `(8080 with { @comment: 'a' }).@comment`, `null`, `["a"]`)
	expect_one(t, `('x' with { &"data-kind": 'title' }).&"data-kind"`, `null`, `"title"`)
	expect_one(t, `(8080 with { @comment: 'a' }).@style ?? 'none'`, `null`, `"none"`)
	// `with` on a document view returns a derived view and preserves source.
	expect_one(t, `(input.a with { @comment: 'marked' }).@comment`, `{"a":1}`, `["marked"]`)
	expect_one(t, `input.a with { @comment: 'marked' }`, `{"a":1}`, `1`)
}

// ---------------------------------------------------------------------------
// Comprehensions, grouping, joins, match
// ---------------------------------------------------------------------------

@(test)
for_streaming_yield_first_limit_order :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_seq(t, `for x in input.xs { where x > 1; yield x * 10 }`, `{"xs":[1,2,3]}`, []string{`20`, `30`})
	expect_one(t, `first(for x in input.xs { where x > 1; yield x * 10 })`, `{"xs":[1,2,3]}`, `20`)
	expect_one(t, `present(first(for x in input.xs { where x > 99; yield x }))`, `{"xs":[1,2]}`, `false`)
	// `first` stops the loop at its first element: the raising `to_int('x')` is never evaluated.
	expect_one(t, `first(for x in [1, 'x'] { yield to_int(x) })`, `null`, `1`)
	expect_seq(t, `for x in input.xs { order by x desc; limit 2; yield x }`, `{"xs":[1,3,2]}`, []string{`3`, `2`})
	expect_seq(t, `for x in input.xs { limit 2; offset 1; yield x }`, `{"xs":[1,2,3,4]}`, []string{`2`, `3`})
	expect_seq(t, `for x in input.xs { limit 0; yield x }`, `{"xs":[1,2]}`, []string{})
	expect_seq(t, `for a in [1,2] { for b in [10,20] { yield a + b } }`, `null`, []string{`11`, `21`, `12`, `22`})
	expect_seq(t, `for a in [1,2,3] { yield first(for b in [a] { yield b * 2 }) }`, `null`, []string{`2`, `4`, `6`})
}

@(test)
group_nested_standalone :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `[group o in input.items into rows { yield { n: count(rows), s: sum(rows) } }]`, `{"items":[]}`, `[{"n":0,"s":null}]`)
	expect_one(t, `[group x in input.items by k = x.k into rows { let c = count(rows); yield { k, c } }]`, `{"items":[{"k":"a"},{"k":"b"},{"k":"a"}]}`, `[{"k":"a","c":2},{"k":"b","c":1}]`)
	expect_one(t, `{ groups: [group x in input.items by k = x.k into rows { yield { k, n: count(rows), first: first(rows) } }] }`, `{"items":[{"k":"a","v":1},{"k":"a","v":2},{"k":"b","v":3}]}`, `{"groups":[{"k":"a","n":2,"first":{"k":"a","v":1}},{"k":"b","n":1,"first":{"k":"b","v":3}}]}`)
	input := `{"orders":[{"region":"b","amt":10,"paid":true},{"region":"a","amt":5,"paid":true},{"region":"b","amt":1,"paid":false},{"region":"b","amt":20,"paid":true}]}`
	expect_one(t, `[for o in input.orders { where o.paid; group o by k = o.region into rows { yield { region: k, n: count(rows), amount: sum(rows[*].amt), avg: avg(rows[*].amt) } } }]`, input, `[{"region":"b","n":2,"amount":30,"avg":15},{"region":"a","n":1,"amount":5,"avg":5}]`)
	expect_one(t, `[group o in input.orders by k = o.region into rows { order by k; yield { region: k, n: count(rows) } }]`, input, `[{"region":"a","n":1},{"region":"b","n":3}]`)
}

@(test)
join_kinds_and_unmatched_present :: proc(t: ^testing.T) {
	testkit.deadline(t)
	input := `{"orders":[{"id":1,"cid":10},{"id":2,"cid":20},{"id":3,"cid":30}],"custs":[{"id":10,"name":"a"},{"id":10,"name":"a2"},{"id":20,"name":"b"}]}`
	expect_seq(t, `for o in input.orders { join c in input.custs on o.cid == c.id; yield { id: o.id, name: c.name } }`, input, []string{`{"id":1,"name":"a"}`, `{"id":1,"name":"a2"}`, `{"id":2,"name":"b"}`})
	expect_seq(t, `for o in input.orders { left_join c in input.custs on o.cid == c.id; yield { id: o.id, has: present(c), name: c.name ?? null } }`, input, []string{`{"id":1,"has":true,"name":"a"}`, `{"id":1,"has":true,"name":"a2"}`, `{"id":2,"has":true,"name":"b"}`, `{"id":3,"has":false,"name":null}`})
	expect_seq(t, `for o in input.orders { semi_join c in input.custs on o.cid == c.id; yield o.id }`, input, []string{`1`, `2`})
	expect_seq(t, `for o in input.orders { anti_join c in input.custs on o.cid == c.id; yield o.id }`, input, []string{`3`})
	// Non-equi nested loop fallback.
	expect_seq(t, `for o in input.orders { join c in input.custs on o.cid > c.id; yield o.id }`, input, []string{`2`, `2`, `3`, `3`, `3`})
}

@(test)
match_regex_glob_structural_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `match '2026-12-18' { ~r/(?<y>[0-9]{4})-(?<m>[0-9]{2})/ -> f"{y}/{m}", _ -> 'none' }`, `null`, `"2026/12"`)
	expect_one(t, `match 'prod-web' { ~g/prod-*/ -> 'prod', _ -> 'other' }`, `null`, `"prod"`)
	expect_one(t, `match { a: 1, b: 2, c: 3 } { { a: x, ...rest } -> [x, rest], _ -> [] }`, `null`, `[1,{"b":2,"c":3}]`)
	expect_one(t, `match [1,2,3,4] { [h, ...rest] if h > 0 -> { h, n: count(rest) }, _ -> null }`, `null`, `{"h":1,"n":3}`)
	expect_one(t, `match 5 { x if x > 10 -> 'big', x if x > 3 -> 'mid', _ -> 'small' }`, `null`, `"mid"`)
	expect_one(t, `match 'abc' { ~r/^(?<x>a)/ -> x, _ -> null }`, `null`, `"a"`)
}

// ---------------------------------------------------------------------------
// Shapes, builtins, budgets
// ---------------------------------------------------------------------------

@(test)
shape_validation_and_typed_let :: proc(t: ^testing.T) {
	testkit.deadline(t)
	shape_src := `
shape Order { id: int, amount: float, note?: string? }
input: [Order];
for o in input { yield o.amount }
`
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, ok := build_json_input(&h, `[{"id":1,"amount":10},{"id":2,"amount":2.5}]`)
	testing.expect(t, ok)
	defer query.release(&h, inp)
	res := run_eval_src(t, shape_src, &h, inp)
	expect_json_values(t, &h, &res, []string{`10`, `2.5`})
	release_result(&h, &res)
	// Invalid: amount string.
	inp2, ok2 := build_json_input(&h, `[{"id":1,"amount":"x"}]`)
	testing.expect(t, ok2)
	defer query.release(&h, inp2)
	res = run_eval_src(t, shape_src, &h, inp2)
	testing.expect_value(t, res.status, query.Status.Error)
	release_result(&h, &res)
	// Typed let validation.
	expect_one(t, `let x: int = 42; x`, `null`, `42`)
	h2: query.Heap
	query.heap_init(&h2, context.allocator)
	defer query.heap_destroy(&h2)
	res2 := run_eval_src(t, `let x: int = '42'; x`, &h2, query.NULL)
	testing.expect_value(t, res2.status, query.Status.Error)
	release_result(&h2, &res2)
	res2 = run_eval_src(t, `let x: float? = null; x`, &h2, query.NULL)
	expect_json_values(t, &h2, &res2, []string{`null`})
	release_result(&h2, &res2)
}

@(test)
typed_def_params_check_at_call :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	cases := [?][3]string{
		{`def f(x: int) = x; f(input)`, `"1"`, "parameter 'x' of 'f' validation failed at /"},
		{`shape P { x: int }; def f(k, p: P) = p.x; f(1, input)`, `{"x":"a"}`, "parameter 'p' of 'f' validation failed at /x"},
		{`def f(x: int) = x; [f(input[*])]`, `[1, "2"]`, "parameter 'x' of 'f' validation failed"},
		{`def f(xs: seq) = count(xs); f(input)`, `{"a":1}`, "single value passed to sequence parameter 'xs' of 'f' (got object)"},
		{`def f(k, xs: seq) = count(xs); f(1, input.missing)`, `{}`, "single value passed to sequence parameter 'xs' of 'f'"},
	}
	for tc in cases {
		inp, ok := build_json_input(&h, tc[1])
		testing.expect(t, ok)
		res := run_eval_src(t, tc[0], &h, inp)
		testing.expectf(t, res.status == .Error, "expected error for %s on %s", tc[0], tc[1])
		msg := query.text_of(h.err.a) if (h.err.kind == .Raised && query.type_of(h.err.a) == .String) else h.err.detail
		testing.expectf(t, strings.contains(msg, tc[2]), "%s: got %q", tc[0], msg)
		release_result(&h, &res)
		query.clear_error(&h)
		query.release(&h, inp)
	}
	expect_one(t, `def f(x: int?, y: any) = [x, y]; f(null, absent ?? 2)`, `null`, `[null,2]`)
	expect_one(t, `def f(p: { a: int, ... }) = p.a; f(input)`, `{"a":1,"b":2}`, `1`)
}

@(test)
shared_builtins_smoke :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `trim('  hi  ')`, `null`, `"hi"`)
	expect_one(t, `lower('ABC')`, `null`, `"abc"`)
	expect_one(t, `upper('abc')`, `null`, `"ABC"`)
	expect_one(t, `split('a,b,c', ',')`, `null`, `["a","b","c"]`)
	expect_one(t, `str_join(['a', 1, null, 'b'], '-')`, `null`, `"a-1-b"`)
	expect_one(t, `replace('a-b-a', 'a', 'x')`, `null`, `"x-b-x"`)
	expect_one(t, `starts_with('hello', 'he')`, `null`, `true`)
	expect_one(t, `ends_with('hello', 'lo')`, `null`, `true`)
	expect_one(t, `substr('abcdef', 1, 3)`, `null`, `"bcd"`)
	expect_one(t, `[keys({b:2,a:1})]`, `null`, `[["a","b"]]`)
	expect_one(t, `members({a:1})`, `null`, `[{"key":"a","value":1}]`)
	expect_one(t, `has({a:1}, 'a')`, `null`, `true`)
	expect_one(t, `type(1)`, `null`, `"number"`)
	expect_one(t, `present(null)`, `null`, `true`)
	expect_one(t, `present(absent)`, `null`, `false`)
	expect_one(t, `is_empty([])`, `null`, `true`)
	expect_one(t, `nullif(1, 1)`, `null`, `null`)
	expect_one(t, `nullif(1, 2)`, `null`, `1`)
	expect_one(t, `distinct([1,2,1,3,2])`, `null`, `[1,2,3]`)
	expect_one(t, `sort([3,1,2])`, `null`, `[1,2,3]`)
	expect_one(t, `sort([3,1,2], 'desc')`, `null`, `[3,2,1]`)
	expect_one(t, `reverse([1,2,3])`, `null`, `[3,2,1]`)
	expect_one(t, `flatten([[1,2],[3]])`, `null`, `[1,2,3]`)
	expect_one(t, `chunk([1,2,3,4,5], 2)`, `null`, `[[1,2],[3,4],[5]]`)
	expect_one(t, `union([1,2], [2,3])`, `null`, `[1,2,3]`)
	expect_one(t, `intersect([1,2,3], [2,3,4])`, `null`, `[2,3]`)
	expect_one(t, `except([1,2,3], [2])`, `null`, `[1,3]`)
	expect_one(t, `deep_merge({a:{x:1}}, {a:{y:2}})`, `null`, `{"a":{"x":1,"y":2}}`)
	expect_one(t, `flatten_keys({a:{b:1}})`, `null`, `{"a.b":1}`)
	expect_one(t, `unflatten_keys({'a.b':1})`, `null`, `{"a":{"b":1}}`)
	expect_one(t, `rename_keys({a:1}, {a:'b'})`, `null`, `{"b":1}`)
	expect_one(t, `prune_nulls({a:null,b:1})`, `null`, `{"b":1}`)
	expect_one(t, `count([1,null,2])`, `null`, `3`)
	expect_one(t, `count(for x in [1,2,3] { yield x })`, `null`, `3`)
	expect_one(t, `sum([1,2,3])`, `null`, `6`)
	expect_one(t, `avg([1,2,3])`, `null`, `2`)
	expect_one(t, `avg([1,2])`, `null`, `1.5`)
	expect_one(t, `min([3,1,2])`, `null`, `1`)
	expect_one(t, `max([3,1,2])`, `null`, `3`)
	expect_one(t, `first([9,8])`, `null`, `9`)
	expect_one(t, `last([9,8])`, `null`, `8`)
	expect_one(t, `present(first([]))`, `null`, `false`)
	expect_one(t, `present(last([]))`, `null`, `false`)
	expect_one(t, `collect(for x in [1,2] { yield x })`, `null`, `[1,2]`)
	expect_one(t, `any([true,false])`, `null`, `true`)
	expect_one(t, `all([true,true])`, `null`, `true`)
	expect_one(t, `percentile([1,2,3,4], 0.5)`, `null`, `2.5`)
	expect_one(t, `median([1,2,3,4])`, `null`, `2.5`)
	expect_one(t, `variance([2,4,6])`, `null`, `2.6666666666666665`)
	expect_one(t, `round(stddev([2,4,6]) * 1000)`, `null`, `1633`)
	expect_one(t, `abs(-3)`, `null`, `3`)
	expect_one(t, `floor(1.9)`, `null`, `1`)
	expect_one(t, `ceil(1.1)`, `null`, `2`)
	expect_one(t, `round(1.5)`, `null`, `2`)
	expect_one(t, `trunc(-1.9)`, `null`, `-1`)
	expect_one(t, `sqrt(9)`, `null`, `3`)
	expect_one(t, `pow(2, 3)`, `null`, `8`)
	expect_one(t, `clamp(10, 0, 5)`, `null`, `5`)
	expect_one(t, `to_string(42)`, `null`, `"42"`)
	expect_one(t, `to_string([1,2])`, `null`, `"[1,2]"`)
	expect_one(t, `to_int('42')`, `null`, `42`)
	expect_one(t, `to_int(-3.9)`, `null`, `-3`)
	expect_one(t, `to_float('3.5')`, `null`, `3.5`)
	expect_one(t, `to_number('42')`, `null`, `42`)
	expect_one(t, `to_bool('true')`, `null`, `true`)
	expect_one(t, `byte_length(to_bytes('hé'))`, `null`, `3`)
	expect_one(t, `try_int('bad') ?? 7`, `null`, `7`)
	}

// ---------------------------------------------------------------------------
// Extended coverage
// ---------------------------------------------------------------------------

@(test)
regex_builtins :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `regex_match('abc123', ~r/(?<num>[0-9]+)/).value`, `null`, `"123"`)
	expect_one(t, `regex_match('abc123', ~r/(?<num>[0-9]+)/).offset`, `null`, `3`)
	expect_one(t, `regex_match('abc123', ~r/(?<num>[0-9]+)/).length`, `null`, `3`)
	expect_one(t, `regex_match('abc123', ~r/(?<num>[0-9]+)/).captures.num`, `null`, `"123"`)
	expect_one(t, `regex_match('abc', ~r/[0-9]+/)`, `null`, `null`)
	expect_one(t, `regex_capture('2026-12', ~r/(?<y>[0-9]{4})-(?<m>[0-9]{2})/)`, `null`, `{"y":"2026","m":"12"}`)
	expect_one(t, `regex_replace('a1b2', ~r/[0-9]/, 'X')`, `null`, `"aXb2"`)
	expect_one(t, `regex_replace_all('a1b2', ~r/(?<d>[0-9])/, '(${d})')`, `null`, `"a(1)b(2)"`)
	expect_one(t, `regex_match('ABC', '[a-z]+', 'i').value`, `null`, `"ABC"`)
	expect_one(t, `matches('prod-web', ~g/prod-*/)`, `null`, `true`)
	expect_one(t, `matches('abc', ~r/b/)`, `null`, `true`)
	expect_one(t, `matches('abc', 'bc')`, `null`, `true`)
	expect_one(t, `matches('abc', ~g/x*/)`, `null`, `false`)
	expect_one(t, `matches(42, ~r/4/)`, `null`, `false`)
	expect_one(t, `matches({a: 1}, ~p{ a: 1 })`, `null`, `true`)
	expect_one(t, `match [1,2,3] { [1, ...rest] -> count(rest), _ -> -1 }`, `null`, `2`)
	expect_one(t, `matches({a: 1, b: 2}, ~p{ a: 1, ...rest })`, `null`, `true`)
}

@(test)
defs_sequence_lets_and_nested_flow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `def twice(x) = x * 2; twice(21)`, `null`, `42`)
	expect_one(t, `def total(xs: seq) = sum(xs); total(for x in [1,2,3] { yield x })`, `null`, `6`)
	expect_one(t, `def total(xs: seq) = sum(xs); total([1, 2, 3])`, `null`, `6`)
	expect_one(t, `def total(xs: seq) = sum(xs); total(input)`, `[4, 5]`, `9`)
	expect_one(t, `def evens(xs) = for x in xs { where x % 2 == 0; yield x }; [evens([1,2,3,4])]`, `null`, `[2,4]`)
	expect_one(t, `let ev = for x in [1,2,3,4] { where x % 2 == 0; yield x }; count(ev)`, `null`, `2`)
	expect_one(t, `let ev = for x in [1,2,3,4] { where x % 2 == 0; yield x }; [ev]`, `null`, `[2,4]`)
	expect_one(t, `[for a in [1,2,3] { for b in [a, a * 10] { yield b } }]`, `null`, `[1,10,2,20,3,30]`)
	expect_one(t, `first(for a in [1,2,3] { where a > 1; yield a })`, `null`, `2`)
}

@(test)
order_group_join_nulls_and_temporal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_seq(t, `for x in input.xs { order by x; yield x }`, `{"xs":[3,null,1]}`, []string{`1`, `3`, `null`})
	expect_seq(t, `for x in input.xs { order by x desc; yield x }`, `{"xs":[3,null,1]}`, []string{`3`, `1`, `null`})
	expect_seq(t, `for x in input.xs { order by x nulls first; yield x }`, `{"xs":[3,null,1]}`, []string{`null`, `1`, `3`})
	expect_seq(t, `for e in input.events { order by to_datetime(e.at); yield e.id }`, `{"events":[{"id":"a","at":"2026-01-01T01:00:00+01:00"},{"id":"b","at":"2026-01-01T00:00:00.000000001Z"},{"id":"c","at":"2025-12-31T23:00:00Z"}]}`, []string{`"c"`, `"a"`, `"b"`})
	expect_one(t, `[group e in input.events by k = to_datetime(e.at) into rows { yield count(rows) }]`, `{"events":[{"at":"2026-01-01T01:00:00+01:00"},{"at":"2026-01-01T00:00:00Z"},{"at":"2026-01-01T00:00:00.000000001Z"}]}`, `[2,1]`)
	expect_one(t, `[group x in input.items by k = x.k into rows { yield count(rows) }]`, `{"items":[{"k":null},{"v":1},{"k":"a"}]}`, `[1,1,1]`)
	expect_seq(t, `for a in input.a { join b in input.b on to_datetime(a.t) == to_datetime(b.t); yield a.id + b.id }`, `{"a":[{"id":"1","t":"2026-01-01T01:00:00+01:00"}],"b":[{"id":"2","t":"2026-01-01T00:00:00Z"}]}`, []string{`"12"`})
	expect_one(t, `first(sort([1, sqrt(-1), 0])) == sqrt(-1)`, `null`, `true`)
	expect_one(t, `sqrt(-1) == sqrt(-1)`, `null`, `true`)
	expect_one(t, `sqrt(-1) < 0`, `null`, `false`)
}

@(test)
with_clear_repeat_absent_and_facts_views :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `(8080 with { @comment: ['a', 'b'] }).@comment`, `null`, `["a","b"]`)
	expect_one(t, `(8080 with { @comment: 'a' } with { @comment: [] }).@comment`, `null`, `[]`)
	expect_one(t, `count((8080 with { @comment: 'a' } with { @comment: [] }).@comment)`, `null`, `0`)
	expect_one(t, `facts(8080 with { @comment: 'x' })`, `null`, `[{"kind":"comment","value":"x"}]`)
	expect_one(t, `(8080 with { &data: 'v' }).&data`, `null`, `"v"`)
	expect_one(t, `attr(8080 with { &data: 'v' }, 'data')`, `null`, `"v"`)
	expect_one(t, `fact(8080 with { @comment: 'x' }, 'comment')`, `null`, `["x"]`)
	expect_one(t, `(copy_facts(1, 8080 with { @comment: 'copied' })).@comment`, `null`, `["copied"]`)
	expect_one(t, `count((plain(8080 with { @comment: 'a' })).@comment)`, `null`, `0`)
	expect_one(t, `source_format(input)`, `{"a":1}`, `{"format":"json"}`)
	expect_one(t, `type(loc(input.a).offset)`, `{"a":1}`, `"number"`)
	expect_one(t, `present(loc(42))`, `null`, `false`)
	expect_one(t, `raw(input)`, `{"a":1}`, `"{\"a\":1}"`)
	expect_one(t, `text('hi')`, `null`, `"hi"`)
	expect_one(t, `text([1, 2])`, `null`, `"1\n2"`)
	// absent with evaluates entries for errors.
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	res := run_eval_src(t, `absent with { @comment: 1 / 0 }`, &h, query.NULL)
	testing.expect_value(t, res.status, query.Status.Error)
	release_result(&h, &res)
}

@(test)
conversions_math_and_collections_more :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `trim('xxhixx', 'x')`, `null`, `"hi"`)
	expect_one(t, `ltrim('  hi  ')`, `null`, `"hi  "`)
	expect_one(t, `rtrim('  hi  ')`, `null`, `"  hi"`)
	expect_one(t, `substr('abcdef', -2)`, `null`, `"ef"`)
	expect_one(t, `substr('abcdef', 1, -1)`, `null`, `""`)
	expect_one(t, `round(2.5)`, `null`, `3`)
	expect_one(t, `round(-2.5)`, `null`, `-3`)
	expect_one(t, `round(1234, -2)`, `null`, `1200`)
	expect_one(t, `pad_left('7', 3, '0')`, `null`, `"007"`)
	expect_one(t, `pad_right('7', 3, '.')`, `null`, `"7.."`)
	expect_one(t, `to_snake('HTTPServer')`, `null`, `"http_server"`)
	expect_one(t, `to_camel('http_server')`, `null`, `"httpServer"`)
	expect_one(t, `to_kebab('http_server')`, `null`, `"http-server"`)
	expect_one(t, `to_pascal('http_server')`, `null`, `"HttpServer"`)
	expect_one(t, `grapheme_length('hé')`, `null`, `2`)
	expect_one(t, `graphemes('ab')`, `null`, `["a","b"]`)
	expect_one(t, `grapheme_slice('abcd', 1, 3)`, `null`, `"bc"`)
	expect_one(t, `codepoint_length('hé')`, `null`, `2`)
	expect_one(t, `byte_length('hé')`, `null`, `3`)
	expect_one(t, `byte_length(to_bytes('hello')[1:3])`, `null`, `2`)
	expect_one(t, `to_int('123456789012345678901234567890')`, `null`, `123456789012345678901234567890`)
	expect_one(t, `to_bool(0)`, `null`, `false`)
	expect_one(t, `to_bool('FALSE')`, `null`, `false`)
	expect_one(t, `try_float('x') ?? 1.5`, `null`, `1.5`)
	expect_one(t, `try_bool(absent) == absent`, `null`, `true`)
	expect_one(t, `to_date('2026-01-02') == to_date('2026-01-02')`, `null`, `true`)
	expect_one(t, `type(to_datetime('2026-01-02T03:04:05Z'))`, `null`, `"datetime"`)
	expect_one(t, `from_rfc3339('1970-01-02T00:00:00Z')`, `null`, `86400`)
	expect_one(t, `to_rfc3339(86400)`, `null`, `"1970-01-02T00:00:00Z"`)
	expect_one(t, `date_trunc('2026-12-10T14:23:45Z', 'hour')`, `null`, `"2026-12-10T14:00:00Z"`)
	expect_one(t, `date_part('2026-12-10T14:23:45Z', 'month')`, `null`, `12`)
	expect_one(t, `parse_duration('1h30m')`, `null`, `5400`)
	expect_one(t, `format_duration(5400)`, `null`, `"1h30m"`)
	expect_one(t, `sha256('abc')`, `null`, `"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"`)
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		res := run_eval_src(t, "hmac_sha256(input, 'Jefe')", &h, query.bytes_borrowed(transmute([]u8)string("what do ya want for nothing?")))
		defer release_result(&h, &res)
		expect_json_values(t, &h, &res, []string{`"5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"`})
	}
	expect_one(t, `md5('abc')`, `null`, `"900150983cd24fb0d6963f7d28e17f72"`)
	expect_one(t, `hex_encode('ab')`, `null`, `"6162"`)
	expect_one(t, `hex_decode('6162')`, `null`, `"ab"`)
	expect_one(t, `base64_encode('hello')`, `null`, `"aGVsbG8="`)
	expect_one(t, `base64_decode('aGVsbG8=')`, `null`, `"hello"`)
	expect_one(t, `uri_encode('a b')`, `null`, `"a%20b"`)
	expect_one(t, `uri_decode('a%20b')`, `null`, `"a b"`)
	expect_one(t, `html_escape('<a>')`, `null`, `"&lt;a&gt;"`)
	expect_one(t, `parse_url('https://example.com:8080/a?q=1#f').port`, `null`, `8080`)
	expect_one(t, `parse_query_string('a=1&b=2').b`, `null`, `"2"`)
	expect_one(t, `parse_logfmt('a=1 b=two').b`, `null`, `"two"`)
	expect_one(t, `numfmt(1234, '%,d')`, `null`, `"1,234"`)
	expect_one(t, `ip_valid('127.0.0.1')`, `null`, `true`)
	expect_one(t, `ip_class('10.0.0.1')`, `null`, `"private"`)
	expect_one(t, `ip_canonical('0:0:0:0:0:0:0:1')`, `null`, `"::1"`)
	expect_one(t, `ip_in_cidr('10.0.0.5', '10.0.0.0/8')`, `null`, `true`)
	expect_one(t, `union(for x in [1,2] { yield x }, for y in [2,3] { yield y })`, `null`, `[1,2,3]`)
	expect_one(t, `frequency([1,1,2])`, `null`, `[{"value":1,"count":2},{"value":2,"count":1}]`)
	expect_one(t, `summary([1,2,3])`, `null`, `{"count":3,"min":1,"p25":1.5,"median":2,"p75":2.5,"max":3,"mean":2,"stddev":0.816496580927726,"sum":6}`)
	expect_one(t, `mode([1,1,2])`, `null`, `1`)
	expect_one(t, `mad([1,2,3])`, `null`, `1`)
	expect_one(t, `iqr([1,2,3,4])`, `null`, `1.5`)
	expect_one(t, `corr([1,2,3], [2,4,6])`, `null`, `1`)
	expect_one(t, `linreg([1,2,3], [2,4,6]).slope`, `null`, `2`)
	expect_one(t, `zscore([1,2,3])`, `null`, `[-1.224744871391589,0,1.224744871391589]`)
	expect_one(t, `minmax_scale([1,2,3])`, `null`, `[0,0.5,1]`)
}

@(test)
sequence_builtin_zip_and_search :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `[zip([1,2], [3,4])]`, `null`, `[[1,3],[2,4]]`)
	expect_seq(t, `for p in zip([1,2], [3,4]) { yield p[0] + p[1] }`, `null`, []string{`4`, `6`})
	expect_seq(t, `search('a1b22', ~r/[0-9]+/).value`, `null`, []string{`"1"`, `"22"`})
	expect_seq(t, `for m in search('a1b22', ~r/(?<d>[0-9]+)/) { yield m.captures.d }`, `null`, []string{`"1"`, `"22"`})
	expect_seq(t, `search('ababa', 'ba').offset`, `null`, []string{`1`, `3`})
}

@(test)
host_codec_hooks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	state: tc_host_state
	host := query.Embed_Host{
		data = &state,
		decode = tc_host_decode,
		encode = tc_host_encode,
	}
	opts := sq.Eval_Options{host = &host}
	res := run_eval_src(t, `decode('x', 'test')`, &h, query.NULL, opts)
	expect_json_values(t, &h, &res, []string{`"dec:x"`})
	release_result(&h, &res)
	testing.expect_value(t, state.calls, 1)
	res = run_eval_src(t, `encode(42, 'test')`, &h, query.NULL, opts)
	expect_json_values(t, &h, &res, []string{`"enc:42"`})
	release_result(&h, &res)
	testing.expect_value(t, state.calls, 2)
	res = run_eval_src(t, `decode('x', 'test')`, &h, query.NULL)
	testing.expect_value(t, res.status, query.Status.Error)
	release_result(&h, &res)
}

tc_host_state :: struct { calls: int }

tc_host_decode :: proc(data: rawptr, h: ^query.Heap, fmt_name: string, input: query.Value, budget: tape.Budget) -> (query.Value, query.Status) {
	st := (^tc_host_state)(data)
	st.calls += 1
	if fmt_name != "test" {
		return query.NULL, query.fail(h, .Types, .None)
	}
	s := query.text_of(input)
	b: [dynamic]u8
	b.allocator = query.heap_allocator(h)
	append(&b, "dec:")
	append(&b, s)
	v, err := query.text_value(h, string(b[:]))
	delete(b)
	return v, err
}

tc_host_encode :: proc(data: rawptr, h: ^query.Heap, fmt_name: string, input: query.Value, budget: tape.Budget) -> (query.Value, query.Status) {
	st := (^tc_host_state)(data)
	st.calls += 1
	if fmt_name != "test" {
		return query.NULL, query.fail(h, .Types, .None)
	}
	b: [dynamic]u8
	b.allocator = query.heap_allocator(h)
	append(&b, "enc:")
	if wst := query.write_json(h, &b, input, {}); wst != .Ok {
		delete(b)
		return query.NULL, wst
	}
	v, err := query.text_value(h, string(b[:]))
	delete(b)
	return v, err
}

@(test)
budget_enforcement_steps_and_memory :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, ok := build_json_input(&h, `{"xs":[1,2,3,4,5,6,7,8,9,10]}`)
	testing.expect(t, ok)
	defer query.release(&h, inp)
	sb := query.step_budget_init(5, nil)
	opts := sq.Eval_Options{steps = &sb}
	res := run_eval_src(t, `for x in input.xs { yield x * 2 }`, &h, inp, opts)
	testing.expect_value(t, res.status, query.Status.Error)
	testing.expect_value(t, res.err_kind, query.Error_Kind.Budget)
	testing.expect_value(t, res.err_budget, tape.Budget_Kind.Steps)
	release_result(&h, &res)

	// Algebraic group over many rows under a tight heap budget does not materialize rows.
	h2: query.Heap
	query.heap_init(&h2, context.allocator, 16 * 1024)
	defer query.heap_destroy(&h2)
	big: [dynamic]u8
	defer delete(big)
	append(&big, '[')
	for i in 0 ..< 200 {
		if i > 0 { append(&big, ',') }
		append(&big, ..transmute([]u8)string(`{"k":"a","v":1}`))
	}
	append(&big, ']')
	inp2, ok2 := build_json_input(&h2, string(big[:]))
	testing.expect(t, ok2)
	defer query.release(&h2, inp2)
	res2 := run_eval_src(t, `[group x in input by k = x.k into rows { yield { n: count(rows), s: sum(rows[*].v) } }]`, &h2, inp2)
	expect_json_values(t, &h2, &res2, []string{`[{"n":200,"s":200}]`})
	release_result(&h2, &res2)
}

@(test)
error_paths_release_cleanly :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, ok := build_json_input(&h, `{"orders":[{"id":1}],"other":1}`)
	testing.expect(t, ok)
	defer query.release(&h, inp)
	bad_srcs := [?]string{
		`for x in input.orders { yield x[0] }`,
		`for x in input.orders { yield lower(x) }`,
		`group x in input.orders into rows { yield 1 / 0 }`,
		`match 1 { 2 -> 'no' }`,
		`for o in input.orders { join c in input.other on o.id == c.id; yield o.id }`,
		`regex_replace('a', ~r/a/, '$9')`,
		`[absent]`,
	}
	for src in bad_srcs {
		res := run_eval_src(t, src, &h, inp)
		testing.expectf(t, res.status == .Error || !res.compile_ok, "expected failure for: %s", src)
		release_result(&h, &res)
		query.clear_error(&h)
	}
}


@(test)
order_top_k_stability_and_offset :: proc(t: ^testing.T) {
	testkit.deadline(t)
	input := `{"items":[{"id":1,"k":1},{"id":2,"k":2},{"id":3,"k":1},{"id":4,"k":1}]}`
	expect_seq(t, `for x in input.items { order by x.k; limit 2; yield x.id }`, input, []string{`1`, `3`})
	expect_seq(t, `for x in input.items { order by x.k desc; limit 2; yield x.id }`, input, []string{`2`, `1`})
	expect_seq(t, `for x in input.items { order by x.k; limit 2; offset 1; yield x.id }`, input, []string{`3`, `4`})
	expect_seq(t, `for x in input.xs { order by x; limit 2; offset 1; yield x }`, `{"xs":[3,1,4,2]}`, []string{`2`, `3`})
	// Group ordered body with limit uses the same barrier.
	expect_one(t, `[group x in input.items by k = x.k into rows { order by k desc; limit 1; yield { k, n: count(rows) } }]`, input, `[{"k":2,"n":1}]`)
}

@(test)
sum_neumaier_and_overflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `sum([1e16, 1, -1e16]) == 1`, `null`, `true`)
	expect_one(t, `sum([9007199254740993, 1])`, `null`, `9007199254740994`)
	expect_one(t, `sum([9223372036854775807, 1]) > 9e18`, `null`, `true`)
	expect_one(t, `round(avg([1e16, 1, -1e16]) * 3) == 1`, `null`, `true`)
	expect_one(t, `sum([null, 1, 2])`, `null`, `3`)
	expect_one(t, `min([null])`, `null`, `null`)
	expect_one(t, `all([])`, `null`, `true`)
	expect_one(t, `any([false, null])`, `null`, `false`)
	expect_one(t, `collect([1, null])`, `null`, `[1,null]`)
}

@(test)
split_empty_and_to_int_signs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `split('', ',')`, `null`, `[""]`)
	expect_one(t, `split('a,b,c', ',', 1)`, `null`, `["a","b,c"]`)
	expect_one(t, `to_int(' +42 ')`, `null`, `42`)
	expect_one(t, `to_int('-0')`, `null`, `0`)
	expect_one(t, `type(args)`, `null`, `"object"`)
	expect_one(t, `args.x ?? 5`, `null`, `5`)
}

@(test)
source_declarations_and_tiny_memory_error :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	srcs := map[string]query.Value{}
	srcs.allocator = context.allocator
	srcs["seed"] = query.int_value(7)
	opts := sq.Eval_Options{sources = srcs}
	res := run_eval_src(t, `source s: int = 'seed'; s + 1`, &h, query.NULL, opts)
	expect_json_values(t, &h, &res, []string{`8`})
	release_result(&h, &res)
	delete(srcs)

	h2: query.Heap
	query.heap_init(&h2, context.allocator, 1)
	res2 := run_eval_src(t, `[1, 2]`, &h2, query.NULL)
	testing.expect_value(t, res2.status, query.Status.Error)
	testing.expect_value(t, res2.err_kind, query.Error_Kind.Memory)
	release_result(&h2, &res2)
	query.heap_destroy(&h2)
}

@(test)
streaming_sink_early_stop_and_algebra_topk_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, ok := build_json_input(&h, `{"xs":[1,2,3,4,5,6,7,8,9,10]}`)
	testing.expect(t, ok)
	defer query.release(&h, inp)
	prog, errs := sq.compile(`for x in input.xs { yield x }`, {}, context.allocator)
	testing.expect_value(t, len(errs), 0)
	if len(errs) == 0 {
		defer sq.destroy_program(prog)
		stop_sink: Stop_Sink
		st := sq.eval(prog, &h, sq.Eval_Options{input = inp}, stop_sink_cb, &stop_sink)
		testing.expect_value(t, st, query.Status.Ok)
		testing.expect_value(t, len(stop_sink.vals), 2)
		for v in stop_sink.vals { query.release(&h, v) }
		delete(stop_sink.vals)
	} else {
		sq.destroy_errors(errs, context.allocator)
	}
	query.clear_error(&h)

	// Top-K order over many rows stays within a tight heap budget.
	h2: query.Heap
	query.heap_init(&h2, context.allocator, 16 * 1024)
	defer query.heap_destroy(&h2)
	big: [dynamic]u8
	defer delete(big)
	append(&big, '[')
	for i in 0 ..< 300 {
		if i > 0 { append(&big, ',') }
		append(&big, ..transmute([]u8)string(`{"v":1}`))
	}
	append(&big, ']')
	inp2, ok2 := build_json_input(&h2, string(big[:]))
	testing.expect(t, ok2)
	defer query.release(&h2, inp2)
	res := run_eval_src(t, `[for x in input { order by x.v desc; limit 2; yield x.v }]`, &h2, inp2)
	expect_json_values(t, &h2, &res, []string{`[1,1]`})
	release_result(&h2, &res)
}

Stop_Sink :: struct {
	vals:  [dynamic]query.Value,
	limit: int,
}

stop_sink_cb :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
	s := (^Stop_Sink)(raw)
	append(&s.vals, v)
	if len(s.vals) >= 2 { return false, .Ok }
	return true, .Ok
}

@(test)
attrs_facts_style_and_pattern_value_reuse :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `(1 with { @style: 'plain' }).@style`, `null`, `"plain"`)
	expect_one(t, `(8080 with { &a: '1', &b: '2' }).@attrs`, `null`, `[{"name":"a","value":"1"},{"name":"b","value":"2"}]`)
	expect_one(t, `let p = ~r/(?<x>[a-z]+)/; regex_capture('123abc', p).x`, `null`, `"abc"`)
	expect_one(t, `let p = ~g/foo*/; matches('fooo', p)`, `null`, `true`)
	expect_one(t, `(8080 with { @comment: 'a' }) same (8080 with { @comment: 'a' })`, `null`, `true`)
	expect_one(t, `(8080 with { @comment: 'a' }) same (8080 with { @comment: 'b' })`, `null`, `false`)
}

@(test)
algebraic_group_with_order_and_limit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	input := `{"items":[{"k":"b","v":1},{"k":"a","v":2},{"k":"b","v":3},{"k":"a","v":4}]}`
	expect_one(t, `[group x in input.items by k = x.k into rows { order by k desc; limit 1; yield { k, n: count(rows), s: sum(rows[*].v) } }]`, input, `[{"k":"b","n":2,"s":4}]`)
	expect_one(t, `[group x in input.items by k = x.k into rows { where count(rows) > 1; limit 1; yield { k, n: count(rows) } }]`, input, `[{"k":"b","n":2}]`)
}

@(test)
short_circuit_and_absent_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `false and 1 / 0`, `null`, `false`)
	expect_one(t, `true or 1 / 0`, `null`, `true`)
	expect_one(t, `if true then 1 else 1 / 0`, `null`, `1`)
	expect_one(t, `1 ?? (1 / 0)`, `null`, `1`)
	expect_one(t, `{ a: if false then 1, b: 2 }`, `null`, `{"b":2}`)
	expect_one(t, `(absent with { @comment: 'x' }) ?? 'ok'`, `null`, `"ok"`)
	expect_one(t, `first(for o in input.orders { group o by k = o.region into rows { yield count(rows) } })`, `{"orders":[{"region":"b"},{"region":"a"},{"region":"b"}]}`, `2`)
	expect_one(t, `match input { ~r/^(?<x>a)/ -> 1, _ -> 2 }`, `{"v":"a"}`, `2`)
	expect_one(t, `let x = 1; match x { ~r/1/ -> 'yes', _ -> 'no' }`, `null`, `"no"`)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	res := run_eval_src(t, `absent same absent`, &h, query.NULL)
	testing.expect_value(t, res.status, query.Status.Error)
	release_result(&h, &res)
	res = run_eval_src(t, `present(1) is present(1)`, &h, query.NULL)
	expect_json_values(t, &h, &res, []string{`false`})
	release_result(&h, &res)
}

@(test)
streaming_aggregates_over_sequences :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `count(for x in [1,2,3,4] { yield x })`, `null`, `4`)
	expect_one(t, `sum(for x in [1,2,3,4] { yield x })`, `null`, `10`)
	expect_one(t, `avg(for x in [2,4] { yield x })`, `null`, `3`)
	expect_one(t, `min(for x in [3,1,2] { yield x })`, `null`, `1`)
	expect_one(t, `max(for x in [3,1,2] { yield x })`, `null`, `3`)
	expect_one(t, `first(for x in [7,8,9] { yield x })`, `null`, `7`)
	expect_one(t, `last(for x in [7,8,9] { yield x })`, `null`, `9`)
	expect_one(t, `any(for x in [false, true, false] { yield x })`, `null`, `true`)
	expect_one(t, `all(for x in [true, false, true] { yield x })`, `null`, `false`)
	expect_one(t, `any(for x in [false, false] { yield x })`, `null`, `false`)
	expect_one(t, `all(for x in [true, true] { yield x })`, `null`, `true`)
	// Early-stopping aggregates over a large synthetic source under a tight step budget.
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	big: [dynamic]u8
	defer delete(big)
	append(&big, '[')
	for i in 0 ..< 1000 {
		if i > 0 { append(&big, ',') }
		append(&big, ..transmute([]u8)string(`1`))
	}
	append(&big, ']')
	inp, ok := build_json_input(&h, string(big[:]))
	testing.expect(t, ok)
	defer query.release(&h, inp)
	sb := query.step_budget_init(40, nil)
	opts := sq.Eval_Options{steps = &sb}
	res := run_eval_src(t, `first(for x in input { yield x })`, &h, inp, opts)
	expect_json_values(t, &h, &res, []string{`1`})
	release_result(&h, &res)
}

@(test)
regression_round2_eval_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// A `for` comprehension is evaluated per element; indexing/member access works on each row.
	expect_seq(t, `for r in input { yield r[0] }`, `[[10,20],[30,40]]`, []string{`10`, `30`})
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, ok := build_json_input(&h, `{"a":1}`)
		testing.expect(t, ok)
		if ok {
			res := run_eval_src(t, `for r in input { yield { k: r.a } }`, &h, inp)
			testing.expect_value(t, res.status, query.Status.Error)
			release_result(&h, &res)
			query.release(&h, inp)
		}
	}

	// `inputs` is empty without slurp.
	expect_one(t, `count(inputs)`, `[1,2,3]`, `0`)

	// Aliased `for` passed to `first` resolves its loop metadata.
	expect_one(t, `let xs = for o in input { where o.x > 5; yield o }; first(xs)`, `[{"x":1},{"x":7},{"x":9}]`, `{"x":7}`)
	expect_one(t, `let xs = for o in input { where o.x > 5; yield o }; count(xs)`, `[{"x":1},{"x":7},{"x":9}]`, `2`)

	// Chained projections flatten inner arrays, and optional suffix steps skip mismatched items.
	expect_seq(t, `input.groups[*].items[*].id`, `{"groups":[{"items":[{"id":1},{"id":2}]},{"items":[{"id":3}]}]}`, []string{`1`, `2`, `3`})
	expect_seq(t, `(for g in input { yield g.items })[*]`, `[{"items":[1,2]},{"items":[3]}]`, []string{`1`, `2`, `3`})
	expect_seq(t, `input.items[*]?.email`, `{"items":[{"email":"a@x"},42,{"email":"b@x"},null]}`, []string{`"a@x"`, `"b@x"`})

	// A persistent `sq.Run` can be reused across records without stale bindings.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		prog, errs := sq.compile(`input.a + 1`, {}, context.allocator)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			run: sq.Run
			testing.expect(t, sq.run_init(&run, prog, query.heap_allocator(&h)))
			defer sq.run_destroy(&run)
			inp1, ok1 := build_json_input(&h, `{"a":1}`)
			inp2, ok2 := build_json_input(&h, `{"a":10}`)
			testing.expect(t, ok1 && ok2)
			if ok1 && ok2 {
				sink1: Test_Sink
				st1 := sq.eval_with_run(&run, &h, sq.Eval_Options{input = inp1}, test_sink, &sink1)
				testing.expect_value(t, st1, query.Status.Ok)
				testing.expect_value(t, len(sink1.vals), 1)
				if len(sink1.vals) == 1 {
					iv, iok := query.as_i64(sink1.vals[0])
					testing.expect(t, iok && iv == 2)
					query.release(&h, sink1.vals[0])
				}
				delete(sink1.vals)
				sink2: Test_Sink
				st2 := sq.eval_with_run(&run, &h, sq.Eval_Options{input = inp2}, test_sink, &sink2)
				testing.expect_value(t, st2, query.Status.Ok)
				testing.expect_value(t, len(sink2.vals), 1)
				if len(sink2.vals) == 1 {
					iv, iok := query.as_i64(sink2.vals[0])
					testing.expect(t, iok && iv == 11)
					query.release(&h, sink2.vals[0])
				}
				delete(sink2.vals)
				query.release(&h, inp1)
				query.release(&h, inp2)
			}
		}
	}
}

@(test)
regression_round3_eval_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `false < true`, `null`, `true`)
	expect_one(t, `true < false`, `null`, `false`)
	expect_one(t, `min([-9223372036854775807 - 1, 9223372036854775807])`, `null`, `-9223372036854775808`)
	expect_one(t, `max([-9223372036854775807 - 1, 9223372036854775807])`, `null`, `9223372036854775807`)
	expect_seq(t, `input.xs[*][*]`, `{"xs":[[1,2],[3,4]]}`, []string{`1`, `2`, `3`, `4`})
	expect_one(t, `regex_replace_all('é', ~r/x*/, '-')`, `null`, `"-é-"`)
	expect_seq(t, `search('é', ~r/x*/).offset`, `null`, []string{`0`, `1`})
	expect_one(t, `def seq(xs) = for x in xs { let k = x; yield for y in [1, 2] { yield k * 10 + y } }; [for v in seq([1, 2]) { yield [for w in seq([3, 4]) { yield v * 100 + w }] }]`, `null`, `[[1131,1132,1141,1142],[1231,1232,1241,1242],[2131,2132,2141,2142],[2231,2232,2241,2242]]`)
	expect_one(t, `[group x in input.items by k = x.k into rows { yield [group y in [1, 2] by j = y into r2 { yield count(r2) }] }]`, `{"items":[{"k":"a"},{"k":"a"},{"k":"b"}]}`, `[[1,1],[1,1]]`)
	expect_one(t, `[group x in input.items by k = x.k into rows { where k == 'a'; yield sum(rows[*].v) }]`, `{"items":[{"k":"a","v":1},{"k":"a","v":2},{"k":"b","v":"x"}]}`, `[3]`)

	expect_one(t, `sum([9223372036854775800, 100])`, `null`, `9223372036854775900`)
	expect_one(t, `avg([9223372036854775800, 100])`, `null`, `4611686018427387950`)
	expect_one(t, `avg([9223372036854775800, 9223372036854775802])`, `null`, `9223372036854775801`)
	expect_one(t, `sum(for x in [9223372036854775800, 100] { yield x })`, `null`, `9223372036854775900`)
	expect_one(t, `avg(for x in [9223372036854775800, 9223372036854775802] { yield x })`, `null`, `9223372036854775801`)
	expect_one(t, `min([1, 'a', true])`, `null`, `true`)
	expect_one(t, `max([1, 'a', true])`, `null`, `"a"`)
	expect_one(t, `min([1, 'a', [1], {a: 1}])`, `null`, `1`)
	expect_one(t, `max([1, 'a', [1], {a: 1}])`, `null`, `{"a":1}`)
	expect_one(t, `min([to_date('2026-01-01'), 'x']) == sort([to_date('2026-01-01'), 'x'])[0]`, `null`, `true`)
	expect_one(t, `min([to_date('2026-01-01'), to_datetime('2026-01-01T00:00:00Z')]) == sort([to_date('2026-01-01'), to_datetime('2026-01-01T00:00:00Z')])[0]`, `null`, `true`)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	bad_srcs := [?]string{
		`for x in 42 { limit 0; yield x }`,
	}
	for src in bad_srcs {
		res := run_eval_src(t, src, &h, query.NULL)
		testing.expectf(t, res.status == .Error, "expected error for: %s", src)
		release_result(&h, &res)
		query.clear_error(&h)
	}
	inp, ok := build_json_input(&h, `{"p":{"\u0000sq_pattern":0}}`)
	testing.expect(t, ok)
	if ok {
		defer query.release(&h, inp)
		res := run_eval_src(t, `matches('x', input.p)`, &h, inp)
		testing.expect_value(t, res.status, query.Status.Error)
		release_result(&h, &res)
		query.clear_error(&h)
	}
}

@(test)
regression_final_audit_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// P0-2: single-item array literals in `for` source handle sequences, absent, and patterns identically to `eval_array_literal`.
	expect_seq(t, `for r in [input.users[*].email] { yield r }`, `{"users":[{"email":"a"},{"email":"b"}]}`, []string{`"a"`, `"b"`})
	expect_seq(t, `for r in [for x in input { yield x * 2 }] { yield r }`, `[1,2,3]`, []string{`2`, `4`, `6`})

	// P1-4: chained projection skips null, rejects non-arrays, and does not flatten array-valued group `rows[*]`.
	expect_seq(t, `input.groups[*].items[*]`, `{"groups":[{"items":[1,2]},{"items":null},{"items":[3]}]}`, []string{`1`, `2`, `3`})
	expect_one(t, `[group x in [[1,2],[3,4]] by 1 into rows { yield [rows[*]] }]`, `null`, `[[[1,2],[3,4]]]`)
	expect_one(t, `[group x in [[1,2],[3,4]] by 1 into rows { yield [rows[*][*]] }]`, `null`, `[[1,2,3,4]]`)

	// P0-2 / P1-4 error cases.
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	err_cases := [?][2]string{
		{`for r in [input.missing] { yield r }`, `{}`},
		{`for r in [~r/foo/] { yield r }`, `null`},
		{`input.groups[*].items[*]`, `{"groups":[{"items":42}]}`},
	}
	for tc in err_cases {
		inp, ok := build_json_input(&h, tc[1])
		testing.expect(t, ok)
		if ok {
			res := run_eval_src(t, tc[0], &h, inp)
			testing.expectf(t, res.status == .Error, "expected error for: %s", tc[0])
			release_result(&h, &res)
			query.clear_error(&h)
			query.release(&h, inp)
		}
	}

	// P0-1: persistent Join_Cache must not cache user `def` calls that read `input`.
	def_join_src := `def right_rows() = input.lookup; for x in input.left { join r in right_rows() on x.id == r.id; yield r.tag }`
	prog, errs := sq.compile(def_join_src, {}, context.allocator)
	testing.expect_value(t, len(errs), 0)
	if len(errs) > 0 {
		sq.destroy_errors(errs, context.allocator)
		return
	}
	defer sq.destroy_program(prog)
	run: sq.Run
	testing.expect(t, sq.run_init(&run, prog, query.heap_allocator(&h)))
	defer sq.run_destroy(&run)
	inp1, ok1 := build_json_input(&h, `{"left":[{"id":1}],"lookup":[{"id":1,"tag":"first"}]}`)
	inp2, ok2 := build_json_input(&h, `{"left":[{"id":1}],"lookup":[{"id":1,"tag":"second"}]}`)
	testing.expect(t, ok1 && ok2)
	if ok1 && ok2 {
		defer query.release(&h, inp1)
		defer query.release(&h, inp2)
		s1: Test_Sink
		st1 := sq.eval_with_run(&run, &h, sq.Eval_Options{input = inp1}, test_sink, &s1)
		testing.expect_value(t, st1, query.Status.Ok)
		testing.expect_value(t, len(s1.vals), 1)
		if len(s1.vals) == 1 {
			testing.expect_value(t, query.text_of(s1.vals[0]), "first")
			query.release(&h, s1.vals[0])
		}
		delete(s1.vals)

		s2: Test_Sink
		st2 := sq.eval_with_run(&run, &h, sq.Eval_Options{input = inp2}, test_sink, &s2)
		testing.expect_value(t, st2, query.Status.Ok)
		testing.expect_value(t, len(s2.vals), 1)
		if len(s2.vals) == 1 {
			testing.expect_value(t, query.text_of(s2.vals[0]), "second")
			query.release(&h, s2.vals[0])
		}
		delete(s2.vals)
	}
}

@(test)
regression_batch4c_eval_stdlib_join :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// P1-1: parsed `.Node` objects must sort identically to built `.Object` literals and remain transitive on mixed arrays
	// (under unified `query.JSON_ORDER`: sorted key sets compare first, then values in sorted key order).
	expect_one(t, `sort(input)`, `[{"a":1,"c":0},{"a":2,"b":0}]`, `[{"a":2,"b":0},{"a":1,"c":0}]`)
	expect_one(t, `sort([{a: 1, c: 0}, {a: 2, b: 0}])`, `null`, `[{"a":2,"b":0},{"a":1,"c":0}]`)
	expect_one(t, `[for x in input { order by x; yield x }]`, `[{"a":1,"c":0},{"a":2,"b":0}]`, `[{"a":2,"b":0},{"a":1,"c":0}]`)
	expect_one(t, `sort([input[0], {a: 2, b: 0}, input[1], {a: 1, c: 0}])`, `[{"a":1,"c":0},{"a":2,"b":0}]`, `[{"a":2,"b":0},{"a":2,"b":0},{"a":1,"c":0},{"a":1,"c":0}]`)
	expect_one(t, `sort([input[0], {a: 1, b: 9}])`, `[{"a":2,"b":0}]`, `[{"a":1,"b":9},{"a":2,"b":0}]`)

	// P1-8: join + limit stops scanning remaining left rows immediately (second row would divide by zero if scanned).
	expect_one(
		t,
		`[for a in input.left { let q = a.x / a.d; join b in input.right on a.id == b.id; limit 1; yield q }]`,
		`{"left":[{"id":1,"x":10,"d":2},{"id":2,"x":10,"d":0}],"right":[{"id":1},{"id":2}]}`,
		`[5]`,
	)
	// P1-8: join preserves `and` short-circuiting when RHS contains potentially failing ops.
	expect_one(
		t,
		`[for a in input.left { join b in input.right on a.valid and (a.x / a.d) == b.y; yield b.name }]`,
		`{"left":[{"valid":false,"x":1,"d":0},{"valid":true,"x":6,"d":2}],"right":[{"y":3,"name":"ok"}]}`,
		`["ok"]`,
	)

	// P1-10: pairwise null filtering in corr/cov/linreg.
	expect_one(t, `corr([1, null, 3, 4], [10, 20, null, 40])`, `null`, `1`)
	expect_one(t, `cov([1, null, 3], [2, 100, 6])`, `null`, `2`)
	expect_one(t, `linreg([1, null, 3, 4], [2, 999, null, 8]).slope`, `null`, `2`)

	// P1-10: leading `+` in to_float / to_number, trim with chars, regex flags on ~r/.../, array rest destructuring.
	expect_one(t, `to_float('+42')`, `null`, `42`)
	expect_one(t, `to_float(' +3.5 ')`, `null`, `3.5`)
	expect_one(t, `to_number('+42')`, `null`, `42`)
	expect_one(t, `to_number(' +3.5 ')`, `null`, `3.5`)
	expect_one(t, `trim('xxhelloxx', 'x')`, `null`, `"hello"`)
	expect_one(t, `ltrim('abchello', 'cba')`, `null`, `"hello"`)
	expect_one(t, `rtrim('helloabc', 'cba')`, `null`, `"hello"`)
	expect_one(t, `regex_match('HELLO', ~r/hello/, 'i').value`, `null`, `"HELLO"`)
	expect_one(t, `regex_replace('HELLO', ~r/hello/, 'ok', 'i')`, `null`, `"ok"`)
	expect_one(t, `regex_replace('hello', ~r/xyz/, 'ok')`, `null`, `"hello"`)
	expect_one(t, `[for m in search([{a: 1, b: 2}, {a: 3, b: 1}], ~p{a: x, b: 1}) { yield m.captures }]`, `null`, `[{"x":3}]`)
	expect_one(t, `[for m in search([{xs: [10, 2]}, {xs: [20, 1]}], ~p{xs: [x, 1]}) { yield m.captures }]`, `null`, `[{"x":20}]`)
	expect_one(t, `match input { [h, ...rest] -> {h: h, n: count(rest), last: rest[-1]} }`, `[10,20,30,40]`, `{"h":10,"n":3,"last":40}`)
	expect_one(t, `sort([3, 1, 2])`, `null`, `[1,2,3]`)
	expect_one(t, `sort(['b', 'a', 'c'], 'desc')`, `null`, `["c","b","a"]`)
	expect_one(t, `sort([3, null, 1])`, `null`, `[1,3,null]`)

	// P1-10: dynamic regex cache trimming across >64 distinct compiled patterns.
	{
		h_re: query.Heap
		query.heap_init(&h_re, context.allocator)
		defer query.heap_destroy(&h_re)
		arr, ast := query.make_array(&h_re, 72)
		testing.expect_value(t, ast, query.Status.Ok)
		for i in 0 ..< 72 {
			_ = query.append_owned(&h_re, &arr, query.int_value(i64(i)))
		}
		defer query.release(&h_re, arr)
		res := run_eval_src(t, `count(for i in input { let k = 'x' + to_string(i); where regex_match(k, k).value == k; yield i })`, &h_re, arr)
		expect_json_values(t, &h_re, &res, []string{`72`})
		release_result(&h_re, &res)
	}

	// P1-12: nested/re-entrant def argument evaluation evaluates all args before mutating param slots.
	expect_one(t, `def pair(a, b) = [a, b]; pair(pair(1, 2), pair(3, 4))`, `null`, `[[1,2],[3,4]]`)
	expect_one(t, `def use_both(s: seq, v) = [for x in s { yield x + v }]; use_both(for x in [1, 2] { yield x }, sum(use_both([10], 5)))`, `null`, `[16,17]`)
	// P1-12: a `seq` parameter returned whole stays a Sequence, also when given an array.
	expect_one(t, `def id(xs: seq) = xs; count(id(input[*]))`, `[10,20,30]`, `3`)
	expect_one(t, `def id(xs: seq) = xs; [id(input[*])]`, `[10,20,30]`, `[10,20,30]`)
	expect_one(t, `def id(xs: seq) = xs; [id(input)]`, `[10,20,30]`, `[10,20,30]`)

	// Error cases for P1-10: mismatched bivariate lengths, >64-bit Node/Big to_int, glob passed to regex_*.
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	err_cases := [?][2]string{
		{`corr([1, null, 2], [1, 2])`, `null`},
		{`to_int(input)`, `9223372036854775808`},
		{`to_int(input)`, `-9223372036854775809`},
		{`to_int(input)`, `123456789012345678901234567890`},
		{`to_int(to_int('123456789012345678901234567890'))`, `null`},
		{`regex_match('abc', ~g/a*/)`, `null`},
		{`regex_replace('abc', ~g/a*/, 'x')`, `null`},
	}
	for tc in err_cases {
		inp, ok := build_json_input(&h, tc[1])
		testing.expect(t, ok)
		if ok {
			res := run_eval_src(t, tc[0], &h, inp)
			testing.expectf(t, res.status == .Error, "expected error for: %s on %s", tc[0], tc[1])
			release_result(&h, &res)
			query.clear_error(&h)
			query.release(&h, inp)
		}
	}
}

@(test)
regression_batch5c_eval_flow_join_ops_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Sequence-polymorphic defs over postfix chains and nested def calls.
	expect_one(t, `def a(xs: seq) = xs.a; collect(a(input[*]))`, `[{"a":1},{"a":2}]`, `[1,2]`)
	expect_one(t, `def a(xs: seq) = xs.a; collect(a(input))`, `[{"a":1},{"a":2}]`, `[1,2]`)
	expect_one(t, `def sum_a(xs: seq) = sum(xs.a); sum_a(input[*])`, `[{"a":1},{"a":2},{"a":3}]`, `6`)
	expect_one(t, `def deep(xs: seq) = xs.a.b; collect(deep(input[*]))`, `[{"a":{"b":10}},{"a":{"b":20}}]`, `[10,20]`)
	expect_one(t, `def id(xs: seq) = xs; def f(xs: seq) = id(xs); collect(f(input[*]))`, `[1,2,3]`, `[1,2,3]`)
	expect_one(t, `def id(xs: seq) = xs; def f(xs: seq) = id(xs); collect(f(input))`, `[1,2,3]`, `[1,2,3]`)
	expect_one(t, `def emit_a(xs: seq) = for _ in [1] { yield xs.a }; collect(emit_a(input[*]))`, `[{"a":5},{"a":6}]`, `[5,6]`)

	// Nested/re-entrant streaming defs preserve caller parameter and loop slots across sink emissions.
	expect_one(t, `def add_all(k, xs: seq) = for a in xs { yield a + k }; collect(add_all(100, add_all(1, [10, 20][*])))`, `null`, `[111,121]`)
	expect_one(t, `def dup(xs: seq) = for r in xs { yield for i in [1, 2] { yield [r, i] } }; collect(dup(dup([10][*])))`, `null`, `[[[10,1],1],[[10,1],2],[[10,2],1],[[10,2],2]]`)

	// Hash join does not hoist fallible `.Member` past short-circuit `and`, and skips probe on empty right source.
	expect_one(t, `[for l in [1, {"id": 2}] { join r in [{"id": 2}, 99] on type(l) == "object" and type(r) == "object" and l.id == r.id; yield [l, r] }]`, `null`, `[[{"id":2},{"id":2}]]`)
	expect_one(t, `[for l in [1, {"id": 2}] { join r in [] on l.id == r.id; yield [l, r] }]`, `null`, `[]`)
	expect_one(t, `[for l in [1, 2] { left_join r in [] on l.id == r.id; yield l }]`, `null`, `[1,2]`)
	expect_one(t, `[for l in [1, 2] { anti_join r in [] on l.id == r.id; yield l }]`, `null`, `[1,2]`)
	expect_one(t, `[for l in [1, 2] { semi_join r in [] on l.id == r.id; yield l }]`, `null`, `[]`)

	// `with { @tag_number: ... }` sets, clears, and validates integer tag numbers.
	expect_one(t, `(1 with { @tag_number: 42 }).@tag_number`, `null`, `42`)
	expect_one(t, `((1 with { @tag_number: 42 }) with { @tag_number: null }).@tag_number ?? -1`, `null`, `-1`)
	expect_one(t, `((1 with { @tag_number: 42 }) with { @tag_number: [] }).@tag_number ?? -1`, `null`, `-1`)
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		res := run_eval_src(t, `1 with { @tag_number: 'bad' }`, &h, query.NULL)
		testing.expect_value(t, res.status, query.Status.Error)
		release_result(&h, &res)
		query.clear_error(&h)
	}

	// Algebraic group falls back when aggregates sit in conditional/short-circuited branches or `limit 0`.
	expect_one(t, `[group x in [{"k": 1, "v": "bad"}, {"k": 2, "v": 10}] by k = x.k into rows { yield if k == 2 then sum(rows[*].v) else 0 }]`, `null`, `[0,10]`)
	expect_one(t, `[group x in [{"k": 1, "v": "bad"}, {"k": 2, "v": 10}] by k = x.k into rows { yield (k == 2 and sum(rows[*].v) == 10) }]`, `null`, `[false,true]`)
	expect_one(t, `[group x in [{"k": 1, "v": "bad"}, {"k": 2, "v": 10}] by k = x.k into rows { yield match k { 2 -> sum(rows[*].v), _ -> 0 } }]`, `null`, `[0,10]`)
	expect_one(t, `[group x in [{"k": 1, "v": "bad"}] by k = x.k into rows { limit 0; yield sum(rows[*].v) }]`, `null`, `[]`)

	// `sources` object keys are heap-owned rather than borrowing the caller's map key strings.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		key_buf := [4]u8{'s', 'e', 'e', 'd'}
		srcs := map[string]query.Value{}
		srcs.allocator = context.allocator
		srcs[string(key_buf[:])] = query.int_value(99)
		res := run_eval_src(t, `sources`, &h, query.NULL, sq.Eval_Options{sources = srcs})
		delete(srcs)
		key_buf = {'X', 'X', 'X', 'X'}
		expect_json_values(t, &h, &res, []string{`{"seed":99}`})
		release_result(&h, &res)
	}
}

@(test)
call_automap_and_typed_def_params_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Prefix calls auto-map element-wise over a single Sequence argument in any parameter position.
	expect_one(t, `[lower(input.tags[*])]`, `{"tags":["A","B"]}`, `["a","b"]`)
	expect_one(t, `[replace(trim(input.tags[*]), '-', '_')]`, `{"tags":[" foo-bar "," baz-qux "]}`, `["foo_bar","baz_qux"]`)
	expect_one(t, `distinct(lower(trim(input.tags[*])))`, `{"tags":[" Foo ","bar","FOO"]}`, `["foo","bar"]`)
	expect_one(t, `str_join(distinct(lower(trim(input.tags[*]))), ', ')`, `{"tags":[" Foo ","bar","FOO"]}`, `"foo, bar"`)
	expect_one(t, `sum(try_int(input.s[*].v))`, `{"s":[{"v":"10"},{"v":"bad"},{"v":"5"}]}`, `15`)
	expect_one(t, `avg(round(input.scores[*], 1))`, `{"scores":[1.14,2.86]}`, `2`)
	// Auto-mapping in a non-zero argument position (builtin, mixed seq+value builtin, def, and search).
	expect_one(t, `[replace('a-b-c', ['a', 'b'][*], 'X')]`, `null`, `["X-b-c","a-X-c"]`)
	expect_one(t, `[str_join(input.tags[*], [', ', '; '][*])]`, `{"tags":["a","b"]}`, `["a, b","a; b"]`)
	expect_one(t, `def tag(prefix, s) = prefix + lower(s); [tag('k:', input.tags[*])]`, `{"tags":["A","B"]}`, `["k:a","k:b"]`)
	expect_one(t, `[for m in search('foo bar baz', ['foo', 'baz'][*]) { yield m.value }]`, `null`, `["foo","baz"]`)
	expect_one(t, `[for m in search(['foo 1', 'bar 2', 'foo 3'][*], ~r/foo \d/) { yield m.value }]`, `null`, `["foo 1","foo 3"]`)
	// Auto-mapping an empty sequence evaluates 0 times.
	expect_one(t, `[lower(input.empty[*])]`, `{"empty":[]}`, `[]`)

	// Auto-map skips `absent` results cleanly and flattens sequence-returning defs.
	expect_one(t, `def keep_pos(x) = if x > 0 then x else absent; [keep_pos([-1, 2, -3, 4][*])]`, `null`, `[2,4]`)
	expect_one(t, `def dup(x) = for _ in [1, 2] { yield x }; [dup([10, 20][*])]`, `null`, `[10,10,20,20]`)

	// Untyped and typed value parameters, `seq` parameters, and overloading on the first one.
	expect_one(t, `def biggest(x) = max(x); [biggest([[1, 9], [2, 3]][*])]`, `null`, `[9,3]`)
	expect_one(t, `def biggest(x: [int]) = max(x); [biggest([[1, 9], [2, 3]][*])]`, `null`, `[9,3]`)
	expect_one(t, `shape S { name: string }; def nm(s: S) = s.name; [nm(input.services[*])]`, `{"services":[{"name":"api"},{"name":"web"}]}`, `["api","web"]`)
	expect_one(t, `def biggest(xs: seq) = max(xs); biggest([1, 9, 2][*])`, `null`, `9`)
	expect_one(t, `def pass(x) = x; def pass(xs: seq) = xs; [pass(42), count(pass([1, 2, 3][*]))]`, `null`, `[42,3]`)
	expect_one(t, `
def biggest(x) = max(x)
def biggest(xs: seq) = count(xs);
[biggest([1, 9]), biggest([1, 9][*])]
`, `null`, `[9,2]`)
	expect_one(t, `shape P { x: int }; def px(p: P, scale: number?) = p.x * (scale ?? 1); [px({x: 2}, null), px({x: 2}, 1.5)]`, `null`, `[2,3]`)
	expect_one(t, `def scale(k: int, xs: seq) = [for x in xs { yield x * k }]; scale(10, [1, 2][*])`, `null`, `[10,20]`)
}

@(test)
destructuring_let_or_patterns_and_contextual_keywords_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Top-level and block destructuring `let`.
	expect_one(t, `let { host, port, ...extra } = input.db; [host, port, extra]`, `{"db":{"host":"db1","port":5432,"tls":true}}`, `["db1",5432,{"tls":true}]`)
	expect_one(t, `let [first, ...rest] = input.items; [first, rest]`, `{"items":[10,20,30]}`, `[10,[20,30]]`)
	expect_one(t, `[for r in input { let { a, b } = r; yield a + b }]`, `[{"a":1,"b":2},{"a":3,"b":4}]`, `[3,7]`)
	expect_one(t, `[for l in input.left { let { id, val } = l; join r in input.right on id == r.id; yield val + r.bonus }]`,
		`{"left":[{"id":1,"val":10},{"id":2,"val":20}],"right":[{"id":2,"bonus":5}]}`, `[25]`)

	// Mismatch raises a clear runtime error.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, ok := build_json_input(&h, `{"db":{"host":"db1"}}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			res := run_eval_src(t, `let { host, port } = input.db; port`, &h, inp)
			testing.expect_value(t, res.status, query.Status.Error)
			testing.expect(t, strings.contains(query.text_of(h.err.a), "let pattern did not match"))
			release_result(&h, &res)
			query.clear_error(&h)
		}
	}

	// `match` `or`-patterns: literals, shared binding slots + guards, rollback on failed first alt.
	expect_one(t, `[for c in input { yield match c { 200 or 201 or 204 -> 'ok', 404 or 410 -> 'gone', _ -> 'other' } }]`,
		`[200,201,204,404,410,500]`, `["ok","ok","ok","gone","gone","other"]`)
	expect_one(t, `[for x in input { yield match x { { kind: 'a', val: v } or { kind: 'b', num: v } if v > 5 -> v, _ -> 0 } }]`,
		`[{"kind":"a","val":10},{"kind":"b","num":3},{"kind":"b","num":9}]`, `[10,0,9]`)
	expect_one(t, `match [{a: 1}, 2] { [{a: x}, 1] or [{a: x}, 2] -> x, _ -> -1 }`, `null`, `1`)
	expect_one(t, `match [{a: 1, b: 9}, 2] { [{a: x}, 1] or [{b: x}, 2] -> x, _ -> -1 }`, `null`, `9`)

	// Contextual keywords evaluated as ordinary bindings.
	expect_one(t, `let order = 10; let limit = 5; let set = 2; order + limit + set`, `null`, `17`)
}

@(test)
rich_shape_errors_xml_self_closing_attrs_and_runtime_line_col :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. Rich native shape errors: RFC 6901 field path, expected vs actual, missing/unexpected props, doc line:col.
	{
		doc_src := "{\n  \"services\": [\n    {\"name\": \"api\", \"replicas\": 2},\n    {\"name\": \"web\", \"replicas\": \"three\"}\n  ]\n}\n"
		inp, ok := build_json_input(&h, doc_src)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			q := `
shape Service { name: string, replicas: int }
shape Config { services: [Service] }
input: Config;
input
`
			res := run_eval_src(t, q, &h, inp)
			testing.expect_value(t, res.status, query.Status.Error)
			msg := query.text_of(h.err.a)
			testing.expectf(t, strings.contains(msg, "/services/1/replicas"), "expected path /services/1/replicas in %q", msg)
			testing.expectf(t, strings.contains(msg, "integer") || strings.contains(msg, "string"), "expected type detail in %q", msg)
			testing.expectf(t, strings.contains(msg, "line 4"), "expected doc line 4 in %q", msg)
			release_result(&h, &res)
			query.clear_error(&h)
		}
	}
	{
		inp, ok := build_json_input(&h, `{"name":"api","extra":true}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			res := run_eval_src(t, `shape S { name: string, replicas: int }; input: S; input`, &h, inp)
			testing.expect_value(t, res.status, query.Status.Error)
			msg := query.text_of(h.err.a)
			testing.expectf(t, strings.contains(msg, "replicas") || strings.contains(msg, "extra"), "expected missing/unexpected property detail in %q", msg)
			release_result(&h, &res)
			query.clear_error(&h)
		}
	}
	{
		inp, ok := build_json_input(&h, `{"tags":["ok", 42]}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			res := run_eval_src(t, `let tags: [string] = input.tags; tags`, &h, inp)
			testing.expect_value(t, res.status, query.Status.Error)
			msg := query.text_of(h.err.a)
			testing.expectf(t, strings.contains(msg, "/1"), "expected array element path /1 in %q", msg)
			release_result(&h, &res)
			query.clear_error(&h)
		}
	}

	// 2. Bug #2: `.&attr` and `.@comment` work on self-closing XML elements (`<db host="db1"/>`) whose value is `.Null`.
	{
		xdoc, xerr := xml.build(transmute([]u8)string(`<root><!-- primary --><db host="db1" port="5432"/></root>`))
		testing.expect_value(t, xerr, nil)
		if xerr == nil {
			xv, xst := query.document_value(&h, xdoc, owned = true)
			testing.expect_value(t, xst, query.Status.Ok)
			if xst == .Ok {
				defer query.release(&h, xv)
				res := run_eval_src(t, `[input.root.db.&host, input.root.db.&port, input.root.db.@comment[0]]`, &h, xv)
				expect_json_values(t, &h, &res, []string{`["db1","5432","primary"]`})
				release_result(&h, &res)
			} else {
				tape.destroy_document(&xdoc)
			}
		}
	}

	// 3. Runtime errors include exact query `line:col`.
	{
		q := "let a = 'hi';\nlet b = 3;\na < b"
		res := run_eval_src(t, q, &h, query.NULL)
		testing.expect_value(t, res.status, query.Status.Error)
		msg := query.text_of(h.err.a)
		testing.expectf(t, strings.has_prefix(msg, "3:"), "expected query line 3 prefix in %q", msg)
		release_result(&h, &res)
		query.clear_error(&h)
	}
}

@(test)
stury_over_jq_22_builtins_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Time-series (9): array forms AND sequence forms.
	expect_one(t, `cumsum([1, 2, 3, 4])`, `null`, `[1,3,6,10]`)
	expect_one(t, `cumsum(input.nums[*])`, `{"nums":[1,2.5,3]}`, `[1,3.5,6.5]`)
	expect_one(t, `cummin([5, 3, 4, 1, 2])`, `null`, `[5,3,3,1,1]`)
	expect_one(t, `cummin(input.nums[*])`, `{"nums":[5,3,4,1]}`, `[5,3,3,1]`)
	expect_one(t, `cummax([1, 4, 2, 5, 3])`, `null`, `[1,4,4,5,5]`)
	expect_one(t, `cummax(input.nums[*])`, `{"nums":[1,4,2,5]}`, `[1,4,4,5]`)
	expect_one(t, `deltas([10, 13, 12, 20])`, `null`, `[3,-1,8]`)
	expect_one(t, `deltas(input.nums[*])`, `{"nums":[10,13,12,20]}`, `[3,-1,8]`)
	expect_one(t, `moving_avg([1, 2, 3, 4, 5], 3)`, `null`, `[2,3,4]`)
	expect_one(t, `moving_avg(input.nums[*], 2)`, `{"nums":[1,2,3,4]}`, `[1.5,2.5,3.5]`)
	expect_one(t, `pct_change([100, 150, 75])`, `null`, `[0.5,-0.5]`)
	expect_one(t, `pct_change(input.nums[*])`, `{"nums":[0,10,20]}`, `[null,1]`)
	expect_one(t, `windows([1, 2, 3, 4], 2)`, `null`, `[[1,2],[2,3],[3,4]]`)
	expect_one(t, `windows(input.nums[*], 3)`, `{"nums":[1,2,3,4]}`, `[[1,2,3],[2,3,4]]`)
	expect_one(t, `fill_forward([null, 1, null, null, 2, null])`, `null`, `[null,1,1,1,2,2]`)
	expect_one(t, `fill_forward(input.vals[*])`, `{"vals":[{"a":1,"b":null},{"a":null,"b":2}]}`, `[{"a":1,"b":null},{"a":1,"b":2}]`)
	expect_one(t, `fill_backward([null, 1, null, 2, null])`, `null`, `[1,1,2,2,null]`)
	expect_one(t, `fill_backward(input.vals[*])`, `{"vals":[{"a":null,"b":2},{"a":1,"b":null}]}`, `[{"a":1,"b":2},{"a":1,"b":null}]`)

	// 2. Row / tree reshaping (8): array/object AND sequence forms.
	expect_one(t, `pivot([{"id":1,"k":"x","v":5},{"id":2,"k":"y","v":6}], ['id'], 'k', 'v')`, `null`,
		`[{"id":1,"x":5,"y":null},{"id":2,"x":null,"y":6}]`)
	expect_one(t, `pivot(input.rows[*], 'id', 'k', 'v')`,
		`{"rows":[{"id":2,"k":"x","v":1},{"id":1,"k":"x","v":5},{"id":1,"k":"x","v":7}]}`,
		`[{"id":1,"x":7},{"id":2,"x":1}]`)
	expect_one(t, `melt([{"id":1,"x":5}], ['id'])`, `null`, `[{"id":1,"variable":"x","value":5}]`)
	expect_one(t, `melt(input.rows[*], ['id'], 'k', 'v')`,
		`{"rows":[{"id":1,"x":5,"y":6}]}`,
		`[{"id":1,"k":"x","v":5},{"id":1,"k":"y","v":6}]`)
	expect_one(t, `melt([{"id":1,"x":5}], 'id')`, `null`, `[{"id":1,"variable":"x","value":5}]`)
	expect_one(t, `unnest({"id":1,"tags":["a","b"]}, 'tags')`, `null`, `[{"id":1,"tags":"a"},{"id":1,"tags":"b"}]`)
	expect_one(t, `unnest(input.rows[*], 'tags')`,
		`{"rows":[{"id":1,"tags":["a","b"]},{"id":2,"tags":[]},{"id":3,"tags":["c"]}]}`,
		`[{"id":1,"tags":"a"},{"id":1,"tags":"b"},{"id":3,"tags":"c"}]`)
	expect_one(t, `unsparsify([{"a":1},{"b":2}])`, `null`, `[{"a":1,"b":null},{"a":null,"b":2}]`)
	expect_one(t, `unsparsify(input.rows[*], 0)`, `{"rows":[{"a":1},{"b":2,"a":null}]}`, `[{"a":1,"b":0},{"a":null,"b":2}]`)
	expect_one(t, `merge_patch({"a":1,"b":{"c":2,"d":3}}, {"b":{"c":9,"d":null},"e":4})`, `null`,
		`{"a":1,"b":{"c":9},"e":4}`)
	expect_one(t, `merge_patch({"a":1,"b":2}, {"b":null,"c":3})`, `null`, `{"a":1,"c":3}`)
	expect_one(t, `prune({"a":1,"b":null,"c":[],"d":{},"e":{"x":null,"y":[]},"f":[1,null,{},[]]})`, `null`,
		`{"a":1,"f":[1]}`)
	expect_one(t, `prune(null)`, `null`, `null`)
	expect_one(t, `prune_nulls(null)`, `null`, `null`)
	expect_one(t, `dedup([3, 1, 2, 1, 3, 4])`, `null`, `[3,1,2,4]`)
	expect_one(t, `dedup(input.nums[*])`, `{"nums":[2,1,2,3,1]}`, `[2,1,3]`)
	expect_one(t, `fractions([1, 3, 6])`, `null`, `[0.1,0.3,0.6]`)
	expect_one(t, `fractions(input.nums[*])`, `{"nums":[2,2,4]}`, `[0.25,0.25,0.5]`)

	// 3. Encodings & IDs (5): value AND sequence auto-map forms.
	expect_one(t, `base32_encode('abc')`, `null`, `"MFRGG==="`)
	expect_one(t, `base32_decode('MFRGG===')`, `null`, `"abc"`)
	expect_one(t, `base32_decode('MFRGG')`, `null`, `"abc"`)
	expect_one(t, `[base32_decode(base32_encode(input.xs[*]))]`, `{"xs":["hello","stury"]}`, `["hello","stury"]`)
	expect_one(t, `base58_encode('Hello World!')`, `null`, `"2NEpo7TZRRrLZSi2U"`)
	expect_one(t, `base58_decode('2NEpo7TZRRrLZSi2U')`, `null`, `"Hello World!"`)
	expect_one(t, `[base58_decode(base58_encode(input.xs[*]))]`, `{"xs":["abc","stury"]}`, `["abc","stury"]`)

	// uuid_v7() and uuid_v7(ms) with host hooks, plus error without host.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		host := query.Embed_Host{
			now = proc(_: rawptr) -> f64 { return 1717238096.123 },
			random = proc(_: rawptr, b: []u8) {
				for &dst, i in b { dst = u8(i) }
			},
		}
		opts := sq.Eval_Options{host = &host}
		res := run_eval_src(t, `uuid_v7()`, &h, query.NULL, opts)
		expect_json_values(t, &h, &res, []string{`"018fd35d-e0fb-7607-8809-0a0b0c0d0e0f"`})
		release_result(&h, &res)

		res = run_eval_src(t, `uuid_v7(1717238096123)`, &h, query.NULL, opts)
		expect_json_values(t, &h, &res, []string{`"018fd35d-e0fb-7607-8809-0a0b0c0d0e0f"`})
		release_result(&h, &res)

		// Without host hooks, uuid_v7 raises cleanly.
		res = run_eval_src(t, `uuid_v7()`, &h, query.NULL)
		testing.expect_value(t, res.status, query.Status.Error)
		release_result(&h, &res)
		query.clear_error(&h)

		// Invalid base32 / base58 / window size errors.
		for bad_q in ([]string{
			`base32_decode('!!!')`,
			`base58_decode('0OIl')`,
			`windows([1, 2], 0)`,
			`moving_avg([1, 2], 0)`,
			`prune(absent)`,
			`prune_nulls(absent)`,
		}) {
			res = run_eval_src(t, bad_q, &h, query.NULL)
			testing.expectf(t, res.status == .Error, "expected error for: %s", bad_q)
			release_result(&h, &res)
			query.clear_error(&h)
		}
	}
}

@(test)
header_where_on_for_and_group_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Basic header `where` on `for`, object-literal condition, and composition with body `where`.
	expect_one(t,
		`[for x in input where x.active { yield x.id }]`,
		`[{"id":1,"active":true},{"id":2,"active":false},{"id":3,"active":true}]`,
		`[1,3]`)
	expect_one(t,
		`[for x in input where x == { a: 1 } { yield x.a }]`,
		`[{"a":1},{"a":2},{"a":1,"b":3}]`,
		`[1]`)
	expect_one(t,
		`[for x in input where x.a > 0 { where x.b > 0; yield x.a + x.b }]`,
		`[{"a":-1,"b":5},{"a":2,"b":0},{"a":2,"b":3},{"a":4,"b":1}]`,
		`[5,5]`)

	// Header `where` combined with `left_join`, `let`, and post-join body `where`.
	expect_one(t,
		`[for u in input.users where u.active {
			left_join o in input.orders on o.uid == u.id
			let amt = o?.amt ?? 0
			where amt >= 10
			yield { name: u.name, amt }
		}]`,
		`{"users":[{"id":1,"name":"a","active":true},{"id":2,"name":"b","active":false},{"id":3,"name":"c","active":true}],"orders":[{"uid":1,"amt":25},{"uid":2,"amt":99},{"uid":3,"amt":5}]}`,
		`[{"name":"a","amt":25}]`)

	// Header `where` on top-level `group` (with and without `by`, plus composing with body clauses).
	expect_one(t,
		`[group r in input by k = r.k into rows where count(rows) > 1 {
			order by k
			yield { k, n: count(rows), total: sum(rows[*].v) }
		}]`,
		`[{"k":"b","v":2},{"k":"a","v":10},{"k":"b","v":3},{"k":"c","v":9},{"k":"a","v":5}]`,
		`[{"k":"a","n":2,"total":15},{"k":"b","n":2,"total":5}]`)
	expect_one(t,
		`[group r in input into rows where count(rows) > 1 { yield sum(rows[*].v) }]`,
		`[{"v":4},{"v":6}]`,
		`[10]`)
	expect_one(t,
		`[group r in input into rows where count(rows) > 2 { yield sum(rows[*].v) }]`,
		`[{"v":4},{"v":6}]`,
		`[]`)

	// Nested `for ... where ... { group ... where ... }`: pre-group + post-group filters.
	expect_one(t,
		`[for r in input where r.ok {
			group r by k = r.k into rows where count(rows) > 1 {
				order by k
				yield { k, n: count(rows) }
			}
		}]`,
		`[{"k":"a","ok":true},{"k":"a","ok":false},{"k":"b","ok":true},{"k":"b","ok":true},{"k":"c","ok":true},{"k":"c","ok":true},{"k":"c","ok":true}]`,
		`[{"k":"b","n":2},{"k":"c","n":3}]`)
}

@(test)
round2_absent_pattern_and_with_precedence_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Explicit `absent` pattern in `match`, `or`-patterns, record patterns, and `matches()`.
	expect_one(t, `match input.missing { absent -> "m", _ -> "p" }`, `{"a":1}`, `"m"`)
	expect_one(t, `match input.a { absent -> "m", _ -> "p" }`, `{"a":1}`, `"p"`)
	expect_one(t, `match input.missing { absent or null -> "empty", _ -> "val" }`, `{}`, `"empty"`)
	expect_one(t, `match input.a { absent or null -> "empty", _ -> "val" }`, `{"a":null}`, `"empty"`)
	expect_one(t, `match input.a { absent or null -> "empty", _ -> "val" }`, `{"a":false}`, `"val"`)
	expect_one(t, `match input { { host: h, tls: absent } -> h, _ -> "has-tls" }`, `{"host":"a"}`, `"a"`)
	expect_one(t, `match input { { host: h, tls: absent } -> h, _ -> "has-tls" }`, `{"host":"a","tls":false}`, `"has-tls"`)
	expect_one(t, `match input { { host: h, tls: absent or null } -> h, _ -> "has-tls" }`, `{"host":"a","tls":null}`, `"a"`)
	expect_one(t, `match input { { host: h, tls: absent or null } -> h, _ -> "has-tls" }`, `{"host":"a"}`, `"a"`)
	expect_one(t, `matches(input.missing, ~p{ absent })`, `{}`, `true`)
	expect_one(t, `matches(input.a, ~p{ absent })`, `{"a":null}`, `false`)
	expect_one(t, `matches(input.missing, ~p{ absent or null })`, `{}`, `true`)
	expect_one(t, `matches(input.missing, ~p{ _ })`, `{}`, `false`)
	expect_one(t, `matches({ a: 1 }, ~p{ a: 1, b: absent })`, `null`, `true`)
	expect_one(t, `matches({ a: 1, b: false }, ~p{ a: 1, b: absent })`, `null`, `false`)

	// Unmatched `absent` in `match` produces a clear diagnostic error.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, ok := build_json_input(&h, `{"a":1}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			res := run_eval_src(t, `match input.missing { _ -> "x" }`, &h, inp)
			testing.expect_value(t, res.status, query.Status.Error)
			msg := query.text_of(h.err.a)
			testing.expectf(t, strings.contains(msg, "no matching arm for absent"), "got %q", msg)
			release_result(&h, &res)
			query.clear_error(&h)
		}
	}

	// 2. `with { ... }` precedence with arithmetic, calls, and comparisons.
	expect_one(t, `(input with { @comment: "a" }).@comment`, `{"x":1}`, `["a"]`)
	expect_one(t, `trim(input.name) with { @comment: "a" }`, `{"name":"  hi  "}`, `"hi"`)
	expect_one(t, `(trim(input.name) with { @comment: "a" }).@comment`, `{"name":"  hi  "}`, `["a"]`)
	expect_one(t, `1 + 2 with { @comment: "sum" }`, `null`, `3`)
	expect_one(t, `(1 + 2 with { @comment: "sum" }).@comment`, `null`, `["sum"]`)
	expect_one(t, `input with { @comment: "a" } == input`, `{"x":1}`, `true`)
}

@(test)
regex_fragment_composition_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Match arm direct typed bindings (:int, :float, :bool) + fallthrough on coercion failure.
	expect_one(t, `
		let word = ~r/[^\s]+/;
		match input {
			~r/^%{word:n:int}$/ -> n + 1,
			_ -> 0,
		}
	`, `"42"`, `43`)
	expect_one(t, `
		let word = ~r/[^\s]+/;
		match input {
			~r/^%{word:n:int}$/ -> n + 1,
			_ -> 0,
		}
	`, `"-7"`, `-6`)
	expect_one(t, `
		let word = ~r/[^\s]+/;
		match input {
			~r/^%{word:n:int}$/ -> n + 1,
			_ -> 0,
		}
	`, `"abc"`, `0`)
	expect_one(t, `
		let word = ~r/[^\s]+/;
		match input {
			~r/^%{word:n:int}$/ -> n + 1,
			_ -> 0,
		}
	`, `"99999999999999999999999999999"`, `0`)

	// Float coercion: arithmetic + rejection of NaN/Inf/overflow.
	expect_one(t, `
		let tok = ~r/[^\s]+/;
		match input {
			~r/^%{tok:ms:float}s$/ -> ms * 1000,
			_ -> -1,
		}
	`, `"0.25s"`, `250`)
	expect_one(t, `
		let tok = ~r/[^\s]+/;
		match input {
			~r/^%{tok:v:float}$/ -> v,
			_ -> "bad",
		}
	`, `"NaN"`, `"bad"`)
	expect_one(t, `
		let tok = ~r/[^\s]+/;
		match input {
			~r/^%{tok:v:float}$/ -> v,
			_ -> "bad",
		}
	`, `"Inf"`, `"bad"`)
	expect_one(t, `
		let tok = ~r/[^\s]+/;
		match input {
			~r/^%{tok:v:float}$/ -> v,
			_ -> "bad",
		}
	`, `"1e999"`, `"bad"`)

	// Bool coercion: case-insensitive true/false + fallthrough on other text.
	expect_one(t, `
		let tok = ~r/\w+/;
		[for s in input {
			yield match s {
				~r/^%{tok:ok:bool}$/ -> if ok then "yes" else "no",
				_ -> "invalid",
			}
		}]
	`, `["true","TRUE","True","false","FALSE","False","yes","1"]`, `["yes","yes","yes","no","no","no","invalid","invalid"]`)

	// Guard using typed capture directly.
	expect_one(t, `
		let word = ~r/\w+/;
		match input {
			~r/^%{word:n:int}$/ if n >= 100 -> "big",
			~r/^%{word:n:int}$/ -> "small",
			_ -> "non-int",
		}
	`, `"120"`, `"big"`)

	// 2. Optional typed capture: matched -> int, absent -> null (in captures) / absent (in match arm).
	expect_one(t, `
		let word = ~r/[a-z.]+/;
		let uint = ~r/\d+/;
		let hp = ~r/^%{word:host}(?::%{uint:port:int})?$/;
		[regex_capture('api.local:8080', hp), regex_capture('api.local', hp)]
	`, `null`, `[{"host":"api.local","port":8080},{"host":"api.local","port":null}]`)
	expect_one(t, `
		let word = ~r/[a-z.]+/;
		let tok = ~r/\w+/;
		let hp = ~r/^%{word:host}(?::%{tok:port:int})?$/;
		[
			match 'api.local:8080' { ~r/^%{word:host}(?::%{tok:port:int})?$/ -> { host, port: port ?? null }, _ -> null },
			match 'api.local'      { ~r/^%{word:host}(?::%{tok:port:int})?$/ -> { host, port: port ?? null }, _ -> null },
			match 'api.local:abc'  { ~r/^%{word:host}(?::%{tok:port:int})?$/ -> { host, port: port ?? null }, _ -> "reject" },
		]
	`, `null`, `[{"host":"api.local","port":8080},{"host":"api.local","port":null},"reject"]`)

	// 3. matches() with %{frag:name:int} and ~p{ line: ~r/^%{uint:code:int} / }.
	expect_one(t, `
		let word = ~r/\w+/;
		[
			matches('42', ~r/^%{word:n:int}$/),
			matches('abc', ~r/^%{word:n:int}$/),
			matches({ line: '502 bad gateway' }, ~p{ line: ~r/^%{word:code:int} / }),
			matches({ line: 'ERR bad gateway' }, ~p{ line: ~r/^%{word:code:int} / }),
		]
	`, `null`, `[true,false,true,false]`)

	// 4. Transitive nested composition + nested typed capture inheritance.
	expect_one(t, `
		let oct = ~r/\d+/;
		let ver = ~r/%{oct}\.%{oct}/;
		let tag = ~r/^v%{ver:version}$/;
		regex_capture('v12.34', tag)
	`, `null`, `{"version":"12.34"}`)
	expect_one(t, `
		let host = ~r/[a-z]+/;
		let uint = ~r/\d+/;
		let hp = ~r/%{host:h}:%{uint:port:int}/;
		let req = ~r/^%{hp} %{uint:status:int}$/;
		regex_capture('web:8080 503', req)
	`, `null`, `{"h":"web","port":8080,"status":503}`)

	// 5. Escaping `\%{`, `\\%{a}`, bare `%`, and no double-expansion of `\%{` inside fragments.
	expect_one(t, `
		let a = ~r/\d+/;
		let tok = ~r/\%{x}/;
		[
			matches('%{x}', ~r/^\%{x}$/),
			matches('100%', ~r/^100%$/),
			matches('\42', ~r/^\\%{a}$/),
			matches('%{x}', ~r/^%{tok}$/),
		]
	`, `null`, `[true,true,true,true]`)

	// 6. Flagged fragments and /x preservation + extra runtime flags on regex_capture.
	expect_one(t, `
		let verb = ~r/get|post/i;
		let phrase = ~r/hello world/;
		let xnum = ~r/\d+ # digits/x;
		let p_verb = ~r/^%{verb:m} \/ok$/;
		let p_x = ~r/ ^ %{phrase:p} $ /x;
		let p_num = ~r/^%{xnum:n:int}$/;
		[
			matches('GET /ok', p_verb),
			matches('GET /OK', p_verb),
			matches('hello world', p_x),
			matches('helloworld', p_x),
			regex_capture('99', p_num).n + 1,
			regex_capture('GET /OK', p_verb, 'i').m,
		]
	`, `null`, `[true,false,true,false,100,"GET"]`)

	// 7. Block-level `let` fragments & shadowing in `for`.
	expect_one(t, `
		let tok = ~r/\d+/;
		[for s in input {
			let tok = ~r/[a-z]+/;
			yield regex_capture(s, ~r/^%{tok:v}$/)?.v ?? null
		}]
	`, `["abc","123"]`, `["abc",null]`)

	// 8. regex_replace_all skips matches that fail typed coercion.
	expect_one(t, `
		let word = ~r/\w+/;
		regex_replace_all('a 12 b 34', ~r/%{word:n:int}/, '#')
	`, `null`, `"a # b #"`)
}

@(test)
summary_empty_and_check_search_loc_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `summary([])` and empty sequences return `null` (not `[]`).
	expect_one(t, `summary([])`, `null`, `null`)
	expect_one(t, `summary(for x in [] { yield x })`, `null`, `null`)

	// 2. `assert on m:` (and default target `m`) inherit `m.loc` for `search()` comment/text matches,
	//    and fall back to `m.node` origin when a synthesized object carries `node` without `loc`.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		src := "{\n  // secret: hunter2\n  \"cfg\": { \"ok\": true }\n}\n"
		doc, derr := json.build(transmute([]u8)src, .Jsonc)
		testing.expect_value(t, derr, nil)
		if derr == nil {
			inp, vst := query.document_value(&h, doc, owned = true)
			testing.expect_value(t, vst, query.Status.Ok)
			if vst == .Ok {
				defer query.release(&h, inp)

				prog, errs := sq.compile(`check { for m in search(input, ~r/hunter2/, { comments: true }) { assert on m: false else "secret" } }`, {}, context.allocator)
				testing.expect_value(t, len(errs), 0)
				if len(errs) > 0 {
					sq.destroy_errors(errs, context.allocator)
				} else {
					defer sq.destroy_program(prog)
					findings, fst := sq.eval_check(prog, &h, sq.Eval_Options{input = inp, source_file = "cfg.jsonc"}, context.allocator)
					testing.expect_value(t, fst, query.Status.Ok)
					defer sq.destroy_findings(findings, context.allocator)
					testing.expect_value(t, len(findings), 1)
					if len(findings) == 1 {
						f := findings[0]
						testing.expect_value(t, f.message, "secret")
						testing.expect(t, f.has_loc)
						testing.expect_value(t, f.line, 2)
						testing.expect(t, f.col > 1)
						testing.expect(t, f.offset > 0)
						testing.expect_value(t, f.length, len("hunter2"))
						testing.expect_value(t, f.format, "jsonc")
						testing.expect_value(t, f.file, "cfg.jsonc")
					}
				}

				// Implicit default target `m` in `for m in search(...)` also inherits `m.loc`.
				prog2, errs2 := sq.compile(`check { for m in search(input, ~r/hunter2/, { comments: true }) { assert false else "secret" } }`, {}, context.allocator)
				testing.expect_value(t, len(errs2), 0)
				if len(errs2) > 0 {
					sq.destroy_errors(errs2, context.allocator)
				} else {
					defer sq.destroy_program(prog2)
					findings2, fst2 := sq.eval_check(prog2, &h, sq.Eval_Options{input = inp, source_file = "cfg.jsonc"}, context.allocator)
					testing.expect_value(t, fst2, query.Status.Ok)
					defer sq.destroy_findings(findings2, context.allocator)
					testing.expect_value(t, len(findings2), 1)
					if len(findings2) == 1 {
						testing.expect(t, findings2[0].has_loc)
						testing.expect_value(t, findings2[0].line, 2)
						testing.expect_value(t, findings2[0].file, "cfg.jsonc")
					}
				}

				// Fallback to `target.node` origin when `loc` is absent.
				prog3, errs3 := sq.compile(`check { assert on { node: input.cfg }: false else "via node" }`, {}, context.allocator)
				testing.expect_value(t, len(errs3), 0)
				if len(errs3) > 0 {
					sq.destroy_errors(errs3, context.allocator)
				} else {
					defer sq.destroy_program(prog3)
					findings3, fst3 := sq.eval_check(prog3, &h, sq.Eval_Options{input = inp, source_file = "cfg.jsonc"}, context.allocator)
					testing.expect_value(t, fst3, query.Status.Ok)
					defer sq.destroy_findings(findings3, context.allocator)
					testing.expect_value(t, len(findings3), 1)
					if len(findings3) == 1 {
						testing.expect(t, findings3[0].has_loc)
						testing.expect_value(t, findings3[0].line, 3)
						testing.expect_value(t, findings3[0].file, "cfg.jsonc")
					}
				}
			}
		}
	}

	// 3. Zero-copy `search(raw(input), ...)` preserves captures, offsets, line/col, and file.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		raw_txt := "line1\nERROR svc=auth msg=fail\nline3\n"
		res := run_eval_src(
			t,
			`[for m in search(raw(input), ~r/ERROR svc=(?<svc>[a-z]+)/) { yield { v: m.value, svc: m.captures.svc, line: m.loc.line, col: m.loc.column, off: m.loc.offset, file: m.loc.file } }]`,
			&h,
			query.ABSENT,
			sq.Eval_Options{raw_source = raw_txt, source_file = "app.log"},
		)
		expect_json_values(t, &h, &res, []string{`[{"v":"ERROR svc=auth","svc":"auth","line":2,"col":1,"off":6,"file":"app.log"}]`})
		release_result(&h, &res)

		// Also works with `-R`-style string input when `raw_source` is empty.
		res2 := run_eval_src(
			t,
			`[for m in search(raw(input), ~r/svc=(?<svc>[a-z]+)/) { yield { svc: m.captures.svc, line: m.loc.line, col: m.loc.column } }]`,
			&h,
			query.text_borrowed(raw_txt),
		)
		expect_json_values(t, &h, &res2, []string{`[{"svc":"auth","line":2,"col":7}]`})
		release_result(&h, &res2)
	}
}

@(test)
runtime_errors_rich_messages :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	expect_err_contains :: proc(t: ^testing.T, h: ^query.Heap, src: string, want: string) {
		res := run_eval_src(t, src, h, query.NULL)
		defer release_result(h, &res)
		testing.expectf(t, res.status == .Error, "expected error for: %s", src)
		msg := query.text_of(h.err.a) if (h.err.kind == .Raised && query.type_of(h.err.a) == .String) else h.err.detail
		testing.expectf(t, strings.contains(msg, want), "expected %q in %q for %s", want, msg, src)
		query.clear_error(h)
	}

	// 1. percentile out-of-range quantile reports clear message.
	expect_err_contains(t, &h, `percentile([1, 2, 3], 1.5)`, "percentile quantile p must be in [0, 1]")
	expect_err_contains(t, &h, `percentile([1, 2, 3], -0.1)`, "percentile quantile p must be in [0, 1]")

	// 2. to_date / to_time / to_datetime parse errors name the function and value (truncating very long inputs).
	expect_err_contains(t, &h, `to_date("2026-02-30")`, "to_date: invalid date '2026-02-30'")
	expect_err_contains(t, &h, `to_time("25:00:00")`, "to_time: invalid time '25:00:00'")
	expect_err_contains(t, &h, `to_datetime("not-a-dt")`, "to_datetime: invalid datetime 'not-a-dt'")
	expect_err_contains(t, &h, `to_date("12:34:56")`, "to_date: invalid date '12:34:56'")
	expect_err_contains(
		t,
		&h,
		`to_datetime("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")`,
		"to_datetime: invalid datetime 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa...'",
	)
	expect_one(t, `try_date("2026-02-30") ?? "ok"`, `null`, `"ok"`)
	expect_one(t, `try_time("25:00:00") ?? "ok"`, `null`, `"ok"`)
	expect_one(t, `try_datetime("not-a-dt") ?? "ok"`, `null`, `"ok"`)

	// 3. Destructuring let mismatches report the specific reason with the standard prefix.
	expect_err_contains(t, &h, `let { nope } = { a: 1 }; nope`, "let pattern did not match value: missing field 'nope'")
	expect_err_contains(t, &h, `let { a } = [1, 2]; a`, "let pattern did not match value: expected object, got array")
	expect_err_contains(t, &h, `let [a, b, ...rest] = [1]; a`, "let pattern did not match value: expected array of at least 2 elements, got 1")
	expect_err_contains(t, &h, `let [a, b] = [1]; a`, "let pattern did not match value: expected array of 2 elements, got 1")
	expect_err_contains(t, &h, `let [1, x] = [2, 3]; x`, "let pattern did not match value: at index 0: literal mismatch")
	expect_err_contains(t, &h, `let { a: { b } } = { a: {} }; b`, "let pattern did not match value: field 'a': missing field 'b'")

	// 4. Source shape validation failure in query mode includes the aux source filename.
	{
		doc, derr := json.build(transmute([]u8)string(`{"name": 123}`), .Json, {})
		testing.expect_value(t, derr, nil)
		if derr == nil {
			src_val, vst := query.document_value(&h, doc, owned = true)
			testing.expect_value(t, vst, query.Status.Ok)
			if vst == .Ok {
				defer query.release(&h, src_val)
				srcs := make(map[string]query.Value, 1, context.allocator)
				defer delete(srcs)
				srcs["alpha"] = src_val
				sfiles := make(map[string]string, 1, context.allocator)
				defer delete(sfiles)
				sfiles["alpha"] = "alpha.json"
				res := run_eval_src(
					t,
					`shape Item { name: string } source alpha: Item = "alpha.json"; alpha.name`,
					&h,
					query.NULL,
					sq.Eval_Options{sources = srcs, source_files = sfiles},
				)
				defer release_result(&h, &res)
				testing.expect_value(t, res.status, query.Status.Error)
				msg := query.text_of(h.err.a) if (h.err.kind == .Raised && query.type_of(h.err.a) == .String) else h.err.detail
				testing.expectf(t, strings.contains(msg, "source 'alpha' (alpha.json) validation failed at /name (line 1, col 10):"), "got %q", msg)
				query.clear_error(&h)
			}
		}
	}
}

@(test)
regex_replace_braced_numeric_backrefs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `regex_replace_all("foo-42", ~r/(\w+)-(\d+)/, "${2}-${1}")`, `null`, `"42-foo"`)
	expect_one(t, `regex_replace("foo-42", ~r/(\w+)-(\d+)/, "${0}=[${2}][${1}]")`, `null`, `"foo-42=[42][foo]"`)
	expect_one(t, `regex_replace_all("a1 b2", ~r/([a-z])(\d)/, "${1}0-${2}")`, `null`, `"a0-1 b0-2"`)
	expect_one(t, `regex_replace_all("foo-42", ~r/(?<w>\w+)-(\d+)/, "${2}:${w}:$1")`, `null`, `"42:foo:foo"`)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	res := run_eval_src(t, `regex_replace_all("foo-42", ~r/(\w+)-(\d+)/, "${9}")`, &h, query.NULL)
	defer release_result(&h, &res)
	testing.expect_value(t, res.status, query.Status.Error)
	msg := query.text_of(h.err.a) if (h.err.kind == .Raised && query.type_of(h.err.a) == .String) else h.err.detail
	testing.expectf(t, strings.contains(msg, "unknown numeric capture group"), "got %q", msg)
}

@(test)
same_distinguishes_int_and_float :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_one(t, `1 == 1.0`, `null`, `true`)
	expect_one(t, `1 same 1.0`, `null`, `false`)
	expect_one(t, `1.0 same 1`, `null`, `false`)
	expect_one(t, `1 same 1`, `null`, `true`)
	expect_one(t, `1.0 same 1.0`, `null`, `true`)
	expect_one(t, `[1] same [1.0]`, `null`, `false`)
	expect_one(t, `{a: 1} same {a: 1.0}`, `null`, `false`)
	expect_one(t, `[1, 2.0] same [1, 2.0]`, `null`, `true`)
	expect_one(t, `(1 with { @comment: 'c' }) same (1 with { @comment: 'c' })`, `null`, `true`)
	expect_one(t, `(1.5 with { @comment: 'c' }) same (1.5 with { @comment: 'c' })`, `null`, `true`)

	// Document-backed numbers: int vs float, overlays preserving base number kind, and raw spelling (`1.0` vs `1.00`).
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	doc, derr := json.build(transmute([]u8)string(`{"i": 1, "f1": 1.0, "f2": 1.00, "f3": 1.0}`), .Json, {})
	testing.expect_value(t, derr, nil)
	if derr == nil {
		inp, vst := query.document_value(&h, doc, owned = true)
		testing.expect_value(t, vst, query.Status.Ok)
		if vst == .Ok {
			defer query.release(&h, inp)
			res := run_eval_src(
				t,
				`[input.i == input.f1, input.i same input.f1, input.f1 same input.f2, input.f1 same input.f3, input.i same 1, input.i same 1.0, input.f1 same 1, input.f1 same 1.0, (input.i with { @comment: 'c' }) same (input.f1 with { @comment: 'c' })]`,
				&h,
				inp,
			)
			expect_json_values(t, &h, &res, []string{`[true,false,false,true,true,false,false,true,false]`})
			release_result(&h, &res)
		}
	}
}

@(test)
facts_only_genuinely_attached :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// Plain JSON returns [] (no synthesized template_syntax/name/content).
	{
		doc, derr := json.build(transmute([]u8)string(`{"foo":"bar"}`), .Json, {})
		testing.expect_value(t, derr, nil)
		if derr == nil {
			inp, vst := query.document_value(&h, doc, owned = true)
			testing.expect_value(t, vst, query.Status.Ok)
			if vst == .Ok {
				defer query.release(&h, inp)
				res := run_eval_src(t, `facts(input.foo)`, &h, inp)
				expect_json_values(t, &h, &res, []string{`[]`})
				release_result(&h, &res)
			}
		}
	}

	// JSONC with comment on sibling vs comment on target node.
	{
		doc, derr := json.build(transmute([]u8)string(`{"a": /* sib */ 1, "foo": "bar", "c": /* note */ "baz"}`), .Jsonc, {})
		testing.expect_value(t, derr, nil)
		if derr == nil {
			inp, vst := query.document_value(&h, doc, owned = true)
			testing.expect_value(t, vst, query.Status.Ok)
			if vst == .Ok {
				defer query.release(&h, inp)
				res := run_eval_src(t, `[facts(input.foo), facts(input.c)]`, &h, inp)
				expect_json_values(t, &h, &res, []string{`[[],[{"kind":"comment","value":"note"}]]`})
				release_result(&h, &res)
			}
		}
	}

	// Synthetic string overlays emit only explicitly attached facts.
	expect_one(t, `facts("bar" with { @comment: "hi" })`, `null`, `[{"kind":"comment","value":"hi"}]`)
	expect_one(t, `facts("bar" with { @template_syntax: true })`, `null`, `[{"kind":"template_syntax","value":true}]`)
	expect_one(t, `facts("bar" with { @template_syntax: false })`, `null`, `[{"kind":"template_syntax","value":false}]`)

	// Synthetic temporal values and synthetic `with` overlays have no document origin: `raw()` and `loc()` return absent.
	expect_one(t, `raw(to_date("2026-01-02")) == absent`, `{}`, `true`)
	expect_one(t, `raw(to_datetime("2026-01-02T03:04:05Z")) == absent`, `{}`, `true`)
	expect_one(t, `raw(to_time("03:04:05")) == absent`, `{}`, `true`)
	expect_one(t, `raw(1 with { @tag: "x" }) == absent`, `{}`, `true`)
	expect_one(t, `loc(to_date("2026-01-02")) == absent`, `{}`, `true`)

	// Markup (XML) preserves @name, @content, and attributes, while omitting synthesized @template_syntax=false.
	{
		doc, derr := xml.build(transmute([]u8)string(`<r id="1">hello</r>`), .Xml, {})
		testing.expect_value(t, derr, nil)
		if derr == nil {
			inp, vst := query.document_value(&h, doc, owned = true)
			testing.expect_value(t, vst, query.Status.Ok)
			if vst == .Ok {
				defer query.release(&h, inp)
				res := run_eval_src(t, `[for f in facts(input.r) { yield f.kind }]`, &h, inp)
				expect_json_values(t, &h, &res, []string{`["name","content","attribute"]`})
				release_result(&h, &res)
			}
		}
	}
	{
		doc, derr := xml.build(transmute([]u8)string(`<r>plain</r>`), .Xml, {})
		testing.expect_value(t, derr, nil)
		if derr == nil {
			inp, vst := query.document_value(&h, doc, owned = true)
			testing.expect_value(t, vst, query.Status.Ok)
			if vst == .Ok {
				defer query.release(&h, inp)
				res := run_eval_src(t, `[for f in facts(input.r) { yield [f.kind, f.value] }]`, &h, inp)
				expect_json_values(t, &h, &res, []string{`[["name","r"],["content","plain"]]`})
				release_result(&h, &res)
			}
		}
	}
}

@(test)
sq_review_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Newline-separated declarations followed by `[...]`, `(...)`, or `{...}` after `update`/`check`.
	expect_one(t, "let x = 1\n[x]", `null`, `[1]`)
	expect_one(t, "let items = input.items\n[for r in items { yield r.name }]", `{"items":[{"name":"a"},{"name":"b"}]}`, `["a","b"]`)
	expect_one(t, "def f(x) = x + 1\n[f(1), f(2)]", `null`, `[2,3]`)
	expect_one(t, "let a = 2\nlet b = a\n(a + b) * 2", `null`, `8`)
	expect_one(t, "let update = 1\nlet y = update\n{ val: y }", `null`, `{"val":1}`)

	// `def f(xs: seq) = [xs[*]]` behaves identically on Sequences and array values.
	expect_one(t, `def flat(xs: seq) = [xs[*]]; flat([[1, 2], [3, 4]][*])`, `null`, `[1,2,3,4]`)
	expect_one(t, `def flat(xs: seq) = [xs[*]]; flat([[1, 2], [3, 4]])`, `null`, `[1,2,3,4]`)
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		for src in ([?]string{
			`def flat(xs: seq) = [xs[*]]; flat([1, 2][*])`,
			`def flat(xs: seq) = [xs[*]]; flat([1, 2])`,
		}) {
			r := run_eval_src(t, src, &h, query.NULL)
			testing.expect_value(t, r.status, query.Status.Error)
			msg := query.text_of(h.err.a) if (h.err.kind == .Raised && query.type_of(h.err.a) == .String) else h.err.detail
			testing.expectf(t, strings.contains(msg, "element projection requires an array, got number"), "%s: got %q", src, msg)
			release_result(&h, &r)
			query.clear_error(&h)
		}
	}

	// Mapped `search(raw(...), pats[*])` preserves source `loc()` on both `input` and aux `sources`.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		raw_txt := "line1\na=1 b=2\n"
		res := run_eval_src(
			t,
			`[for m in search(raw(input), ["a=1", "b=2"][*]) { yield { v: m.value, line: m.loc.line, col: m.loc.column, file: m.loc.file } }]`,
			&h,
			query.ABSENT,
			sq.Eval_Options{raw_source = raw_txt, source_file = "in.log"},
		)
		expect_json_values(t, &h, &res, []string{`[{"v":"a=1","line":2,"col":1,"file":"in.log"},{"v":"b=2","line":2,"col":5,"file":"in.log"}]`})
		release_result(&h, &res)

		doc, derr := json.build(transmute([]u8)string("{\n  \"a\": \"hello\",\n  \"b\": \"world\"\n}\n"), .Json, {})
		testing.expect_value(t, derr, nil)
		if derr == nil {
			other, ost := query.document_value(&h, doc, owned = true)
			testing.expect_value(t, ost, query.Status.Ok)
			if ost == .Ok {
				defer query.release(&h, other)
				srcs := make(map[string]query.Value, 1, context.allocator)
				defer delete(srcs)
				srcs["other"] = other
				res2 := run_eval_src(
					t,
					`[for m in search(raw(sources.other), ["hello", "world"][*]) { yield { v: m.value, line: m.loc.line, col: m.loc.column, fmt: m.loc.format } }]`,
					&h,
					query.NULL,
					sq.Eval_Options{sources = srcs},
				)
				expect_json_values(t, &h, &res2, []string{`[{"v":"hello","line":2,"col":9,"fmt":"json"},{"v":"world","line":3,"col":9,"fmt":"json"}]`})
				release_result(&h, &res2)
			}
		}
	}

	// Modulo on `.Node` integral floats matches float literals; null/absent/zero-divisor edge cases.
	expect_one(t, `(input.x % 2) same 1.0`, `{"x": 5.0}`, `true`)
	expect_one(t, `(input.x % 2) same -1.0`, `{"x": -5.0}`, `true`)
	expect_one(t, `(input.x % 3) same (1e300 % 3)`, `{"x": 1e300}`, `true`)
	expect_one(t, `(input.a % input.b) same 0.0`, `{"a": 9007199254740993, "b": 2.0}`, `true`)
	expect_one(t, `null % 2`, `null`, `null`)
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		for src in ([?]string{`absent % 2`, `1.5 % 0`}) {
			r := run_eval_src(t, src, &h, query.NULL)
			testing.expectf(t, r.status == .Error, "expected error for: %s", src)
			release_result(&h, &r)
			query.clear_error(&h)
		}
	}

	// Bare `.Member` condition reports the member's own line:col offset on non-boolean error.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		doc, derr := json.build(transmute([]u8)string(`[{"name":"alice"}]`), .Json, {})
		testing.expect_value(t, derr, nil)
		if derr == nil {
			inp, vst := query.document_value(&h, doc, owned = true)
			testing.expect_value(t, vst, query.Status.Ok)
			if vst == .Ok {
				defer query.release(&h, inp)
				res := run_eval_src(t, `for r in input { where r.name; yield r }`, &h, inp)
				defer release_result(&h, &res)
				testing.expect_value(t, res.status, query.Status.Error)
				msg := query.text_of(h.err.a) if (h.err.kind == .Raised && query.type_of(h.err.a) == .String) else h.err.detail
				testing.expectf(t, strings.contains(msg, "1:25:"), "got %q", msg)
			}
		}
	}

	// `from_members(members(input))` preserves YAML view provenance and facts.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		ydoc, yerr := yaml.build(transmute([]u8)string("# note-a\na: 1\nb: 'quoted'\n"), .Yaml_1_2, {})
		testing.expect_value(t, yerr, nil)
		if yerr == nil {
			inp, vst := query.document_value(&h, ydoc, owned = true)
			testing.expect_value(t, vst, query.Status.Ok)
			if vst == .Ok {
				defer query.release(&h, inp)
				res := run_eval_src(t, `let o = from_members(members(input)); [o.a is input.a, o.a.@comment, o.b.@style]`, &h, inp)
				expect_json_values(t, &h, &res, []string{`[true,["note-a"],"single"]`})
				release_result(&h, &res)
			}
		}
	}
	// G110-F02: 33-param def does not panic slicing stack buffer; G111-F01: order_by budget abort has no double-release.
	expect_one(t, `def f(a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15,a16,a17,a18,a19,a20,a21,a22,a23,a24,a25,a26,a27,a28,a29,a30,a31,a32) = a0; f(0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32)`, `null`, `0`)
	{
		h: query.Heap; query.heap_init(&h, context.allocator); defer query.heap_destroy(&h)
		inp, ok := build_json_input(&h, `{"xs":[{"x":3,"y":1},{"x":1,"y":2},{"x":2,"y":3},{"x":1,"y":1},{"x":4,"y":0},{"x":0,"y":9},{"x":5,"y":2},{"x":2,"y":0}]}`)
		if ok { defer query.release(&h, inp); for lim in ([?]u64{10, 15, 20, 25}) { sb := query.step_budget_init(lim, nil, 1); res := run_eval_src(t, `for r in input.xs { order by r.x, r.y; yield r.x }`, &h, inp, sq.Eval_Options{steps = &sb}); testing.expect_value(t, res.status, query.Status.Error); release_result(&h, &res); query.clear_error(&h) } }
	}
	// Declared def return type runtime check, zip on tape arrays, streaming search on seq param, and pure top-level let join cache reuse.
	expect_one(t, `def f(x): int = x; f(42)`, `null`, `42`)
	{
		h: query.Heap; query.heap_init(&h, context.allocator); defer query.heap_destroy(&h)
		res := run_eval_src(t, `def f(x): int = x; f('nope')`, &h, query.NULL)
		testing.expect(t, res.status == .Error && strings.contains(query.error_summary(&h.err, ""), "return value of 'f'"))
		release_result(&h, &res); query.clear_error(&h)
	}
	expect_one(t, `[zip(input.a, input.b)]`, `{"a":[1,2],"b":["x","y"]}`, `[[1,"x"],[2,"y"]]`)
	expect_one(t, `def find_nums(xs: seq) = search(xs, ~r/\d+/); [find_nums(input.lines).value]`, `{"lines":["a1","b","c22"]}`, `["1","22"]`)
	expect_one(t, `[for x in input { order by x desc; limit 5000; yield x }]`, `[3,1,4,2]`, `[4,3,2,1]`)
	{
		prog, errs := sq.compile(`let tbl = sources.users; [for o in input { join u in tbl on o.uid == u.id; yield u.name }]`, {}, context.allocator)
		defer sq.destroy_errors(errs, context.allocator)
		defer sq.destroy_program(prog)
		testing.expect(t, prog != nil && len(errs) == 0)
		if prog != nil {
			h: query.Heap; query.heap_init(&h, context.allocator); defer query.heap_destroy(&h)
			uval, uok := build_json_input(&h, `[{"id":1,"name":"ada"}]`)
			oval, ook := build_json_input(&h, `[{"uid":1}]`)
			if uok && ook {
				defer query.release(&h, uval); defer query.release(&h, oval)
				srcs := make(map[string]query.Value); srcs["users"] = uval
				defer delete(srcs)
				run: sq.Run; testing.expect(t, sq.run_init(&run, prog, context.allocator)); defer sq.run_destroy(&run)
				sink: Test_Sink; defer { for v in sink.vals { query.release(&h, v) }; delete(sink.vals) }
				testing.expect_value(t, sq.eval_with_run(&run, &h, {input = oval, sources = srcs}, test_sink, &sink), query.Status.Ok)
				testing.expect_value(t, len(run.join_caches), 1)
				testing.expect(t, run.join_caches[0].hashable)
			}
		}
	}
	// Compact failing-allocator OOM sweep over sq.eval (zero leaks).
	{
		prog, errs := sq.compile(`[for x in input.xs { where x.v > 0; order by x.v desc; yield { k: x.k, v: x.v + 1 } }]`, {}, context.allocator)
		defer sq.destroy_errors(errs, context.allocator)
		defer sq.destroy_program(prog)
		if prog != nil {
			sw := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
				p := (^sq.Program)(data)
				h: query.Heap; query.heap_init(&h, a); defer query.heap_destroy(&h)
				doc, berr := json.build(transmute([]u8)string(`{"xs":[{"k":"a","v":2},{"k":"b","v":1}]}`), .Json, {}, a)
				if berr != nil { return }
				inp, dst := query.document_value(&h, doc, true)
				if dst != .Ok { tape.destroy_document(&doc); return }
				defer query.release(&h, inp)
				_ = sq.eval(p, &h, {input = inp}, proc(u: rawptr, v: query.Value) -> (bool, query.Status) {
					query.release((^query.Heap)(u), v); return true, .Ok
				}, &h)
			}, prog, limit = 500)
			testing.expectf(t, sw.bad == 0 && sw.refused > 0, "eval OOM sweep: runs=%d refused=%d bad=%d first_bad=%d", sw.runs, sw.refused, sw.bad, sw.first_bad)
		}
	}
}

@(test)
eval_value_expr_fast_path_charges_max_steps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	prog, errs := sq.compile(`input.a`, {}, context.allocator)
	defer sq.destroy_errors(errs, context.allocator)
	defer sq.destroy_program(prog)
	testing.expect(t, prog != nil && len(errs) == 0)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	doc, berr := json.build(transmute([]u8)string(`{"a":42}`))
	testing.expect_value(t, berr, nil)
	inp, dst := query.document_value(&h, doc, true)
	testing.expect_value(t, dst, query.Status.Ok)
	defer query.release(&h, inp)

	// Fast-path member access `input.a` must charge `ctx_step`: 1-step budget goes from left=1 -> left=0.
	sb := query.step_budget_init(1, nil)
	st := sq.eval(prog, &h, {input = inp, steps = &sb}, proc(u: rawptr, v: query.Value) -> (bool, query.Status) {
		query.release((^query.Heap)(u), v)
		return true, .Ok
	}, &h)
	testing.expectf(t, st == .Ok && sb.left == 0, "expected input.a fast path to consume 1 step, got st=%v left=%d", st, sb.left)

	// Under a 0-step budget (wait: limit=0 means unlimited), run a 2-step expression or pass `input.a` after spending 1 step.
	sb2 := query.step_budget_init(1, nil)
	testing.expect_value(t, query.step_budget_take(&sb2), query.Step_Status.Ok)
	st2 := sq.eval(prog, &h, {input = inp, steps = &sb2}, proc(u: rawptr, v: query.Value) -> (bool, query.Status) {
		query.release((^query.Heap)(u), v)
		return true, .Ok
	}, &h)
	testing.expectf(t, st2 != .Ok, "expected step budget exhaustion on input.a fast path with 0 steps left, got %v", st2)
}

@(test)
algebraic_group_big_int_mixed_minmax_and_large_big_avg :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Algebraic `group ... by ...` preserves exact i128/BigInt precision for sum/avg and total order for mixed-kind min/max.
	wide_in := `{"nums":[` +
		`{"k":"w","v":9007199254740993},{"k":"w","v":1},` +
		`{"k":"b","v":9223372036854775807},{"k":"b","v":9223372036854775807},{"k":"b","v":9223372036854775807},{"k":"b","v":9223372036854775807}` +
		`],"mixed":[` +
		`{"k":"m","v":10},{"k":"m","v":"alpha"},{"k":"m","v":true}` +
		`]}`
	expect_one(t,
		`[group x in input.nums by k = x.k into rows { yield { k, s: sum(rows[*].v), a: avg(rows[*].v) } }]`,
		wide_in,
		`[{"k":"w","s":9007199254740994,"a":4503599627370497},{"k":"b","s":36893488147419103228,"a":9223372036854775807}]`,
	)
	// Mixed-kind min/max inside algebraic group (matches standalone `min`/`max` total order).
	expect_one(t,
		`[group x in input.mixed by k = x.k into rows { yield { k, mn: min(rows[*].v), mx: max(rows[*].v) } }]`,
		wide_in,
		`[{"k":"m","mn":true,"mx":"alpha"}]`,
	)

	// 2. `avg([10^308, 10^308, 10^308, 1])` over `.Big` integers stays finite (never overflows to Inf).
	zeros308 := strings.repeat("0", 308, context.temp_allocator)
	ten308 := strings.concatenate({"1", zeros308}, context.temp_allocator)
	huge_arr := strings.concatenate({"[", ten308, ",", ten308, ",", ten308, ",1]"}, context.temp_allocator)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, ok := build_json_input(&h, huge_arr)
	testing.expect(t, ok)
	defer query.release(&h, inp)
	res := run_eval_src(t, `avg(input)`, &h, inp)
	defer release_result(&h, &res)
	testing.expect_value(t, res.status, query.Status.Ok)
	testing.expect_value(t, len(res.vals), 1)
	if len(res.vals) == 1 {
		f := query.as_f64(res.vals[0])
		testing.expectf(t, f > 7.4e307 && f < 7.6e307, "expected finite ~7.5e307, got %v", f)
	}
}
