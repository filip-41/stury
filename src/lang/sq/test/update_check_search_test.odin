package sq_tests

import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:formats/xml"
import "stury:lang/sq"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:testkit"

@(private)
build_jsonc_input :: proc(h: ^query.Heap, src: string) -> (query.Value, bool) {
	doc, err := json.build(transmute([]u8)src, .Jsonc, {})
	if err != nil { return query.ABSENT, false }
	v, st := query.document_value(h, doc, owned = true)
	if st != .Ok {
		tape.destroy_document(&doc)
		return query.ABSENT, false
	}
	return v, true
}

@(private)
overlay_json_bytes :: proc(t: ^testing.T, h: ^query.Heap, ov_val: query.Value, kind := json.Spec.Json) -> string {
	ov, _, ok := query.overlay_handle(ov_val)
	testing.expect(t, ok)
	if !ok { return "" }
	res, cerr := json.commit(ov, kind, {}, context.allocator)
	testing.expectf(t, cerr == nil, "commit failed: %v", cerr)
	if cerr != nil { return "" }
	defer edit.destroy_commit_result(&res)
	return string(res.bytes)
}

@(private)
expect_update_jsonc :: proc(t: ^testing.T, h: ^query.Heap, src: string, prog_src: string, want: string) {
	prog, errs := sq.compile(prog_src, {}, context.allocator)
	if len(errs) > 0 {
		testing.expectf(t, false, "compile failed: %s", errs[0].message)
		sq.destroy_errors(errs, context.allocator)
		return
	}
	defer sq.destroy_program(prog)
	inp, ok := build_jsonc_input(h, src)
	testing.expect(t, ok, "failed to build input")
	if !ok { return }
	defer query.release(h, inp)
	res := run_eval_src(t, prog_src, h, inp)
	defer release_result(h, &res)
	testing.expectf(t, res.status == .Ok, "update failed: %v %v", res.err_kind, res.err_budget)
	if res.status != .Ok || len(res.vals) == 0 { return }
	got := overlay_json_bytes(t, h, res.vals[0], json.Spec.Jsonc)
	testing.expectf(t, got == want, "got %s, want %s", got, want)
}

@(test)
update_all_verbs_and_facets :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	src := `{"title":"old","temp":1,"old":"x","tags":["a","b"],"items":[{"id":1},{"id":2}],"labels":{"env":"dev"},"s":1}`
	update := `
update {
	set input.title = 'new'
	set input.ans = 42
	drop input.temp
	rename input.old -> renamed
	insert 'z' before input.tags[0]
	insert 'y' after input.tags[1]
	append input.tags = 'tail'
	prepend input.tags = 'head'
	move input.items[1] before input.items[0]
	merge input.labels = { env: 'prod', tier: 'core' }
	set input.s = 3
	set input.s.@style = 'plain'
}
`
	prog, errs := sq.compile(update, {}, context.allocator)
	if len(errs) > 0 {
		testing.expectf(t, false, "compile failed: %s", errs[0].message)
		sq.destroy_errors(errs, context.allocator)
		return
	}
	defer sq.destroy_program(prog)
	inp, ok := build_jsonc_input(&h, src)
	testing.expect(t, ok)
	if !ok { return }
	defer query.release(&h, inp)
	res := run_eval_src(t, update, &h, inp)
	defer release_result(&h, &res)
	testing.expectf(t, res.status == .Ok, "update failed: %v %v", res.err_kind, res.err_budget)
	if res.status != .Ok || len(res.vals) == 0 { return }
	got := overlay_json_bytes(t, &h, res.vals[0])
	want := `{"title":"new","renamed":"x","tags":["head","z","a","b","y","tail"],"items":[{"id":2},{"id":1}],"labels":{"env":"prod","tier":"core"},"s":3,"ans":42}`
	testing.expectf(t, got == want, "got %s, want %s", got, want)
	// Facet composition: style fact lives alongside the replaced scalar value.
	sval, _ := query.member(&h, res.vals[0], "s")
	defer query.release(&h, sval)
	sv, sst := query.fact_read(&h, sval, .Style)
	testing.expect_value(t, sst, query.Status.Ok)
	defer query.release(&h, sv)
	testing.expect_value(t, query.text_of(sv), "plain")
}

@(test)
update_swap_semantic_facts_and_noops :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	// Swap via snapshot semantics.
	expect_update_jsonc(t, &h, `{"a":1,"b":2}`, `update { set input.a = input.b; set input.b = input.a }`, `{"a":2,"b":1}`)
	// View RHS contributes only its semantic value unless explicit facts are attached.
	src := `{/* on a */ "a": 1, /* on b */ "b": 2}`
	prog, errs := sq.compile(`update { set input.a = input.b }`, {}, context.allocator)
	testing.expect_value(t, len(errs), 0)
	if len(errs) == 0 {
		defer sq.destroy_program(prog)
		inp, ok := build_jsonc_input(&h, src)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			res := run_eval_src(t, `update { set input.a = input.b }`, &h, inp)
			defer release_result(&h, &res)
			testing.expect_value(t, res.status, query.Status.Ok)
			if len(res.vals) > 0 {
				aval, _ := query.member(&h, res.vals[0], "a")
				defer query.release(&h, aval)
				av, _ := query.as_i64(aval)
				testing.expect_value(t, av, i64(2))
				// a's own comment remains, b's comment did not copy.
				cm, _ := query.fact_read(&h, aval, .Comment)
				defer query.release(&h, cm)
				testing.expect_value(t, query.type_of(cm), query.Type.Array)
				testing.expect_value(t, query.length_of(&h, cm), 1)
				c0, _ := query.element(&h, cm, 0)
				defer query.release(&h, c0)
				testing.expect_value(t, query.text_of(c0), "on a")
			}
		}
	}
	// Explicit with fact copies; copy_facts copies too.
	{
		prog2, errs2 := sq.compile(`update { set input.a = input.b with { @comment: 'explicit' } }`, {}, context.allocator)
		testing.expect_value(t, len(errs2), 0)
		if len(errs2) == 0 {
			defer sq.destroy_program(prog2)
			inp, ok := build_jsonc_input(&h, `{"a":1,"b":2}`)
			testing.expect(t, ok)
			if ok {
				defer query.release(&h, inp)
				res := run_eval_src(t, `update { set input.a = input.b with { @comment: 'explicit' } }`, &h, inp)
				defer release_result(&h, &res)
				testing.expect_value(t, res.status, query.Status.Ok)
				if len(res.vals) > 0 {
					aval, _ := query.member(&h, res.vals[0], "a")
					defer query.release(&h, aval)
					cm, _ := query.fact_read(&h, aval, .Comment)
					defer query.release(&h, cm)
					c0, _ := query.element(&h, cm, 0)
					defer query.release(&h, c0)
					testing.expect_value(t, query.text_of(c0), "explicit")
				}
			}
		}
	}
	// Unified [] rule clears comments; absent no-op; drop missing no-op.
	expect_update_jsonc(t, &h, `{/* c */ "a": 1}`, `update { set input.a.@comment = []; set input.nope = absent; drop input.missing }`, `{ "a": 1}`)
	// Root object merge is allowed.
	expect_update_jsonc(t, &h, `{"a":1}`, `update { merge input = { b: 2 } }`, `{"a":1,"b":2}`)
}


@(test)
update_same_anchor_order_copy_facts_and_root_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	expect_update_jsonc(t, &h, `{"tags":["a","b"]}`, `
update {
	insert 'x' before input.tags[1]
	insert 'y' before input.tags[1]
	insert 'p' after input.tags[0]
	insert 'q' after input.tags[0]
	append input.tags = 'A'
	append input.tags = 'B'
	prepend input.tags = 'P'
	prepend input.tags = 'Q'
}
`, `{"tags":["P","Q","a","p","q","x","y","b","A","B"]}`)
	// copy_facts is explicit, so b's comment copies to a.
	prog, errs := sq.compile(`update { set input.a = copy_facts(input.b, 2 with { @comment: 'on b' }) }`, {}, context.allocator)
	testing.expect_value(t, len(errs), 0)
	if len(errs) == 0 {
		defer sq.destroy_program(prog)
		inp, ok := build_jsonc_input(&h, `{/* on a */ "a": 1, /* on b */ "b": 2}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			res := run_eval_src(t, `update { set input.a = copy_facts(input.b, 2 with { @comment: 'on b' }) }`, &h, inp)
			defer release_result(&h, &res)
			testing.expect_value(t, res.status, query.Status.Ok)
			if len(res.vals) > 0 {
				aval, _ := query.member(&h, res.vals[0], "a")
				defer query.release(&h, aval)
				cm, _ := query.fact_read(&h, aval, .Comment)
				defer query.release(&h, cm)
				c0, _ := query.element(&h, cm, 0)
				defer query.release(&h, c0)
				testing.expect_value(t, query.text_of(c0), "on b")
			}
		}
	}
	// Root facts are allowed and preserved.
	inp2, ok2 := build_jsonc_input(&h, `{"a":1}`)
	testing.expect(t, ok2)
	if ok2 {
		defer query.release(&h, inp2)
		res2 := run_eval_src(t, `update { set input.@comment = 'doc' }`, &h, inp2)
		defer release_result(&h, &res2)
		testing.expect_value(t, res2.status, query.Status.Ok)
		if len(res2.vals) > 0 {
			cm, _ := query.fact_read(&h, res2.vals[0], .Comment)
			defer query.release(&h, cm)
			c0, _ := query.element(&h, cm, 0)
			defer query.release(&h, c0)
			testing.expect_value(t, query.text_of(c0), "doc")
		}
	}
}

@(test)
update_conflicts_and_budgets :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, ok := build_jsonc_input(&h, `{"a":{"x":1},"b":2,"tags":[1,2,3]}`)
	testing.expect(t, ok)
	if !ok { return }
	defer query.release(&h, inp)
	bad := [?]string{
		`update { set input.b = 1; set input.b = 2 }`,
		`update { set input.a = {}; set input.a.x = 1 }`,
		`update { rename input.b -> a }`,
		`update { drop input.tags[0]; insert 9 before input.tags[0] }`,
		`update { set input.b = 1; set input.b.@style = 'plain'; set input.b.@style = 'double' }`,
	}
	for src in bad {
		res := run_eval_src(t, src, &h, inp)
		testing.expectf(t, res.status == .Error, "expected conflict error for: %s", src)
		release_result(&h, &res)
		query.clear_error(&h)
	}
	// Step budget enforced during update collection/application.
	sb := query.step_budget_init(3, nil)
	res := run_eval_src(t, `update { set input.b = 1; set input.a.x = 2 }`, &h, inp, sq.Eval_Options{steps = &sb})
	testing.expect_value(t, res.status, query.Status.Error)
	testing.expect_value(t, res.err_kind, query.Error_Kind.Budget)
	release_result(&h, &res)
	query.clear_error(&h)
	// Tiny heap budget fails cleanly.
	h2: query.Heap
	query.heap_init(&h2, context.allocator, 256)
	res2 := run_eval_src(t, `update { set input.b = 1 }`, &h2, inp)
	testing.expect_value(t, res2.status, query.Status.Error)
	release_result(&h2, &res2)
	query.heap_destroy(&h2)
}

@(test)
check_findings_and_eval_objects :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	src := `{"name":"","services":[{"name":"api","replicas":0},{"name":"db","replicas":2}]}`
	inp, ok := build_jsonc_input(&h, src)
	testing.expect(t, ok)
	if !ok { return }
	defer query.release(&h, inp)
	check_src := `
check {
	assert input.name != '' else 'name is empty'
	warn on input.name: present(input.name)
	for s in input.services {
		assert s.replicas >= 1 else f"bad {s.name}"
		warn on s: s.replicas > 0
	}
}
`
	prog, errs := sq.compile(check_src, {}, context.allocator)
	if len(errs) > 0 {
		testing.expectf(t, false, "compile failed: %s", errs[0].message)
		sq.destroy_errors(errs, context.allocator)
		return
	}
	defer sq.destroy_program(prog)
	findings, st := sq.eval_check(prog, &h, sq.Eval_Options{input = inp, source_file = "x.json"}, context.allocator)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect_value(t, len(findings), 3)
	if len(findings) == 3 {
		testing.expect_value(t, findings[0].severity, sq.Check_Severity.Error)
		testing.expect_value(t, findings[0].message, "name is empty")
		testing.expect(t, findings[0].has_loc)
		testing.expect_value(t, findings[0].format, "jsonc")
		testing.expect_value(t, findings[0].file, "x.json")
		testing.expect_value(t, findings[1].severity, sq.Check_Severity.Error)
		testing.expect_value(t, findings[1].message, "bad api")
		testing.expect(t, findings[1].has_loc)
		testing.expect(t, findings[1].line >= 1)
		testing.expect_value(t, findings[2].severity, sq.Check_Severity.Warning)
	}
	sq.destroy_findings(findings, context.allocator)
	// Plain eval emits clean objects for findings.
	res := run_eval_src(t, check_src, &h, inp, sq.Eval_Options{source_file = "x.json"})
	defer release_result(&h, &res)
	testing.expect_value(t, res.status, query.Status.Ok)
	testing.expect_value(t, len(res.vals), 3)
	if len(res.vals) == 3 {
		sev, _ := query.member(&h, res.vals[0], "severity")
		defer query.release(&h, sev)
		msg, _ := query.member(&h, res.vals[0], "message")
		defer query.release(&h, msg)
		loc, _ := query.member(&h, res.vals[0], "loc")
		defer query.release(&h, loc)
		testing.expect_value(t, query.text_of(sev), "error")
		testing.expect_value(t, query.text_of(msg), "name is empty")
		testing.expect_value(t, query.type_of(loc), query.Type.Object)
		line, _ := query.member(&h, loc, "line")
		defer query.release(&h, line)
		testing.expect(t, query.is_number(line))
	}
	// Passing program emits no findings.
	pass_prog, perrs := sq.compile(`check { assert 1 + 1 == 2 }`, {}, context.allocator)
	testing.expect_value(t, len(perrs), 0)
	if len(perrs) == 0 {
		defer sq.destroy_program(pass_prog)
		f2, st2 := sq.eval_check(pass_prog, &h, sq.Eval_Options{input = inp}, context.allocator)
		testing.expect_value(t, st2, query.Status.Ok)
		testing.expect_value(t, len(f2), 0)
	}
}

@(test)
search_plain_strings_and_options :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Regex captures and match records.
	expect_seq(t, `for m in search('TODO: bob and TODO: alice', ~r/TODO:\s+(?<owner>\w+)/) { yield m.captures.owner }`, `null`, []string{`"bob"`, `"alice"`})
	expect_seq(t, `search('hello world', 'o', { overlap: true }).offset`, `null`, []string{`4`, `7`})
	expect_seq(t, `search('Hello hello', 'HELLO', { ignore_case: true }).offset`, `null`, []string{`0`, `6`})
	expect_seq(t, `search('prod-web', ~g/prod-*/).value`, `null`, []string{`"prod-web"`})
	expect_seq(t, `search('prod-web', ~g/dev-*/).value`, `null`, []string{})
	expect_one(t, `count(search('a1 b2 c3', ~r/[a-z][0-9]/, { max_matches: 2 }))`, `null`, `2`)
	expect_one(t, `text('hi')`, `null`, `"hi"`)
	expect_one(t, `text([1, 2])`, `null`, `"1\n2"`)
	expect_one(t, `present(raw(42))`, `null`, `false`)
	// Unknown option / wrong type errors.
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	res := run_eval_src(t, `[search('abc', 'a', { bogus: true })]`, &h, query.NULL)
	testing.expect_value(t, res.status, query.Status.Error)
	release_result(&h, &res)
	query.clear_error(&h)
	res = run_eval_src(t, `[search('abc', 'a', { overlap: 1 })]`, &h, query.NULL)
	testing.expect_value(t, res.status, query.Status.Error)
	release_result(&h, &res)
	query.clear_error(&h)
	// Step budget on a long search.
	big: [dynamic]u8
	defer delete(big)
	for _ in 0 ..< 2000 { append(&big, 'a') }
	sb := query.step_budget_init(5, nil)
	res = run_eval_src(t, `[search(raw(input), 'a', { overlap: true })]`, &h, query.NULL, sq.Eval_Options{steps = &sb, raw_source = string(big[:])})
	testing.expect_value(t, res.status, query.Status.Error)
	release_result(&h, &res)
	query.clear_error(&h)
}

@(test)
search_trees_source_structural_and_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, ok := build_jsonc_input(&h, `{"a":{"t":"TODO: bob"},"b":["see TODO: alice"],/* TODO: carol */"c":1}`)
	testing.expect(t, ok)
	if !ok { return }
	defer query.release(&h, inp)
	res := run_eval_src(t, `[for m in search(input, ~r/TODO:\s+(?<owner>\w+)/) { yield { o: m.captures.owner, p: m.path, has_node: present(m.node), has_loc: present(m.loc) } }]`, &h, inp)
	defer release_result(&h, &res)
	expect_json_values(t, &h, &res, []string{`[{"o":"bob","p":["a","t"],"has_node":true,"has_loc":true},{"o":"alice","p":["b",0],"has_node":true,"has_loc":true}]`})
	// Comments option surfaces comment matches.
	res2 := run_eval_src(t, `[for m in search(input, ~r/TODO:\s+(?<owner>\w+)/, { comments: true }) { yield m.captures.owner }]`, &h, inp)
	defer release_result(&h, &res2)
	expect_json_values(t, &h, &res2, []string{`["bob","alice","carol"]`})
	// Structural pattern tree search.
	pinp, pok := build_jsonc_input(&h, `{"services":[{"name":"web","env":"prod-web","image":"app:latest"},{"name":"db","env":"dev-db","image":"pg:1"}]}`)
	testing.expect(t, pok)
	if !pok { return }
	defer query.release(&h, pinp)
	res3 := run_eval_src(t, `[for m in search(input, ~p{ env: ~g/prod-*/, image: ~r/:latest$/ }) { yield { name: m.value.name, p: m.path, k: m.kind } }]`, &h, pinp)
	defer release_result(&h, &res3)
	expect_json_values(t, &h, &res3, []string{`[{"name":"web","p":["services",0],"k":"node"}]`})
	// Structural search captures named regex groups inside nested patterns.
	res_caps := run_eval_src(t, `[for m in search(input, ~p{ env: ~r/(?<prefix>prod)-\w+/ }) { yield m.captures.prefix }]`, &h, pinp)
	defer release_result(&h, &res_caps)
	expect_json_values(t, &h, &res_caps, []string{`["prod"]`})
	// Raw markdown-like source search with exact byte offsets and 1-based line/col.
	md := "## Intro\nbody\n## Deep\n"
	res4 := run_eval_src(t, `[for m in search(raw(input), ~r/^##\s+(?<heading>.+)$/m) { yield { h: m.captures.heading, off: m.offset, len: m.length, line: m.loc.line, col: m.loc.column } }]`, &h, query.NULL, sq.Eval_Options{raw_source = md})
	defer release_result(&h, &res4)
	expect_json_values(t, &h, &res4, []string{`[{"h":"Intro","off":0,"len":8,"line":1,"col":1},{"h":"Deep","off":14,"len":7,"line":3,"col":1}]`})
}

@(test)
embed_provider_plan_and_run_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	prov := sq.embed_provider()
	testing.expect(t, prov.compile != nil && prov.destroy != nil && prov.compose_plan != nil && prov.run != nil)
	// Compile a path query and compose a real narrowed plan.
	req := query.Embed_Compile_Request{src = `input.a.b`, allocator = context.allocator}
	cres, cerr := prov.compile(req)
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
	if cerr.kind != .None { return }
	defer prov.destroy(cres.handle, context.allocator)
	plan, pok := prov.compose_plan(cres.handle, query.whole_demand(false, .Identity), nil, context.allocator)
	testing.expect(t, pok)
	testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
	testing.expect_value(t, len(plan.main.paths), 1)
	if len(plan.main.paths) == 1 {
		testing.expect_value(t, len(plan.main.paths[0].steps), 2)
		n1, ok1 := plan.main.paths[0].steps[0].(tape.Name)
		n2, ok2 := plan.main.paths[0].steps[1].(tape.Name)
		testing.expect(t, ok1 && ok2 && string(n1) == "a" && string(n2) == "b")
	}
	query.destroy_plan(&plan)
	// Identity composition narrows by out_need.
	cres2, cerr2 := prov.compile(query.Embed_Compile_Request{src = `input`, allocator = context.allocator})
	testing.expect_value(t, cerr2.kind, query.Compile_Error_Kind.None)
	if cerr2.kind == .None {
		defer prov.destroy(cres2.handle, context.allocator)
		out_paths := [1]query.Demand_Path{{steps = []tape.Step{tape.Name("c")}, grain = .Whole}}
		out_need := query.Source_Demand{mode = .Partial, paths = out_paths[:], allocator = context.allocator}
		plan2, ok2 := prov.compose_plan(cres2.handle, out_need, nil, context.allocator)
		testing.expect(t, ok2)
		testing.expect_value(t, plan2.main.mode, query.Demand_Mode.Partial)
		testing.expect_value(t, len(plan2.main.paths), 1)
		if len(plan2.main.paths) == 1 {
			nm, nmok := plan2.main.paths[0].steps[0].(tape.Name)
			testing.expect(t, nmok && string(nm) == "c")
		}
		query.destroy_plan(&plan2)
	}
	// Compile error maps to query.Compile_Error.
	bad, berr := prov.compile(query.Embed_Compile_Request{src = `update { set input = 1 }`, allocator = context.allocator})
	testing.expect(t, berr.kind != query.Compile_Error_Kind.None)
	query.destroy_compile_error(&berr)
	_ = bad
	// Run and debit steps_remaining on both success and error.
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, iok := build_jsonc_input(&h, `{"xs":[1,2,3,4,5,6,7,8,9,10]}`)
	testing.expect(t, iok)
	if !iok { return }
	defer query.release(&h, inp)
	cres3, cerr3 := prov.compile(query.Embed_Compile_Request{src = `for x in input.xs { yield x }`, allocator = context.allocator})
	testing.expect_value(t, cerr3.kind, query.Compile_Error_Kind.None)
	if cerr3.kind == .None {
		defer prov.destroy(cres3.handle, context.allocator)
		Out_Ctx :: struct { h: ^query.Heap, count: int }
		out_cb :: proc(raw: rawptr, v: query.Value) -> bool {
			oc := (^Out_Ctx)(raw)
			oc.count += 1
			query.release(oc.h, v)
			return true
		}
		steps: u64 = 100000
		oc: Out_Ctx
		oc.h = &h
		run_req := query.Embed_Run_Request{
			handle = cres3.handle, h = &h, input = inp,
			steps_remaining = &steps,
		}
		end := prov.run(run_req, out_cb, &oc)
		testing.expect_value(t, end, query.Run_End.Done)
		testing.expect_value(t, oc.count, 10)
		testing.expect(t, steps < 100000)
		// Exhausted budget stops and still debits.
		steps2: u64 = 2
		oc2: Out_Ctx
		oc2.h = &h
		run_req2 := query.Embed_Run_Request{
			handle = cres3.handle, h = &h, input = inp,
			steps_remaining = &steps2,
		}
		end2 := prov.run(run_req2, out_cb, &oc2)
		testing.expect_value(t, end2, query.Run_End.Exceeded)
		testing.expect_value(t, steps2, u64(0))
		query.clear_error(&h)
	}
}

@(test)
regression_round3_update_check_search_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// Array drop + move + append remapping after deletion.
	expect_update_jsonc(t, &h, `{"a":[1,2,3,4]}`, `update { drop input.a[1]; move input.a[3] before input.a[0]; append input.a = 5 }`, `{"a":[4,1,3,5]}`)
	expect_update_jsonc(t, &h, `{"a":[1,2,3]}`, `update { drop input.a[0]; append input.a = 9 }`, `{"a":[2,3,9]}`)

	// check `for` with multiple rows.
	{
		inp, ok := build_jsonc_input(&h, `{"xs":[1,-1,-2]}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			prog, errs := sq.compile(`check { for x in input.xs { assert x > 0 else 'bad' } }`, {}, context.allocator)
			testing.expect_value(t, len(errs), 0)
			if len(errs) == 0 {
				defer sq.destroy_program(prog)
				findings, st := sq.eval_check(prog, &h, sq.Eval_Options{input = inp}, context.allocator)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expect_value(t, len(findings), 2)
				sq.destroy_findings(findings, context.allocator)
			} else {
				sq.destroy_errors(errs, context.allocator)
			}
		}
	}

	// copy_facts from a string with template_syntax=false onto a non-string must not error.
	expect_one(t, `copy_facts(1, input.s)`, `{"s":"hi"}`, `1`)

	// Invalid fractional array index in update.
	{
		inp, ok := build_jsonc_input(&h, `[10,20]`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			res := run_eval_src(t, `update { set input[1.5] = 9 }`, &h, inp)
			testing.expect_value(t, res.status, query.Status.Error)
			release_result(&h, &res)
			query.clear_error(&h)
		}
	}

	// Missing-path ancestor conflict and rename-vs-set destination collision.
	{
		bad_cases := [?]struct{ src, input: string }{
			{`update { set input.nope.a = 1; set input.nope = 2 }`, `{"a":1}`},
			{`update { set input.new = 1; rename input.old -> new }`, `{"old":1}`},
			{`update { move input.a[0] before input.a[1]; set input.a[0].x = 1 }`, `{"a":[{"x":1},{"x":2}]}`},
		}
		for bc in bad_cases {
			inp, ok := build_jsonc_input(&h, bc.input)
			testing.expect(t, ok)
			if ok {
				res := run_eval_src(t, bc.src, &h, inp)
				testing.expectf(t, res.status == .Error, "expected conflict for: %s", bc.src)
				release_result(&h, &res)
				query.clear_error(&h)
				query.release(&h, inp)
			}
		}
	}

	// Nested overlay children copy explicit facts recursively.
	{
		inp, ok := build_jsonc_input(&h, `{"a":0}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			src := `update { set input.a = ({ child: (42 with { @comment: 'inner' }) } with { @comment: 'root' }) }`
			res := run_eval_src(t, src, &h, inp)
			testing.expect_value(t, res.status, query.Status.Ok)
			if res.status == .Ok && len(res.vals) > 0 {
				aval, _ := query.member(&h, res.vals[0], "a")
				defer query.release(&h, aval)
				cm, _ := query.fact_read(&h, aval, .Comment)
				defer query.release(&h, cm)
				c0, _ := query.element(&h, cm, 0)
				defer query.release(&h, c0)
				testing.expect_value(t, query.text_of(c0), "root")
				child, _ := query.member(&h, aval, "child")
				defer query.release(&h, child)
				icm, _ := query.fact_read(&h, child, .Comment)
				defer query.release(&h, icm)
				ic0, _ := query.element(&h, icm, 0)
				defer query.release(&h, ic0)
				testing.expect_value(t, query.text_of(ic0), "inner")
			}
			release_result(&h, &res)
		}
	}

	// XML attributes in facts() and markup text projection.
	{
		doc, err := xml.build(transmute([]u8)string(`<r id="7" x="y"><name>stury</name></r>`))
		testing.expect_value(t, err, nil)
		if err == nil {
			val, vst := query.document_value(&h, doc, owned = true)
			if vst != .Ok {
				tape.destroy_document(&doc)
			} else {
				defer query.release(&h, val)
				res := run_eval_src(t, `[for f in facts(input.r) { where f.kind == 'attribute'; yield f.name }]`, &h, val)
				expect_json_values(t, &h, &res, []string{`["id","x"]`})
				release_result(&h, &res)
				res = run_eval_src(t, `text(input.r)`, &h, val)
				expect_json_values(t, &h, &res, []string{`"stury"`})
				release_result(&h, &res)
			}
		}
	}
}

@(test)
regression_batch4c_update_and_check :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// Canonical Fact_Key conflict detection across fact aliases (@comment vs @comment_head, @tag vs @tag_number).
	for src in ([2]string{
		`update { set input.a.@comment = 'x'; set input.a.@comment_head = 'y' }`,
		`update { set input.a.@tag = '!foo'; set input.a.@tag_number = 1 }`,
	}) {
		inp, ok := build_json_input(&h, `{"a":1}`)
		testing.expect(t, ok)
		if ok {
			res := run_eval_src(t, src, &h, inp)
			testing.expectf(t, res.status == .Error, "expected alias conflict error for: %s", src)
			release_result(&h, &res)
			query.clear_error(&h)
			query.release(&h, inp)
		}
	}

	// `let` inside `update { for ... }` delegates to `eval_let_clause`.
	{
		inp, ok := build_json_input(&h, `{"items":[{"n":2},{"n":5}]}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			res := run_eval_src(t, `update { for x in input.items { let v = x.n * 2; set x.n = v } }`, &h, inp)
			expect_json_values(t, &h, &res, []string{`{"items":[{"n":4},{"n":10}]}`})
			release_result(&h, &res)
		}
	}

	// `check { for ... }` honors `keep == false` from sink and stops scanning remaining rows.
	{
		Stop_After_One :: struct {
			h:     ^query.Heap,
			count: int,
		}
		stop_sink :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
			s := (^Stop_After_One)(raw)
			s.count += 1
			query.release(s.h, v)
			return false, .Ok
		}
		prog, errs := sq.compile(`check { for x in input { assert (10 / x) > 20 else 'bad' } }`, {}, context.allocator)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			// Second element is 0; if early stop failed, 10 / 0 would raise a runtime error.
			inp, ok := build_json_input(&h, `[1, 0]`)
			testing.expect(t, ok)
			if ok {
				defer query.release(&h, inp)
				st_ctx := Stop_After_One{h = &h}
				st := sq.eval(prog, &h, sq.Eval_Options{input = inp}, stop_sink, &st_ctx)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expect_value(t, st_ctx.count, 1)
			}
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}

	// `check_loc_length` uses `tape_node_end` / `close_end` to exclude trailing whitespace and commas.
	{
		prog, errs := sq.compile(`check { assert on input.a: false else 'here' }`, {}, context.allocator)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			inp, ok := build_json_input(&h, `{"a": [1, 2]   , "b": 3}`)
			testing.expect(t, ok)
			if ok {
				defer query.release(&h, inp)
				findings, st := sq.eval_check(prog, &h, sq.Eval_Options{input = inp}, context.allocator)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expect_value(t, len(findings), 1)
				if len(findings) == 1 {
					testing.expect(t, findings[0].has_loc)
					testing.expect_value(t, findings[0].offset, 6)
					testing.expect_value(t, findings[0].length, 6) // `[1, 2]`, excluding `   , `
				}
				sq.destroy_findings(findings, context.allocator)
			}
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}
}

@(test)
regression_batch5c_update_and_search_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// String-keyed index lvalues treat the terminal step as a member (drop).
	expect_update_jsonc(t, &h, `{"a":1,"b":2}`, `update { drop input["a"] }`, `{"b":2}`)
	expect_update_jsonc(t, &h, `{"a":1,"b":2}`, `let k = "a"; update { drop input[k] }`, `{"b":2}`)

	// Drop, insert, and move work on constructed (non-document-backed) objects and arrays.
	{
		obj, ost := query.make_object(&h, 2)
		testing.expect_value(t, ost, query.Status.Ok)
		_ = query.object_put_fresh(&h, &obj, query.text_borrowed("a"), query.int_value(1))
		_ = query.object_put_fresh(&h, &obj, query.text_borrowed("b"), query.int_value(2))
		defer query.release(&h, obj)
		res := run_eval_src(t, `update { drop input.a }`, &h, obj)
		expect_json_values(t, &h, &res, []string{`{"b":2}`})
		release_result(&h, &res)

		nested, nst := query.make_object(&h, 1)
		testing.expect_value(t, nst, query.Status.Ok)
		_ = query.object_put_fresh(&h, &nested, query.text_borrowed("nested"), query.retain(obj))
		defer query.release(&h, nested)
		res_nested := run_eval_src(t, `update { drop input.nested.a }`, &h, nested)
		expect_json_values(t, &h, &res_nested, []string{`{"nested":{"b":2}}`})
		release_result(&h, &res_nested)
	}
	{
		arr, ast := query.make_array(&h, 3)
		testing.expect_value(t, ast, query.Status.Ok)
		_ = query.append_owned(&h, &arr, query.int_value(1))
		_ = query.append_owned(&h, &arr, query.int_value(2))
		_ = query.append_owned(&h, &arr, query.int_value(3))
		defer query.release(&h, arr)

		res_drop := run_eval_src(t, `update { drop input[1] }`, &h, arr)
		expect_json_values(t, &h, &res_drop, []string{`[1,3]`})
		release_result(&h, &res_drop)

		res_ins := run_eval_src(t, `update { insert 99 before input[1] }`, &h, arr)
		expect_json_values(t, &h, &res_ins, []string{`[1,99,2,3]`})
		release_result(&h, &res_ins)

		res_move := run_eval_src(t, `update { move input[2] before input[0] }`, &h, arr)
		expect_json_values(t, &h, &res_move, []string{`[3,1,2]`})
		release_result(&h, &res_move)
	}

	// Multiple anchored inserts before/after several anchors build the sequence in linear pass order.
	expect_update_jsonc(
		t, &h,
		`{"a":[1,2,3]}`,
		`update { insert 10 before input.a[0]; insert 11 before input.a[0]; insert 20 after input.a[0]; insert 30 before input.a[2]; insert 40 after input.a[2] }`,
		`{"a":[10,11,1,20,2,30,3,40]}`,
	)

	// `search(..., {max_matches: ...})` stops only the inner search, not enclosing `for` or `check`.
	expect_one(t, `[for x in ["aaa", "bbb", "ccc"] { for m in search(x, ~r/[a-z]/, { max_matches: 1 }) { yield m.value } }]`, `null`, `["a","b","c"]`)
	expect_one(t, `[for x in ["aaa", "bbb"] { for m in search(x, "a", { max_matches: 0 }) { yield m.value } }]`, `null`, `[]`)
	expect_one(t, `[for x in ["aaa", "bbb"] { limit 1; for m in search(x, ~r/[a-z]/, { max_matches: 1 }) { yield m.value } }]`, `null`, `["a"]`)
	{
		prog, errs := sq.compile(`check { for x in ["aa", "bb"] { for m in search(x, ~r/[a-z]/, { max_matches: 1 }) { assert false else m.value } } }`, {}, context.allocator)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			findings, st := sq.eval_check(prog, &h, sq.Eval_Options{input = query.NULL}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(findings), 2)
			if len(findings) == 2 {
				testing.expect_value(t, findings[0].message, "a")
				testing.expect_value(t, findings[1].message, "b")
			}
			sq.destroy_findings(findings, context.allocator)
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}

	// `scope: "tree"` honors `ignore_case: true` for regex, glob, and string literal patterns.
	expect_one(t, `[for m in search({"a": "FOO", "b": "bar"}, ~r/foo/, { scope: "tree", ignore_case: true }) { yield m.value }]`, `null`, `["FOO"]`)
	expect_one(t, `[for m in search({"a": "FOO", "b": "bar"}, ~g/f*/, { scope: "tree", ignore_case: true }) { yield m.value }]`, `null`, `["FOO"]`)
	expect_one(t, `[for m in search({"a": "FOO", "b": "bar"}, "foo", { scope: "tree", ignore_case: true }) { yield m.value }]`, `null`, `["FOO"]`)
	expect_one(t, `[for m in search({"a": "FOO_123"}, ~r/(?<tag>foo)_\d+/, { scope: "tree", ignore_case: true }) { yield m.captures.tag }]`, `null`, `["FOO"]`)

	// `raw(...)` returns an owned string and does not match bare scalars via bit equality with `input`.
	{
		res_scalar := run_eval_src(t, `raw(42) ?? 'none'`, &h, query.int_value(42), sq.Eval_Options{raw_source = "42"})
		expect_json_values(t, &h, &res_scalar, []string{`"none"`})
		release_result(&h, &res_scalar)

		res_input := run_eval_src(t, `raw(input)`, &h, query.int_value(42), sq.Eval_Options{raw_source = "42"})
		expect_json_values(t, &h, &res_input, []string{`"42"`})
		release_result(&h, &res_input)

		doc_inp, dok := build_json_input(&h, `{"a":1}`)
		testing.expect(t, dok)
		if dok {
			res_doc := run_eval_src(t, `raw(input)`, &h, doc_inp)
			query.release(&h, doc_inp)
			expect_json_values(t, &h, &res_doc, []string{`"{\"a\":1}"`})
			release_result(&h, &res_doc)
		}
	}

	// Chained update over an `.Overlay` input retains the underlying doc after the input overlay is released.
	{
		doc_inp, dok := build_json_input(&h, `{"a":1,"b":2}`)
		testing.expect(t, dok)
		if dok {
			r1 := run_eval_src(t, `update { set input.a = 10 }`, &h, doc_inp)
			query.release(&h, doc_inp)
			testing.expect_value(t, r1.status, query.Status.Ok)
			testing.expect_value(t, len(r1.vals), 1)
			if len(r1.vals) == 1 {
				r2 := run_eval_src(t, `update { set input.b = 20 }`, &h, r1.vals[0])
				// Release the first overlay before reading the second overlay.
				release_result(&h, &r1)
				expect_json_values(t, &h, &r2, []string{`{"a":10,"b":20}`})
				release_result(&h, &r2)
			} else {
				release_result(&h, &r1)
			}
		}
	}
}

@(test)
update_option_b_object_insert_move_autovivify_and_xml_siblings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// Option B object insert (ident, string literal, dynamic [expr]) + multiple anchors.
	expect_update_jsonc(
		t, &h,
		`{"host":"db1","port":5432,"k":"dyn"}`,
		`update {
			insert replicas = 3 before input.host
			insert "x-new" = true after input.host
			insert [input.k] = 99 after input.port
		}`,
		`{"replicas":3,"host":"db1","x-new":true,"port":5432,"dyn":99,"k":"dyn"}`,
	)

	// Option B object move before/after.
	expect_update_jsonc(
		t, &h,
		`{"a":1,"b":2,"c":3}`,
		`update { move input.c before input.a }`,
		`{"c":3,"a":1,"b":2}`,
	)
	expect_update_jsonc(
		t, &h,
		`{"a":1,"b":2,"c":3}`,
		`update { move input.a after input.c }`,
		`{"b":2,"c":3,"a":1}`,
	)

	// Conflict checks for object insert & move.
	{
		inp, ok := build_jsonc_input(&h, `{"a":1,"b":2,"nested":{"x":1}}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			bad := [?]string{
				`update { insert a = 9 before input.b }`,                               // key already exists
				`update { insert x = 1 before input.a; insert x = 2 after input.b }`,   // duplicate insert key
				`update { insert x = 1 before input.a; rename input.b -> x }`,          // insert vs rename dest
				`update { insert x = 1 before input.a; set input.x = 2 }`,              // insert vs set dest
				`update { drop input.a; insert x = 1 before input.a }`,                 // dropped anchor
				`update { move input.a before input.a }`,                               // self move
				`update { move input.nested.x before input.a }`,                        // different parents
				`update { drop input.b; move input.a before input.b }`,                 // dropped ref
				`update { move input.a before input.b; insert x = 1 before input.a }`,  // move overlaps insert anchor
				// Autovivified append/prepend conflicts.
				`update { append input.tags = 'x'; insert tags = [1] after input.a }`,
				`update { prepend input.tags = 'x'; insert tags = [1] before input.a }`,
				`update { rename input.a -> tags; append input.tags = 'x' }`,
				`update { set input.tags = [1]; append input.tags = 'x' }`,
				`update { merge input.tags = { k: 1 }; append input.tags = 'x' }`,
				`update { drop input.nested; append input.nested.tags = 'x' }`,
				`update { set input.nested = {}; append input.nested.tags = 'x' }`,
				`update { merge input.nested = { y: 2 }; append input.nested.tags = 'x' }`,
				`let n = input.nested; update { set input.nested.tags = [1]; append n.tags = 'x' }`,
			}
			for src in bad {
				res := run_eval_src(t, src, &h, inp)
				testing.expectf(t, res.status == .Error, "expected conflict error for: %s", src)
				release_result(&h, &res)
				query.clear_error(&h)
			}
		}
	}

	// Autovivification on `append`, `prepend`, and `merge` when final member does not exist.
	expect_update_jsonc(
		t, &h,
		`{"a":1}`,
		`update { append input.tags = 'x'; append input.tags = 'y'; prepend input.tags = 'first'; merge input.meta = { env: 'prod' } }`,
		`{"a":1,"meta":{"env":"prod"},"tags":["first","x","y"]}`,
	)
	expect_update_jsonc(
		t, &h,
		`{"nested":{"x":1}}`,
		`let n = input.nested; update { append input.nested.tags = 'a'; append n.tags = 'b'; prepend n.tags = 'z' }`,
		`{"nested":{"x":1,"tags":["z","a","b"]}}`,
	)

	// Object insert before/after on a constructed non-Doc object (`query.make_object`) and an overlay-replaced object.
	{
		obj, ost := query.make_object(&h, 2)
		testing.expect_value(t, ost, query.Status.Ok)
		if ost == .Ok {
			defer query.release(&h, obj)
			_ = query.object_put_fresh(&h, &obj, query.text_borrowed("a"), query.int_value(1))
			_ = query.object_put_fresh(&h, &obj, query.text_borrowed("b"), query.int_value(2))
			r_ins := run_eval_src(t, `update { insert before_a = 0 before input.a; insert after_b = 3 after input.b }`, &h, obj)
			expect_json_values(t, &h, &r_ins, []string{`{"before_a":0,"a":1,"b":2,"after_b":3}`})
			release_result(&h, &r_ins)
		}

		// Chained update: first update replaces `input.sub` with a fresh object, second update inserts before/after its members.
		inp, ok := build_jsonc_input(&h, `{"sub":null}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			r1 := run_eval_src(t, `update { set input.sub = { host: 'db1', port: 5432 } }`, &h, inp)
			testing.expect_value(t, r1.status, query.Status.Ok)
			if r1.status == .Ok && len(r1.vals) == 1 {
				r2 := run_eval_src(t, `update { insert env = 'prod' before input.sub.host; insert tls = true after input.sub.port }`, &h, r1.vals[0])
				expect_json_values(t, &h, &r2, []string{`{"sub":{"env":"prod","host":"db1","port":5432,"tls":true}}`})
				release_result(&h, &r2)
			}
			release_result(&h, &r1)
		}
	}

	// Bug #1a: XML repeated siblings (`<book>`) — dropping one sibling leaves the others intact!
	{
		xml_src := `<catalog><book id="b1"><price>5.00</price></book><book id="b2"><price>6.00</price></book><book id="b3"><price>7.00</price></book></catalog>`
		xdoc, xerr := xml.build(transmute([]u8)xml_src)
		testing.expect_value(t, xerr, nil)
		if xerr == nil {
			xv, xst := query.document_value(&h, xdoc, owned = true)
			testing.expect_value(t, xst, query.Status.Ok)
			if xst == .Ok {
				defer query.release(&h, xv)

				// 1. `for b in input.catalog.book { where b.&id == "b2"; drop b }`
				r1 := run_eval_src(t, `update { for b in input.catalog.book { where b.&id == 'b2'; drop b } }`, &h, xv)
				testing.expect_value(t, r1.status, query.Status.Ok)
				if r1.status == .Ok && len(r1.vals) == 1 {
					ov, _, ok := query.overlay_handle(r1.vals[0])
					testing.expect(t, ok)
					if ok {
						cr, cerr := xml.commit(ov, .Xml, {}, context.allocator)
						testing.expect_value(t, cerr, nil)
						if cerr == nil {
							out := string(cr.bytes)
							testing.expectf(t, strings.contains(out, `id="b1"`) && !strings.contains(out, `id="b2"`) && strings.contains(out, `id="b3"`), "unexpected xml commit output: %s", out)
							edit.destroy_commit_result(&cr)
						}
					}
				}
				release_result(&h, &r1)

				// 2. `drop input.catalog.book[1]` and `set input.catalog.book[0].price = "10.00"`
				r2 := run_eval_src(t, `update { set input.catalog.book[0].price = '10.00'; drop input.catalog.book[1] }`, &h, xv)
				testing.expectf(t, r2.status == .Ok, "r2 failed: %v %q", r2.err_kind, query.text_of(h.err.a))
				if r2.status != .Ok { query.clear_error(&h) }
				if r2.status == .Ok && len(r2.vals) == 1 {
					ov, _, ok := query.overlay_handle(r2.vals[0])
					testing.expect(t, ok)
					if ok {
						cr, cerr := xml.commit(ov, .Xml, {}, context.allocator)
						testing.expect_value(t, cerr, nil)
						if cerr == nil {
							out := string(cr.bytes)
							testing.expectf(t, strings.contains(out, `<price>10.00</price>`) && !strings.contains(out, `id="b2"`) && strings.contains(out, `id="b3"`), "unexpected xml commit output: %s", out)
							edit.destroy_commit_result(&cr)
						}
					}
				}
				release_result(&h, &r2)
			} else {
				tape.destroy_document(&xdoc)
			}
		}
	}
}

@(test)
check_rich_shape_findings_and_raw_string_search :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. Rich shape failures in `eval_check` return structured findings (`path`, `has_loc`, `severity = .Error`) and `.Ok`.
	{
		q := `
shape Service { name: string, replicas: int }
shape Config { services: [Service] }
input: Config;
check {
	assert count(input.services) > 0
}
`
		prog, errs := sq.compile(q, {}, context.allocator)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			doc_src := "{\n  \"services\": [\n    {\"name\": \"api\", \"replicas\": \"bad\"},\n    {\"name\": 123, \"replicas\": 2}\n  ]\n}\n"
			inp, ok := build_jsonc_input(&h, doc_src)
			testing.expect(t, ok)
			if ok {
				defer query.release(&h, inp)
				findings, st := sq.eval_check(prog, &h, sq.Eval_Options{input = inp}, context.allocator)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expectf(t, len(findings) >= 2, "expected >= 2 schema findings, got %d", len(findings))
				found_rep := false
				found_name := false
				for f in findings {
					testing.expect_value(t, f.severity, sq.Check_Severity.Error)
					if f.path == "/services/0/replicas" {
						found_rep = true
						testing.expect(t, f.has_loc && f.line == 3)
					}
					if f.path == "/services/1/name" {
						found_name = true
						testing.expect(t, f.has_loc && f.line == 4)
					}
				}
				testing.expect(t, found_rep && found_name)
				sq.destroy_findings(findings, context.allocator)
			}
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}

	// 2. Bug #5: `search(raw(input), ...)` works when `raw_source == ""` and `input` is a `.String` (raw-input mode).
	{
		raw_str, rst := query.text_value(&h, "alpha foo\nbeta foo bar\n")
		testing.expect_value(t, rst, query.Status.Ok)
		defer query.release(&h, raw_str)
		res := run_eval_src(t, `[for m in search(raw(input), ~r/foo/) { yield [m.loc.line, m.loc.column, m.value] }]`, &h, raw_str)
		expect_json_values(t, &h, &res, []string{`[[1,7,"foo"],[2,6,"foo"]]`})
		release_result(&h, &res)
	}
}

@(test)
header_where_on_update_and_check_for_loops :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// `update`: basic header `where` on `for`.
	expect_update_jsonc(
		t, &h,
		`{"items":[{"id":1,"active":true,"v":0},{"id":2,"active":false,"v":0},{"id":3,"active":true,"v":5}]}`,
		`update { for b in input.items where b.active { set b.v = 1 } }`,
		`{"items":[{"id":1,"active":true,"v":1},{"id":2,"active":false,"v":0},{"id":3,"active":true,"v":1}]}`,
	)

	// `update`: header `where` combined with inner `let` and body `where`.
	expect_update_jsonc(
		t, &h,
		`{"items":[{"id":1,"active":true,"v":1},{"id":2,"active":true,"v":5},{"id":3,"active":false,"v":9}]}`,
		`update { for b in input.items where b.active { let next = b.v + 10; where next > 12; set b.v = next } }`,
		`{"items":[{"id":1,"active":true,"v":1},{"id":2,"active":true,"v":15},{"id":3,"active":false,"v":9}]}`,
	)

	// `check`: basic header `where` on `for`.
	{
		prog, errs := sq.compile(
			`check { for s in input.services where s.env == "prod" { assert s.replicas >= 2 else "too few" } }`,
			{}, context.allocator,
		)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			inp, ok := build_jsonc_input(&h, `{"services":[{"name":"dev-api","env":"dev","replicas":1},{"name":"prod-ok","env":"prod","replicas":3},{"name":"prod-low","env":"prod","replicas":1}]}`)
			testing.expect(t, ok)
			if ok {
				defer query.release(&h, inp)
				findings, st := sq.eval_check(prog, &h, sq.Eval_Options{input = inp}, context.allocator)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expect_value(t, len(findings), 1)
				if len(findings) == 1 {
					testing.expect_value(t, findings[0].severity, sq.Check_Severity.Error)
					testing.expect_value(t, findings[0].message, "too few")
				}
				sq.destroy_findings(findings, context.allocator)
			}
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}

	// `check`: header `where` combined with inner `let` and body `where`.
	{
		prog, errs := sq.compile(
			`check { for s in input.services where s.env == "prod" { let min_r = s.min ?? 2; where not (s.exempt ?? false); assert s.replicas >= min_r else f"{s.name} too few" } }`,
			{}, context.allocator,
		)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			inp, ok := build_jsonc_input(&h, `{"services":[{"name":"a","env":"dev","replicas":0},{"name":"b","env":"prod","replicas":1,"exempt":true},{"name":"c","env":"prod","replicas":2,"min":4},{"name":"d","env":"prod","replicas":3}]}`)
			testing.expect(t, ok)
			if ok {
				defer query.release(&h, inp)
				findings, st := sq.eval_check(prog, &h, sq.Eval_Options{input = inp}, context.allocator)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expect_value(t, len(findings), 1)
				if len(findings) == 1 {
					testing.expect_value(t, findings[0].message, "c too few")
				}
				sq.destroy_findings(findings, context.allocator)
			}
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}
}

@(test)
round2_update_sibling_set_insert_and_runtime_loc_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. Sibling `set` + `insert after/before` on the same anchor succeeds on objects and arrays.
	expect_update_jsonc(
		t, &h,
		`{"server":{"host":"a","port":8080}}`,
		`update { set input.server.port = 9090; insert tls = true after input.server.port }`,
		`{"server":{"host":"a","port":9090,"tls":true}}`,
	)
	expect_update_jsonc(
		t, &h,
		`{"server":{"host":"a","port":8080}}`,
		`update { set input.server.port = 9090; insert tls = true before input.server.port }`,
		`{"server":{"host":"a","tls":true,"port":9090}}`,
	)
	expect_update_jsonc(
		t, &h,
		`{"a":[10,20,30]}`,
		`update { set input.a[0] = 99; insert 42 after input.a[0] }`,
		`{"a":[99,42,20,30]}`,
	)

	// 2. Real conflicts (replaced container, dropped anchor, moved anchor) still fail with `line:col`.
	{
		inp, ok := build_jsonc_input(&h, `{"server":{"host":"a","port":8080}}`)
		testing.expect(t, ok)
		defer if ok { query.release(&h, inp) }
		cases := [?]struct {
			q:    string,
			want: string,
		}{
			{
				"update {\n  set input.server = { port: 9090 }\n  insert tls = true after input.server.port\n}",
				"3:3: edit conflicts with a replaced ancestor value",
			},
			{
				"update {\n  drop input.server.port\n  insert tls = true after input.server.port\n}",
				"3:3:",
			},
			{
				"update {\n  set input.server.port = 1\n  set input.server.port = 2\n}",
				"3:3: conflicting value edits on the same target",
			},
		}
		for tc in cases {
			res := run_eval_src(t, tc.q, &h, inp)
			msg := query.text_of(h.err.a) if h.err.kind == .Raised else h.err.detail
			testing.expectf(t, res.status != .Ok, "expected failure for %s", tc.q)
			testing.expectf(t, strings.contains(msg, tc.want), "expected %q in %q", tc.want, msg)
			release_result(&h, &res)
		}
	}

	// 3. Runtime arithmetic and builtin errors carry `line:col`.
	{
		r_div := run_eval_src(t, "\n1 / 0", &h, query.NULL)
		div_msg := query.text_of(h.err.a) if h.err.kind == .Raised else h.err.detail
		testing.expect(t, r_div.status != .Ok)
		testing.expectf(t, strings.contains(div_msg, "2:") && strings.contains(div_msg, "division by zero"), "got %q", div_msg)
		release_result(&h, &r_div)

		r_date := run_eval_src(t, `to_date("2026-02-30")`, &h, query.NULL)
		date_msg := query.text_of(h.err.a) if h.err.kind == .Raised else h.err.detail
		testing.expect(t, r_date.status != .Ok)
		testing.expectf(t, strings.contains(date_msg, "1:1:") && strings.contains(date_msg, "parse error"), "got %q", date_msg)
		release_result(&h, &r_date)
	}

	// 4. Source shape errors attribute findings to the source's filename, not the primary input file.
	{
		q := `shape Row { team: string, count: int }
source owners: [Row] = "owners.csv";
check { assert true }`
		prog, errs := sq.compile(q, {}, context.allocator)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			main_inp, ok1 := build_jsonc_input(&h, `{"ok":true}`)
			src_inp, ok2 := build_jsonc_input(&h, `[{"team":"core","count":"bad"}]`)
			testing.expect(t, ok1 && ok2)
			if ok1 && ok2 {
				defer query.release(&h, main_inp)
				defer query.release(&h, src_inp)
				srcs := make(map[string]query.Value, 1, context.allocator)
				defer delete(srcs)
				srcs["owners"] = src_inp
				sfiles := make(map[string]string, 1, context.allocator)
				defer delete(sfiles)
				sfiles["owners"] = "owners.csv"
				findings, st := sq.eval_check(prog, &h, sq.Eval_Options{
					input        = main_inp,
					sources      = srcs,
					source_files = sfiles,
					source_file  = "a.json",
				}, context.allocator)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expect_value(t, len(findings), 1)
				if len(findings) == 1 {
					testing.expect_value(t, findings[0].file, "owners.csv")
					testing.expect_value(t, findings[0].path, "/0/count")
				}
				sq.destroy_findings(findings, context.allocator)
			}
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}
}

@(test)
round2_implicit_check_and_update_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. Implicit check: shape-only program, unwrapped assert/warn/for, bare boolean expression.
	{
		prog, errs := sq.compile(`shape S { port: int } input: S;`, {implicit_mode = .Check}, context.allocator)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			bad, ok := build_jsonc_input(&h, `{"port":"nope"}`)
			testing.expect(t, ok)
			if ok {
				defer query.release(&h, bad)
				findings, st := sq.eval_check(prog, &h, sq.Eval_Options{input = bad}, context.allocator)
				defer sq.destroy_findings(findings, context.allocator)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expect_value(t, len(findings), 1)
				if len(findings) == 1 {
					testing.expect_value(t, findings[0].path, "/port")
				}
			}
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}
	{
		prog, errs := sq.compile(`input.port > 0`, {implicit_mode = .Check}, context.allocator)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			bad, ok := build_jsonc_input(&h, `{"port":0}`)
			testing.expect(t, ok)
			if ok {
				defer query.release(&h, bad)
				findings, st := sq.eval_check(prog, &h, sq.Eval_Options{input = bad}, context.allocator)
				defer sq.destroy_findings(findings, context.allocator)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expect_value(t, len(findings), 1)
				testing.expect_value(t, findings[0].severity, sq.Check_Severity.Error)
			}
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}

	// 2. Implicit update: unwrapped `set` + `insert` and `let` + `for ... where ... { drop ... }`.
	{
		prog, errs := sq.compile(`let v = 2; set input.a = v; insert b = 3 after input.a`, {implicit_mode = .Update}, context.allocator)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			inp, ok := build_jsonc_input(&h, `{"a":1,"c":4}`)
			testing.expect(t, ok)
			if ok {
				defer query.release(&h, inp)
				sink: Test_Sink
				res: Test_Result
				res.compile_ok = true
				res.status = sq.eval(prog, &h, sq.Eval_Options{input = inp}, test_sink, &sink)
				res.vals = sink.vals
				defer release_result(&h, &res)
				expect_json_values(t, &h, &res, []string{`{"a":2,"b":3,"c":4}`})
			}
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}
}

@(test)
search_regex_fragment_composition_and_typed_captures :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. Real-world access-log parsing with composed typed fragments via search(raw(input), clf).
	{
		logs :=
			"10.0.0.1 GET /health 200 128 0.4ms ok=true\n" +
			"10.0.0.2 POST /checkout 502 4096 12.5ms ok=false\n" +
			"10.0.0.3 GET /orders 500 512 3.25ms ok=FALSE\n" +
			"10.0.0.4 DELETE /cache 204 0 0.1ms ok=TRUE\n"
		q := `
			let ip     = ~r/\d{1,3}(?:\.\d{1,3}){3}/;
			let verb   = ~r/GET|POST|PUT|DELETE/;
			let path   = ~r/\/[^\s]*/;
			let uint   = ~r/\d+/;
			let flt    = ~r/\d+(?:\.\d+)?/;
			let flag   = ~r/true|false/i;
			let clf    = ~r/^%{ip:client} %{verb:method} %{path:url} %{uint:status:int} %{uint:bytes:int} %{flt:ms:float}ms ok=%{flag:ok:bool}$/m;
			[for m in search(raw(input), clf) {
				where m.captures.status >= 500 and not m.captures.ok
				yield {
					client: m.captures.client,
					method: m.captures.method,
					url:    m.captures.url,
					status: m.captures.status,
					kb:     m.captures.bytes / 512,
					us:     m.captures.ms * 1000,
					ok:     m.captures.ok,
					line:   m.loc.line,
				}
			}]
		`
		res := run_eval_src(t, q, &h, query.NULL, sq.Eval_Options{raw_source = logs})
		defer release_result(&h, &res)
		expect_json_values(t, &h, &res, []string{
			`[{"client":"10.0.0.2","method":"POST","url":"/checkout","status":502,"kb":8,"us":12500,"ok":false,"line":2},{"client":"10.0.0.3","method":"GET","url":"/orders","status":500,"kb":1,"us":3250,"ok":false,"line":3}]`,
		})
	}

	// 2. search() skips matches whose typed capture fails coercion.
	expect_one(t, `
		let word = ~r/\w+/;
		[for m in search('a 10 b 20 99999999999999999999999 30', ~r/%{word:n:int}/) {
			yield m.captures.n + 1
		}]
	`, `null`, `[11,21,31]`)

	// 3. Optional typed capture in search(): matched -> int, unmatched -> null.
	expect_one(t, `
		let word = ~r/[a-z]+/;
		let uint = ~r/\d+/;
		[for m in search('a:80 b c:443', ~r/%{word:host}(?::%{uint:port:int})?/) {
			yield m.captures
		}]
	`, `null`, `[{"host":"a","port":80},{"host":"b","port":null},{"host":"c","port":443}]`)

	// 4. Structural pattern search with composed typed regex inside ~p{...}.
	expect_one(t, `
		let uint = ~r/\d+/;
		let word = ~r/\w+/;
		[for m in search(input, ~p{ line: ~r/^%{uint:code:int} %{word:msg}$/ }) {
			yield { code: m.captures.code, msg: m.captures.msg }
		}]
	`, `[{"line":"502 bad"},{"line":"abc bad"},{"line":"200 ok"}]`, `[{"code":502,"msg":"bad"},{"code":200,"msg":"ok"}]`)

	// 5. search() with ignore_case: true recompiles expanded pattern and preserves capture types (both text & tree scope).
	expect_one(t, `
		let tag = ~r/err/;
		let uint = ~r/\d+/;
		let pat = ~r/%{tag:kind}:%{uint:code:int}/;
		[
			[for m in search('ERR:500 err:503', pat, { ignore_case: true }) { yield [m.captures.kind, m.captures.code] }],
			[for m in search({"a": "ERR:502"}, pat, { scope: "tree", ignore_case: true }) { yield [m.captures.kind, m.captures.code] }],
		]
	`, `null`, `[[["ERR",500],["err",503]],[["ERR",502]]]`)
}

@(test)
update_merge_rejects_non_object_target :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	inp, ok := build_jsonc_input(&h, `{"name":"demo","port":8080,"tags":[1,2],"flag":true,"nil":null,"meta":{"env":"dev"}}`)
	testing.expect(t, ok)
	if !ok { return }
	defer query.release(&h, inp)

	for bad in ([]string{
		"update {\n  merge input.name = { a: 1 }\n}",
		"update {\n  merge input.port = { a: 1 }\n}",
		"update {\n  merge input.tags = { a: 1 }\n}",
		"update {\n  merge input.flag = { a: 1 }\n}",
		"update {\n  merge input.nil = { a: 1 }\n}",
	}) {
		res := run_eval_src(t, bad, &h, inp)
		testing.expectf(t, res.status == .Error, "expected merge error for: %s", bad)
		e := query.take_error(&h)
		msg := query.text_of(e.a) if (e.kind == .Raised && query.type_of(e.a) == .String) else e.detail
		testing.expectf(t, strings.contains(msg, "2:3:") && strings.contains(msg, "merge target must be an object"), "bad msg=%q for %s", msg, bad)
		query.destroy_error(&h, &e)
		release_result(&h, &res)
	}

	// Root array merge is also rejected.
	arr_inp, arr_ok := build_jsonc_input(&h, `[1,2]`)
	testing.expect(t, arr_ok)
	if arr_ok {
		defer query.release(&h, arr_inp)
		res := run_eval_src(t, `update { merge input = { a: 1 } }`, &h, arr_inp)
		testing.expect_value(t, res.status, query.Status.Error)
		e := query.take_error(&h)
		msg := query.text_of(e.a) if (e.kind == .Raised && query.type_of(e.a) == .String) else e.detail
		testing.expect(t, strings.contains(msg, "merge target must be an object"), msg)
		query.destroy_error(&h, &e)
		release_result(&h, &res)
	}

	// Merging into an existing object and autovivifying a missing key both continue to succeed.
	expect_update_jsonc(t, &h, `{"name":"demo","meta":{"env":"dev"}}`, `update { merge input.meta = { tier: 'core' }; merge input.extra = { a: 1 } }`, `{"name":"demo","meta":{"env":"dev","tier":"core"},"extra":{"a":1}}`)
}

@(test)
search_text_scope_exact_source_offsets :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	check_loc :: proc(t: ^testing.T, h: ^query.Heap, src, q, want: string) {
		doc, derr := json.build(transmute([]u8)src, .Json, {})
		testing.expectf(t, derr == nil, "json.build failed for %q: %v", src, derr)
		if derr != nil { return }
		inp, vst := query.document_value(h, doc, owned = true)
		testing.expect_value(t, vst, query.Status.Ok)
		if vst != .Ok {
			tape.destroy_document(&doc)
			return
		}
		defer query.release(h, inp)
		res := run_eval_src(t, q, h, inp)
		expect_json_values(t, h, &res, []string{want})
		release_result(h, &res)
	}

	// Escaped newline inside single-line JSON string maps back to exact source line 1, col 13, offset 12.
	check_loc(
		t,
		&h,
		`{"a": "x\ny TODO"}`,
		`[for m in search(input, ~r/TODO/) { yield { off: m.loc.offset, line: m.loc.line, col: m.loc.column } }]`,
		`[{"off":12,"line":1,"col":13}]`,
	)
	// Same when searching the string leaf directly (`search(input.a, ...)`).
	check_loc(
		t,
		&h,
		`{"a": "x\ny TODO"}`,
		`[for m in search(input.a, ~r/TODO/) { yield { off: m.loc.offset, line: m.loc.line, col: m.loc.column } }]`,
		`[{"off":12,"line":1,"col":13}]`,
	)
	// Escaped quotes `\"` map accurately.
	check_loc(
		t,
		&h,
		`{"a": "hi \"TODO\""}`,
		`[for m in search(input, ~r/TODO/) { yield { off: m.loc.offset, line: m.loc.line, col: m.loc.column } }]`,
		`[{"off":12,"line":1,"col":13}]`,
	)
	// Unicode escape `\u00e9` (2 UTF-8 bytes decoded, 6 raw bytes) maps accurately.
	check_loc(
		t,
		&h,
		`{"a": "\u00e9 TODO"}`,
		`[for m in search(input, ~r/TODO/) { yield { off: m.loc.offset, line: m.loc.line, col: m.loc.column } }]`,
		`[{"off":14,"line":1,"col":15}]`,
	)
	// UTF-16 surrogate pair `\uD83D\uDE00` (4 UTF-8 bytes decoded, 12 raw bytes) maps accurately.
	check_loc(
		t,
		&h,
		`{"a": "\uD83D\uDE00 TODO"}`,
		`[for m in search(input, ~r/TODO/) { yield { off: m.loc.offset, line: m.loc.line, col: m.loc.column } }]`,
		`[{"off":20,"line":1,"col":21}]`,
	)
	// Multiple matches in one escaped string advance incrementally and accurately.
	check_loc(
		t,
		&h,
		`{"a": "x\ny TODO and \"TODO\""}`,
		`[for m in search(input, ~r/TODO/) { yield { off: m.loc.offset, line: m.loc.line, col: m.loc.column } }]`,
		`[{"off":12,"line":1,"col":13},{"off":23,"line":1,"col":24}]`,
	)
	// Multi-line JSON document preserves line and column of escaped string.
	check_loc(
		t,
		&h,
		"{\n  \"a\": \"x\\ny TODO\"\n}",
		`[for m in search(input, ~r/TODO/) { yield { off: m.loc.offset, line: m.loc.line, col: m.loc.column } }]`,
		`[{"off":15,"line":2,"col":14}]`,
	)
	// Non-escaped ASCII and raw UTF-8 strings map accurately (past opening quote).
	check_loc(
		t,
		&h,
		`{"a": "hello TODO"}`,
		`[for m in search(input, ~r/TODO/) { yield { off: m.loc.offset, line: m.loc.line, col: m.loc.column } }]`,
		`[{"off":13,"line":1,"col":14}]`,
	)
	check_loc(
		t,
		&h,
		`{"a": "é TODO"}`,
		`[for m in search(input, ~r/TODO/) { yield { off: m.loc.offset, line: m.loc.line, col: m.loc.column } }]`,
		`[{"off":10,"line":1,"col":10}]`,
	)
}

@(test)
update_container_plan_fact_validation_and_small_fast_path :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// Combined object structural plan: set + rename + drop + move + anchored inserts in one object.
	expect_update_jsonc(
		t, &h,
		`{"a":1,"b":2,"c":3,"d":4,"e":5}`,
		`update {
			set input.a = 10
			rename input.b -> b2
			drop input.c
			move input.e before input.d
			insert pre = 0 before input.a
			insert mid = 25 after input.b
		}`,
		`{"pre":0,"a":10,"b2":2,"mid":25,"e":5,"d":4}`,
	)

	// Multiple XML repeated-sibling drops in one update block leave surviving sibling intact.
	{
		xml_src := `<catalog><book id="b1"><price>5</price></book><book id="b2"><price>6</price></book><book id="b3"><price>7</price></book></catalog>`
		xdoc, xerr := xml.build(transmute([]u8)xml_src)
		testing.expect_value(t, xerr, nil)
		if xerr == nil {
			xv, xst := query.document_value(&h, xdoc, owned = true)
			testing.expect_value(t, xst, query.Status.Ok)
			if xst == .Ok {
				defer query.release(&h, xv)
				r := run_eval_src(t, `update { drop input.catalog.book[0]; drop input.catalog.book[2] }`, &h, xv)
				testing.expect_value(t, r.status, query.Status.Ok)
				if r.status == .Ok && len(r.vals) == 1 {
					ov, _, ok := query.overlay_handle(r.vals[0])
					testing.expect(t, ok)
					if ok {
						cr, cerr := xml.commit(ov, .Xml, {}, context.allocator)
						testing.expect_value(t, cerr, nil)
						if cerr == nil {
							out := string(cr.bytes)
							testing.expectf(t, !strings.contains(out, `id="b1"`) && strings.contains(out, `id="b2"`) && !strings.contains(out, `id="b3"`), "unexpected xml: %s", out)
							edit.destroy_commit_result(&cr)
						}
					}
				}
				release_result(&h, &r)
			} else {
				tape.destroy_document(&xdoc)
			}
		}
	}

	// Non-doc nested array: deeper child edit resolves before parent array drop shifts indices.
	{
		inner0, _ := query.make_array(&h, 1); _ = query.append_owned(&h, &inner0, query.int_value(1))
		inner1, _ := query.make_array(&h, 1); _ = query.append_owned(&h, &inner1, query.int_value(2))
		outer, _ := query.make_array(&h, 2)
		_ = query.append_owned(&h, &outer, inner0)
		_ = query.append_owned(&h, &outer, inner1)
		defer query.release(&h, outer)
		res := run_eval_src(t, `update { drop input[0]; append input[1] = 99 }`, &h, outer)
		expect_json_values(t, &h, &res, []string{`[[2,99]]`})
		release_result(&h, &res)
	}

	// Small-intent (M <= 4) fast-path conflicts and fact type validation.
	{
		inp, ok := build_jsonc_input(&h, `{"a":{"x":1},"n":42}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			bad := [?]string{
				`update { merge input.a = { y: 2 }; set input.a.@comment = 'c' }`,
				`update { merge input.a = { y: 2 }; set input.a.x = 9 }`,
				`let sub = input.a; update { set input.a = {}; set sub.new_key = 1 }`,
				`update { set input.n.@comment = 42 }`,
				`update { set input.n.@comment = [1, 2] }`,
				`update { set input.n.&id = 42 }`,
				`update { set input.n.@template_syntax = true }`,
				`update { set input.n.@tag_number = 'abc' }`,
			}
			for src in bad {
				res := run_eval_src(t, src, &h, inp)
				testing.expectf(t, res.status == .Error, "expected error for: %s", src)
				release_result(&h, &res)
				query.clear_error(&h)
			}
		}
	}

	// `merge` rejects non-object RHS values with a located error.
	{
		inp, ok := build_jsonc_input(&h, `{"a":1,"spec":{"k":1}}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			bad_merge := [?]string{
				`update { merge input = 5 }`,
				`update { merge input.spec = "x" }`,
				`update { merge input.missing = [1, 2] }`,
				`update { merge input = null }`,
			}
			for src in bad_merge {
				res := run_eval_src(t, src, &h, inp)
				testing.expectf(t, res.status == .Error, "expected error for: %s", src)
				msg := query.error_summary(&h.err, "")
				testing.expectf(t, strings.contains(msg, "1:") && strings.contains(msg, "merge value must be an object"), "unexpected merge error for %s: %s", src, msg)
				release_result(&h, &res)
				query.clear_error(&h)
			}
		}
	}
}

@(test)
update_commented_jsonc_set_and_sibling_insert :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	cfg := "{\n  // the port the server listens on\n  \"port\": 8080,\n  \"hosts\": [\"a\", \"b\"]\n}\n"

	// 1. `set` + `insert after` and `insert before` on a commented JSONC key preserve comment,
	//    indentation, sibling formatting, and trailing newline byte-identically without `--reflow`.
	expect_update_jsonc(
		t, &h, cfg,
		`update { set input.port = 9090; insert tls = true after input.port }`,
		"{\n  // the port the server listens on\n  \"port\": 9090,\n  \"tls\": true,\n  \"hosts\": [\"a\", \"b\"]\n}\n",
	)
	expect_update_jsonc(
		t, &h, cfg,
		`update { set input.port = 9090; insert tls = true before input.port }`,
		"{\n  \"tls\": true,\n  // the port the server listens on\n  \"port\": 9090,\n  \"hosts\": [\"a\", \"b\"]\n}\n",
	)

	// 2. Explicit `@comment` edit or drop combined with `set` + `insert before/after`.
	expect_update_jsonc(
		t, &h, cfg,
		`update { set input.port = 9090; set input.port.@comment = "listen port"; insert tls = true before input.port }`,
		"{\n  \"tls\": true,\n  // listen port\n  \"port\": 9090,\n  \"hosts\": [\"a\", \"b\"]\n}\n",
	)
	expect_update_jsonc(
		t, &h, cfg,
		`update { drop input.port.@comment; insert tls = true before input.port }`,
		"{\n  \"tls\": true,\n  \"port\": 8080,\n  \"hosts\": [\"a\", \"b\"]\n}\n",
	)

	// 3. Commented second member with `set` + `insert after` first member / `insert before` second member.
	cfg2 := "{\n  \"port\": 8080,\n  // list of hosts\n  \"hosts\": [\"a\", \"b\"]\n}\n"
	expect_update_jsonc(
		t, &h, cfg2,
		`update { set input.hosts = ["x"]; insert tls = true after input.port }`,
		"{\n  \"port\": 8080,\n  \"tls\": true,\n  // list of hosts\n  \"hosts\": [\n    \"x\"\n  ]\n}\n",
	)
	expect_update_jsonc(
		t, &h, cfg2,
		`update { set input.hosts.@comment = "new hosts"; insert tls = true before input.hosts }`,
		"{\n  \"port\": 8080,\n  \"tls\": true,\n  // new hosts\n  \"hosts\": [\"a\", \"b\"]\n}\n",
	)

	// 4. Plain `set` preserves original block/no-space comment spelling byte-identically on commit
	//    while `query.fact_read` on the uncommitted overlay still reads the preserved comment.
	expect_update_jsonc(
		t, &h, "{ /* the port */ \"port\": 8080 }\n",
		`update { set input.port = 9090 }`,
		"{ /* the port */ \"port\": 9090 }\n",
	)
	expect_update_jsonc(
		t, &h, "{\n  //no space\n  \"port\": 8080\n}\n",
		`update { set input.port = 9090 }`,
		"{\n  //no space\n  \"port\": 9090\n}\n",
	)
	inp, ok := build_jsonc_input(&h, cfg)
	testing.expect(t, ok)
	if ok {
		defer query.release(&h, inp)
		res := run_eval_src(t, `update { set input.port = 9090; insert tls = true after input.port }`, &h, inp)
		defer release_result(&h, &res)
		testing.expect_value(t, res.status, query.Status.Ok)
		if len(res.vals) > 0 {
			pval, _ := query.member(&h, res.vals[0], "port")
			defer query.release(&h, pval)
			cm, _ := query.fact_read(&h, pval, .Comment)
			defer query.release(&h, cm)
			testing.expect_value(t, query.length_of(&h, cm), 1)
			c0, _ := query.element(&h, cm, 0)
			defer query.release(&h, c0)
			testing.expect_value(t, query.text_of(c0), "the port the server listens on")
		}
	}
	// G108-F01..F07 & G113-F01/F03 regressions.
	{
		sdoc, _ := build_jsonc_input(&h, `{"x":1}`); defer query.release(&h, sdoc)
		inp2, _ := build_jsonc_input(&h, `{"a":1,"old":1,"items":[{}]}`); defer query.release(&h, inp2)
		cases := [?]string{
			`update { set sources.extra.x = 1 }`,
			`update { set inputs[0].a = 1 }`,
			`update { set input.items[-4] = 1 }`,
			`update { drop input.a; set input.a.missing = 1 }`,
			`update { set input.new.a = 1; rename input.old -> new }`,
			`update { set input.new.a = 1; append input.new = 1 }`,
			`update { for it in input.items { set it.q = 1 }; set input.items[0].q = 2 }`,
			`[search("ab", ~peg{ %skip := ' '; a <- 'a' }, { rule: '%skip' })]`,
		}
		srcs := make(map[string]query.Value, 1, context.allocator); defer delete(srcs); srcs["extra"] = sdoc
		for src in cases { r := run_eval_src(t, src, &h, inp2, sq.Eval_Options{sources = srcs}); testing.expectf(t, r.status == .Error, "expected error: %s", src); release_result(&h, &r); query.clear_error(&h) }
		r := run_eval_src(t, `[search("ab", ~r/a/)]`, &h, inp2); testing.expect(t, r.status == .Ok && len(r.vals) == 1 && !query.has_member(&h, query.items_of(r.vals[0])[0], "path")); release_result(&h, &r)
	}
}
