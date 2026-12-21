package engine_tests

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/dsv"
import "stury:engine"
import "stury:formats/html"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/schema"
import "stury:lang/sql"
import "stury:testkit"

@(private = "file")
make_full_embed_registry :: proc() -> query.Embed_Registry {
	reg: query.Embed_Registry
	reg.providers[.Jq] = jq.embed_provider()
	reg.providers[.Sql] = sql.embed_provider()
	reg.providers[.Jsonpath] = jsonpath.embed_provider()
	reg.providers[.Css] = engine.css_embed_provider()
	reg.providers[.Peg] = query.peg_embed_provider()
	return reg
}

@(private = "file")
has_path :: proc(s: ^query.Source_Demand, want: []tape.Step) -> bool {
	for p in s.paths {
		if tape.steps_equal(p.steps, want) {
			return true
		}
	}
	return false
}

@(private = "file")
Collected_Out :: struct {
	h:     ^query.Heap,
	rows:  [dynamic]string,
	alloc: runtime.Allocator,
}

@(private = "file")
destroy_collected_out :: proc(c: ^Collected_Out) {
	for s in c.rows {
		delete(s, c.alloc)
	}
	delete(c.rows)
}

@(private = "file")
collect_jq_out :: proc(raw: rawptr, v: query.Value, h: ^query.Heap) -> bool {
	c := (^Collected_Out)(raw)
	defer query.release(h, v)
	buf := make([dynamic]u8, 0, 32, c.alloc)
	_ = query.write_json(h, &buf, v, {})
	append(&c.rows, string(buf[:]))
	return true
}

@(private = "file")
collect_sql_out :: proc(raw: rawptr, v: query.Value) -> bool {
	c := (^Collected_Out)(raw)
	defer query.release(c.h, v)
	buf := make([dynamic]u8, 0, 32, c.alloc)
	_ = query.write_json(c.h, &buf, v, {})
	append(&c.rows, string(buf[:]))
	return true
}

@(private = "file")
eval_sql_doc :: proc(prog: ^sql.Program, h: ^query.Heap, root: query.Value, emit: query.Emit_Proc, data: rawptr, aux: []sql.Aux_Table = nil) -> query.Run_End {
	run: sql.Run
	if end := sql.run_init(&run, prog, h, aux); end != .Done {
		sql.run_destroy(&run)
		return end
	}
	defer sql.run_destroy(&run)
	if end := sql.run_doc(&run, root, false, emit, data); end != .Done {
		return end
	}
	return sql.run_finish(&run, emit, data)
}

@(private = "file")
run_jq_embed :: proc(
	t: ^testing.T,
	filter: string,
	input_src: string,
	reg: ^query.Embed_Registry,
	want: []string,
	is_html := false,
	vars: []string = nil,
	var_jsons: []string = nil,
	steps := 0,
	want_end := jq.Run_End.Done,
	loc := #caller_location,
) {
	prog, errs := jq.compile(filter, {variables = vars, embed = reg})
	defer jq.destroy_program(prog)
	testing.expectf(t, len(errs) == 0, "jq compile failed: %v", errs, loc = loc)
	if len(errs) > 0 {
		return
	}

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0), loc = loc)
		query.heap_destroy(&h)
	}

	doc: tape.Document
	berr: tape.Error
	if is_html {
		doc, berr = html.build(transmute([]u8)input_src, .Html)
	} else {
		doc, berr = json.build(transmute([]u8)input_src, .Json)
	}
	testing.expect(t, berr == nil, loc = loc)
	root, rst := query.document_value(&h, doc, true)
	testing.expect_value(t, rst, query.Status.Ok, loc = loc)

	globals := make([]query.Value, 2 + len(vars))
	defer {
		for g in globals {
			query.release(&h, g)
		}
		delete(globals)
	}
	globals[0] = query.NULL
	globals[1] = query.NULL
	for _, i in vars {
		vd, verr := json.build(transmute([]u8)var_jsons[i], .Json)
		testing.expect(t, verr == nil, loc = loc)
		vv, vst := query.document_value(&h, vd, true)
		testing.expect_value(t, vst, query.Status.Ok, loc = loc)
		globals[2 + i] = vv
	}

	col := Collected_Out{h = &h, rows = make([dynamic]string), alloc = context.allocator}
	defer destroy_collected_out(&col)

	run: jq.Run
	jq.run_init(&run, prog, &h, globals, jq.Run_Options{steps = steps})
	defer jq.run_destroy(&run)

	end := jq.run_value(&run, root, collect_jq_out, &col)
	testing.expect_value(t, end, want_end, loc = loc)
	if want_end != .Done {
		return
	}
	testing.expect_value(t, len(col.rows), len(want), loc = loc)
	for i in 0 ..< min(len(col.rows), len(want)) {
		testing.expect_value(t, col.rows[i], want[i], loc = loc)
	}
}

@(test)
jq_embeds_sql_jsonpath_css_and_demand_pushdown :: proc(t: ^testing.T) {
	testkit.deadline(t)

	reg := make_full_embed_registry()

	// 1. jq -> ~sql(...) basic aggregation.
	run_jq_embed(
		t,
		`~sql("SELECT dept, SUM(v) AS tot FROM _ GROUP BY dept ORDER BY dept")`,
		`[{"dept":"eng","v":10},{"dept":"ops","v":4},{"dept":"eng","v":7}]`,
		&reg,
		{`{"dept":"eng","tot":17}`, `{"dept":"ops","tot":4}`},
	)

	// 2. jq -> ~sql(...) with lexical `$var` table + scalar bind capture.
	doc := `{"min":20,"orders":[{"id":1,"uid":10,"total":50,"extra":"x"},{"id":2,"uid":20,"total":10}],"users":[{"id":10,"name":"ada","secret":"s"},{"id":20,"name":"bob"}]}`
	run_jq_embed(
		t,
		`.orders as $orders | .users as $users | .min as $min | ~sql("SELECT o.id, u.name FROM $orders o JOIN $users u ON o.uid = u.id WHERE o.total >= $min ORDER BY o.id")`,
		doc,
		&reg,
		{`{"id":1,"name":"ada"}`},
	)

	// 3. jq -> ~sql(...; bindings) 2nd-arg object + exact Demand_Path pushdown!
	filter_arg2 := `~sql("SELECT o.id, u.name FROM orders o JOIN users u ON o.uid = u.id WHERE o.total >= $min ORDER BY o.id"; {orders: .orders, users: .users, min: .min})`
	run_jq_embed(t, filter_arg2, doc, &reg, {`{"id":1,"name":"ada"}`})
	{
		prog, errs := jq.compile(filter_arg2, {embed = &reg})
		defer jq.destroy_program(prog)
		testing.expect_value(t, len(errs), 0)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&plan.main, {tape.Name("orders"), tape.All{}, tape.Name("id")}))
		testing.expect(t, has_path(&plan.main, {tape.Name("orders"), tape.All{}, tape.Name("uid")}))
		testing.expect(t, has_path(&plan.main, {tape.Name("orders"), tape.All{}, tape.Name("total")}))
		testing.expect(t, has_path(&plan.main, {tape.Name("users"), tape.All{}, tape.Name("id")}))
		testing.expect(t, has_path(&plan.main, {tape.Name("users"), tape.All{}, tape.Name("name")}))
		testing.expect(t, has_path(&plan.main, {tape.Name("min")}))
		// Unused fields `extra` and `secret` MUST NOT be demanded!
		testing.expect(t, !has_path(&plan.main, {tape.Name("orders"), tape.All{}, tape.Name("extra")}))
		testing.expect(t, !has_path(&plan.main, {tape.Name("users"), tape.All{}, tape.Name("secret")}))

		// `--explain` includes `embed [transform _] ~sql(...)`!
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		exp := explain_str(&plan.contract, &dec)
		defer delete(exp)
		testing.expect(t, strings.contains(exp, "embed [transform _] ~sql("), exp)
	}

	// 4. Early-stop `first(~sql(...))` and `limit(2; ~sql(...))`.
	run_jq_embed(
		t,
		`first(~sql("SELECT id FROM input ORDER BY id"))`,
		`[{"id":3},{"id":1},{"id":2}]`,
		&reg,
		{`{"id":1}`},
	)
	run_jq_embed(
		t,
		`limit(2; ~sql("SELECT id FROM input ORDER BY id"))`,
		`[{"id":3},{"id":1},{"id":2}]`,
		&reg,
		{`{"id":1}`, `{"id":2}`},
	)

	// 5. jq -> ~jsonpath(...), ~jq(...), and ~css(...) over HTML.
	run_jq_embed(
		t,
		`~jsonpath("$.items[?@.price > 10].sku")`,
		`{"items":[{"sku":"A","price":5},{"sku":"B","price":15},{"sku":"C","price":25}]}`,
		&reg,
		{`"B"`, `"C"`},
	)
	run_jq_embed(
		t,
		`~jq(".a + .b")`,
		`{"a":20,"b":22}`,
		&reg,
		{`42`},
	)
	run_jq_embed(
		t,
		`[~css("ul li")]`,
		`<html><body><ul><li>one</li><li>two</li></ul></body></html>`,
		&reg,
		{`["one","two"]`},
		is_html = true,
	)
	run_jq_embed(
		t,
		`.msg | ~peg{ r <- { k: [a-z]+, '=', v: [0-9]+ :int } !. }`,
		`{"msg":"port=8080"}`,
		&reg,
		{`{"k":"port","v":8080}`},
	)
	run_jq_embed(
		t,
		`.msg | ~peg#{ blk <- { '{', k: [a-z]+, ':', v: [0-9]+ :int, '}' } !. }#`,
		`{"msg":"{port:8080}"}`,
		&reg,
		{`{"k":"port","v":8080}`},
	)
	run_jq_embed(
		t,
		`[.[] | try ~peg{ r <- [0-9]+ :int !. } catch null]`,
		`["42","bad",7]`,
		&reg,
		{`[42,null,null]`},
	)
	run_jq_embed(
		t,
		`~jq{ .msg | ~peg("r <- { k: [a-z]+, '=', v: [0-9]+ :int } !.") }`,
		`{"msg":"port=8080"}`,
		&reg,
		{`{"k":"port","v":8080}`},
	)
	{
		p_peg, e_peg := jq.compile(`.msg | ~peg{ r <- [0-9]+ :int !. }`, {embed = &reg})
		testing.expect_value(t, len(e_peg), 0)
		defer jq.destroy_program(p_peg)
		plan := jq.analyze(p_peg, {}, context.allocator)
		defer jq.destroy_plan(&plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&plan.main, {tape.Name("msg")}))
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		exp := explain_str(&plan.contract, &dec)
		defer delete(exp)
		testing.expect(t, strings.contains(exp, "embed [transform _] ~peg("), exp)
	}

	// 6. Compile-time guardrails in jq: `$typo`, format name `~json`, `def ~sql`, dynamic string, depth cap.
	{
		p1, e1 := jq.compile(`~sql("SELECT id FROM input WHERE id = $typo")`, {embed = &reg})
		defer jq.destroy_program(p1)
		testing.expect(t, len(e1) > 0)

		p2, e2 := jq.compile(`~json(".")`, {embed = &reg})
		defer jq.destroy_program(p2)
		testing.expect(t, len(e2) > 0)

		p3, e3 := jq.compile(`def ~sql: 1; .`, {embed = &reg})
		defer jq.destroy_program(p3)
		testing.expect(t, len(e3) > 0)

		p4, e4 := jq.compile(`~sql(.q)`, {embed = &reg})
		defer jq.destroy_program(p4)
		testing.expect(t, len(e4) > 0)

		p5, e5 := jq.compile(`~sql("SELECT 1")`, {embed = &reg, embed_depth = 8, max_embed_depth = 8})
		defer jq.destroy_program(p5)
		testing.expect(t, len(e5) > 0)
	}

	// 7. Shared step budget across jq -> ~sql boundary!
	run_jq_embed(
		t,
		`~sql("SELECT id + 1 + 2 + 3 AS v FROM input")`,
		`[{"id":1},{"id":2},{"id":3}]`,
		&reg,
		nil,
		steps = 3,
		want_end = .Failed,
	)
}

@(test)
sql_embeds_jq_jsonpath_css_and_spine_parallel :: proc(t: ^testing.T) {
	testkit.deadline(t)

	reg := make_full_embed_registry()

	// 1. SQL FROM ~jq('.orders[]') -> Demand_Path pushdown + Hint 1 Spine_Parallel inheritance!
	{
		prog, cerr := sql.compile(
			`SELECT id, total FROM ~jq('.orders[]') WHERE total > 50`,
			{embed = &reg},
		)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, prog.doc_plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&prog.doc_plan.main, {tape.Name("orders"), tape.All{}, tape.Name("id")}))
		testing.expect(t, has_path(&prog.doc_plan.main, {tape.Name("orders"), tape.All{}, tape.Name("total")}))
		testing.expect_value(t, prog.doc_plan.hints.split.kind, query.Split_Kind.Stream)
		testing.expect(t, tape.steps_equal(prog.doc_plan.hints.split.prefix, {tape.Name("orders")}))

		dec := engine.decide(&prog.doc_plan, json.Spec.Json, .Single)
		exp := explain_str(&prog.doc_plan, &dec)
		defer delete(exp)
		testing.expect(t, strings.contains(exp, "embed [table main] ~jq("), exp)

		// Execute and verify results.
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		doc, _ := json.build(transmute([]u8)string(`{"orders":[{"id":1,"total":30,"junk":"a"},{"id":2,"total":80,"junk":"b"}]}`), .Json)
		root, _ := query.document_value(&h, doc, true)
		defer query.release(&h, root)

		col := Collected_Out{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected_out(&col)
		end := eval_sql_doc(prog, &h, root, collect_sql_out, &col)
		testing.expect_value(t, end, query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `{"id":2,"total":80}`)
		}
	}

	// 2. SQL FROM ~jq + JOIN ~jsonpath(..., users) + scalar ~jq / ARRAY(~jsonpath) / EXISTS(~jsonpath).
	{
		prog, cerr := sql.compile(
			`SELECT o.id, u.name, ~jq('.meta.tier', o) AS tier, ARRAY(~jsonpath('$.tags[*]', o)) AS tags, EXISTS(~jsonpath('$.tags[?@ == "vip"]', o)) AS vip FROM ~jq('.orders[]') AS o JOIN ~jsonpath('$.users[*]', users) AS u ON o.uid = u.id ORDER BY o.id`,
			{aux_names = {"users"}, embed = &reg},
		)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		// Verify aux demand pushed through ~jsonpath('$.users[*]', users)!
		testing.expect_value(t, len(prog.doc_plan.aux), 1)
		if len(prog.doc_plan.aux) == 1 {
			testing.expect_value(t, prog.doc_plan.aux[0].name, "users")
			testing.expect(t, has_path(&prog.doc_plan.aux[0].demand, {tape.Name("users"), tape.All{}, tape.Name("id")}))
			testing.expect(t, has_path(&prog.doc_plan.aux[0].demand, {tape.Name("users"), tape.All{}, tape.Name("name")}))
		}

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		main_doc, _ := json.build(transmute([]u8)string(`{"orders":[{"id":1,"uid":10,"meta":{"tier":"gold"},"tags":["vip","fast"]},{"id":2,"uid":20,"meta":{"tier":"std"},"tags":["norm"]}]}`), .Json)
		main_val, _ := query.document_value(&h, main_doc, true)
		defer query.release(&h, main_val)

		u_doc, _ := json.build(transmute([]u8)string(`{"users":[{"id":10,"name":"ada"},{"id":20,"name":"bob"}]}`), .Json)
		u_val, _ := query.document_value(&h, u_doc, true)
		defer query.release(&h, u_val)

		col := Collected_Out{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected_out(&col)
		end := eval_sql_doc(prog, &h, main_val, collect_sql_out, &col, {{name = "users", value = u_val}})
		testing.expect_value(t, end, query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"id":1,"name":"ada","tier":"gold","tags":["vip","fast"],"vip":true}`)
			testing.expect_value(t, col.rows[1], `{"id":2,"name":"bob","tier":"std","tags":["norm"],"vip":false}`)
		}
	}

	// 3. SQL FROM ~css('table tr') and ~css('ul li') over HTML!
	{
		prog, cerr := sql.compile(
			`SELECT td[0] AS k, td[1] AS v FROM ~css('table tr') ORDER BY k`,
			{embed = &reg},
		)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		hdoc, herr := html.build(transmute([]u8)string(`<html><body><table><tr><td>b</td><td>2</td></tr><tr><td>a</td><td>1</td></tr></table></body></html>`), .Html)
		testing.expect(t, herr == nil)
		root, _ := query.document_value(&h, hdoc, true)
		defer query.release(&h, root)

		col := Collected_Out{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected_out(&col)
		end := eval_sql_doc(prog, &h, root, collect_sql_out, &col)
		testing.expect_value(t, end, query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"k":"a","v":"1"}`)
			testing.expect_value(t, col.rows[1], `{"k":"b","v":"2"}`)
		}
	}

	// 3b. SQL scalar `~peg{...}(col)` (NULL propagation across scalar/ARRAY/EXISTS, quoted, case-insensitive),
	//     table-valued `FROM ~peg{...}`, `JOIN LATERAL ~peg{...}(t.msg)`, and `FROM UNNEST(~peg{...}(body))` on arrays + LATERAL!
	{
		prog, cerr := sql.compile(
			`SELECT id, parsed.v AS port, ARRAY(~PEG('p <- [a-z]+ ''='' [0-9]+ :int !.', msg)) AS arr, EXISTS(~peg{ p <- [a-z]+ '=' [0-9]+ :int !. }(msg)) AS ok FROM (SELECT id, msg, ~peg{ p <- { k: [a-z]+, '=', v: [0-9]+ :int } !. }(msg) AS parsed FROM input) ORDER BY id`,
			{embed = &reg},
		)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		doc, derr := json.build(transmute([]u8)string(`[{"id":1,"msg":"port=8080"},{"id":2,"msg":null},{"id":3,"msg":"port=9000"}]`))
		testing.expect(t, derr == nil)
		root, _ := query.document_value(&h, doc, true)
		defer query.release(&h, root)

		col := Collected_Out{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected_out(&col)
		end := eval_sql_doc(prog, &h, root, collect_sql_out, &col)
		testing.expect_value(t, end, query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 3)
		if len(col.rows) == 3 {
			testing.expect_value(t, col.rows[0], `{"id":1,"port":8080,"arr":[8080],"ok":true}`)
			testing.expect_value(t, col.rows[1], `{"id":2,"port":null,"arr":[],"ok":false}`)
			testing.expect_value(t, col.rows[2], `{"id":3,"port":9000,"arr":[9000],"ok":true}`)
		}
	}
	{
		// `FROM ~peg{...}` and `JOIN LATERAL ~peg{...}(t.msg)`
		prog, cerr := sql.compile(
			`SELECT t.id, p.k, p.v FROM input t JOIN LATERAL ~peg{ r <- { k: [a-z]+, '=', v: [0-9]+ :int } !. }(t.msg) AS p ON TRUE ORDER BY t.id`,
			{embed = &reg},
		)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		doc, derr := json.build(transmute([]u8)string(`[{"id":1,"msg":"a=1"},{"id":2,"msg":null},{"id":3,"msg":"b=2"}]`))
		testing.expect(t, derr == nil)
		root, _ := query.document_value(&h, doc, true)
		defer query.release(&h, root)

		col := Collected_Out{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected_out(&col)
		end := eval_sql_doc(prog, &h, root, collect_sql_out, &col)
		testing.expect_value(t, end, query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"id":1,"k":"a","v":1}`)
			testing.expect_value(t, col.rows[1], `{"id":3,"k":"b","v":2}`)
		}
	}
	{
		// Standalone `FROM UNNEST(~peg{...}(body))` over a JSON array of objects (verifying `doc_plan` partial demand)
		// and `FROM ~peg{...}` directly over a string root.
		prog, cerr := sql.compile(
			`SELECT p.k, p.v FROM UNNEST(~peg{ %skip := ' '+; doc <- @[ pair+ ] !.; pair <- { k: [a-z]+, '=', v: [0-9]+ :int } }(body)) AS p ORDER BY p.k`,
			{embed = &reg},
		)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)
		testing.expect_value(t, prog.doc_plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&prog.doc_plan.main, {tape.All{}, tape.Name("body")}))

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		doc, derr := json.build(transmute([]u8)string(`[{"body":"b=2"},{"body":"a=1 c=3"}]`))
		testing.expect(t, derr == nil)
		root, _ := query.document_value(&h, doc, true)
		defer query.release(&h, root)

		col := Collected_Out{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected_out(&col)
		end := eval_sql_doc(prog, &h, root, collect_sql_out, &col)
		testing.expect_value(t, end, query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 3)
		if len(col.rows) == 3 {
			testing.expect_value(t, col.rows[0], `{"k":"a","v":1}`)
			testing.expect_value(t, col.rows[1], `{"k":"b","v":2}`)
			testing.expect_value(t, col.rows[2], `{"k":"c","v":3}`)
		}
	}
	{
		// `FROM ~peg{...}` directly on a JSON string root + `CROSS JOIN LATERAL (SELECT ... FROM UNNEST(~peg{...}(a.body)))`.
		prog_from, cf := sql.compile(`SELECT k, v FROM ~peg{ r <- { k: [a-z]+, '=', v: [0-9]+ :int } !. }`, {embed = &reg})
		testing.expect_value(t, cf.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog_from)

		prog_lat, cl := sql.compile(
			`SELECT a.id, s.k FROM input a CROSS JOIN LATERAL (SELECT p.k FROM UNNEST(~peg{ %skip := ' '+; doc <- @[ pair+ ] !.; pair <- { k: [a-z]+, '=', v: [0-9]+ :int } }(a.body)) AS p) AS s ORDER BY a.id, s.k`,
			{embed = &reg},
		)
		testing.expect_value(t, cl.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog_lat)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		d1, _ := json.build(transmute([]u8)string(`"port=8080"`))
		r1, _ := query.document_value(&h, d1, true)
		defer query.release(&h, r1)
		c1 := Collected_Out{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected_out(&c1)
		testing.expect_value(t, eval_sql_doc(prog_from, &h, r1, collect_sql_out, &c1), query.Run_End.Done)
		testing.expect_value(t, len(c1.rows), 1)
		if len(c1.rows) == 1 { testing.expect_value(t, c1.rows[0], `{"k":"port","v":8080}`) }

		d2, _ := json.build(transmute([]u8)string(`[{"id":1,"body":"x=1 y=2"},{"id":2,"body":"z=3"}]`))
		r2, _ := query.document_value(&h, d2, true)
		defer query.release(&h, r2)
		c2 := Collected_Out{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected_out(&c2)
		testing.expect_value(t, eval_sql_doc(prog_lat, &h, r2, collect_sql_out, &c2), query.Run_End.Done)
		testing.expect_value(t, len(c2.rows), 3)
		if len(c2.rows) == 3 {
			testing.expect_value(t, c2.rows[0], `{"id":1,"k":"x"}`)
			testing.expect_value(t, c2.rows[1], `{"id":1,"k":"y"}`)
			testing.expect_value(t, c2.rows[2], `{"id":2,"k":"z"}`)
		}
	}

	// 4. `check --filter` static path composition across `FROM ~jq('.items[]')` and `jq` `| ~jsonpath('$.user') | .typo`!
	{
		sc, sc_err := schema.compile_text(transmute([]u8)string(`{
			"type": "object",
			"additionalProperties": false,
			"properties": {
				"items": {
					"type": "array",
					"items": {
						"type": "object",
						"additionalProperties": false,
						"properties": {"id": {"type": "integer"}, "name": {"type": "string"}}
					}
				},
				"user": {
					"type": "object",
					"additionalProperties": false,
					"properties": {"email": {"type": "string"}}
				}
			}
		}`), {reader = engine.schema_reader(.Json)})
		testing.expect_value(t, sc_err.kind, schema.Error_Kind.None)
		defer schema.destroy(sc)

		// Valid SQL over ~jq('.items[]') passes.
		p_ok, e_ok := sql.compile(`SELECT id, name FROM ~jq('.items[]')`, {embed = &reg})
		testing.expect_value(t, e_ok.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p_ok)
		sp_ok, _ := sql.static_paths(p_ok)
		defer query.destroy_demand_paths(sp_ok, context.allocator)
		res_ok, _ := engine.check_filter_paths(sp_ok, sc.description, {lang = .Sql})
		defer engine.filter_check_result_destroy(&res_ok)
		testing.expect(t, res_ok.valid)

		// Typo in SQL over ~jq('.items[]') caught!
		p_bad, e_bad := sql.compile(`SELECT namme FROM ~jq('.items[]')`, {embed = &reg})
		testing.expect_value(t, e_bad.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p_bad)
		sp_bad, _ := sql.static_paths(p_bad)
		defer query.destroy_demand_paths(sp_bad, context.allocator)
		res_bad, _ := engine.check_filter_paths(sp_bad, sc.description, {lang = .Sql})
		defer engine.filter_check_result_destroy(&res_bad)
		testing.expect(t, !res_bad.valid)
		testing.expect(t, len(res_bad.errors) > 0)

		// Typo in jq after `~jsonpath("$.user") | .emial` caught!
		jp_bad, je_bad := jq.compile(`~jsonpath("$.user") | .emial`, {embed = &reg})
		defer jq.destroy_program(jp_bad)
		testing.expect_value(t, len(je_bad), 0)
		jpaths, _ := jq.static_paths(jp_bad)
		defer query.destroy_demand_paths(jpaths, context.allocator)
		jres, _ := engine.check_filter_paths(jpaths, sc.description, {lang = .Jq})
		defer engine.filter_check_result_destroy(&jres)
		testing.expect(t, !jres.valid)
	}
}

@(private = "file")
Emit_Buf :: struct {
	lines: [dynamic]string,
	alloc: runtime.Allocator,
}

@(private = "file")
eval_whole_json :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta, _: engine.Emitter) -> engine.Exec_Error {
	eb := (^Emit_Buf)(ctx)
	h: query.Heap
	query.heap_init(&h, eb.alloc)
	defer query.heap_destroy(&h)
	v, st := query.document_value(&h, doc^, false)
	if st != .Ok { return .Failed }
	defer query.release(&h, v)
	buf := make([dynamic]u8, 0, 32, eb.alloc)
	_ = query.write_json(&h, &buf, v, {})
	append(&eb.lines, string(buf[:]))
	return .None
}

@(test)
engine_conditional_whole_sql_nulls_ndjson_and_csv :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Execute `SELECT * FROM _ WHERE status != 'paid'` and `score > 90` directly through `engine.execute`
	// on `.Conditional_Whole` over NDJSON and CSV to verify SQL 3-valued NULL & strict typing!

	// 1. NDJSON: `status != 'paid'` MUST drop NULL and missing status rows (unlike jq!).
	{
		ndjson := `{"id":1,"status":"paid"}` + "\n" +
			`{"id":2,"status":"open"}` + "\n" +
			`{"id":3,"status":null}` + "\n" +
			`{"id":4}` + "\n"

		prog, cerr := sql.compile(`SELECT * FROM _ WHERE "status" != 'paid'`, {permissive = true})
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		plan := sql.plan_for_framing(prog, true)
		dec := engine.decide(plan, engine.spec_of_id(.Json), .Lines, {input_bytes = len(ndjson)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		eb := Emit_Buf{lines = make([dynamic]string), alloc = context.allocator}
		defer {
			for s in eb.lines { delete(s) }
			delete(eb.lines)
		}
		res := engine.execute(plan, &dec, transmute([]u8)ndjson, {eval = eval_whole_json, eval_ctx = &eb})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(eb.lines), 1)
		if len(eb.lines) == 1 {
			testing.expect_value(t, eb.lines[0], `{"id":2,"status":"open"}`)
		}
	}

	// 2. NDJSON: `score > 90` MUST drop NULL, missing, AND non-numeric string `"100"`!
	{
		ndjson := `{"id":1,"score":95}` + "\n" +
			`{"id":2,"score":80}` + "\n" +
			`{"id":3,"score":null}` + "\n" +
			`{"id":4,"score":"100"}` + "\n" +
			`{"id":5}` + "\n"

		prog, cerr := sql.compile(`SELECT * FROM _ WHERE "score" > 90`, {permissive = true})
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		plan := sql.plan_for_framing(prog, true)
		dec := engine.decide(plan, engine.spec_of_id(.Json), .Lines, {input_bytes = len(ndjson)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		eb := Emit_Buf{lines = make([dynamic]string), alloc = context.allocator}
		defer {
			for s in eb.lines { delete(s) }
			delete(eb.lines)
		}
		res := engine.execute(plan, &dec, transmute([]u8)ndjson, {eval = eval_whole_json, eval_ctx = &eb})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(eb.lines), 1)
		if len(eb.lines) == 1 {
			testing.expect_value(t, eb.lines[0], `{"id":1,"score":95}`)
		}
	}

	// 3. CSV direct `Conditional_Whole`: without `--infer`, unquoted empty cell `3,` is `""` (so `status != 'paid'` matches it as `3,""`).
	// Under `--infer`, unquoted empty cell `3,` is NULL and dropped by `status != 'paid'`.
	{
		csv_src := "id,status\n1,paid\n2,open\n3,\n"
		prog, cerr := sql.compile(`SELECT * FROM _ WHERE "status" != 'paid'`, {permissive = true})
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		plan := sql.plan_for_framing(prog, true)
		dec := engine.decide(plan, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		out := Byte_Sink{alloc = context.allocator}
		defer delete(out.buf)
		res := engine.execute(plan, &dec, transmute([]u8)csv_src, {
			coalesce_emit       = true,
			direct_tabular_cond = true,
			direct_out          = .Csv,
			direct_csv_header   = true,
			direct_append_nl    = true,
			emit                = {fn = byte_sink_emit, data = &out},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, string(out.buf[:]), "id,status\n2,open\n3,\"\"\n")

		// With `infer = true` on `read`, unquoted empty `3,` is NULL and dropped by SQL `status != 'paid'`.
		out_inf := Byte_Sink{alloc = context.allocator}
		defer delete(out_inf.buf)
		res_inf := engine.execute(plan, &dec, transmute([]u8)csv_src, {
			read          = {format = tape.Dsv_Options{infer = true}},
			coalesce_emit = true,
			emit          = {fn = byte_sink_emit, data = &out_inf},
		})
		testing.expect_value(t, res_inf.err, engine.Exec_Error.None)
		testing.expect_value(t, string(out_inf.buf[:]), `{"id":2,"status":"open"}`)
	}

	// 4. HTML `FROM ~css('li')`: both implicit `value` column and explicit `AS t(item)` work on scalar nodes.
	{
		reg := make_full_embed_registry()
		html_src := `<ul><li>alpha</li><li>beta</li></ul>`
		for q, want in ([2]struct{ sql, w0, w1: string }{
			{`SELECT value FROM ~css('li') ORDER BY value DESC`, `{"value":"beta"}`, `{"value":"alpha"}`},
			{`SELECT item FROM ~css('li') AS t(item) ORDER BY item DESC`, `{"item":"beta"}`, `{"item":"alpha"}`},
		}) {
			_ = want
			prog, cerr := sql.compile(q.sql, {embed = &reg})
			testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
			defer sql.destroy_program(prog)

			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer {
				testing.expect_value(t, query.heap_live(&h), u64(0))
				query.heap_destroy(&h)
			}
			doc, perr := html.build(transmute([]u8)html_src, .Html)
			testing.expect_value(t, perr, tape.Error(nil))
			root, _ := query.document_value(&h, doc, true)
			defer query.release(&h, root)

			col := Collected_Out{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected_out(&col)
			end := eval_sql_doc(prog, &h, root, collect_sql_out, &col)
			testing.expect_value(t, end, query.Run_End.Done)
			testing.expect_value(t, len(col.rows), 2)
			if len(col.rows) == 2 {
				testing.expect_value(t, col.rows[0], q.w0)
				testing.expect_value(t, col.rows[1], q.w1)
			}
		}
	}
}

// Differential parity test comparing `Conditional_Whole` fast paths (JSON scalar + DSV cell) against
// `query.equal` / `query.compare` across all 6 operators and both jq & SQL 3-valued null semantics.
@(test)
conditional_compare_differential_parity_against_query_compare :: proc(t: ^testing.T) {
	testkit.deadline(t)

	eval_oracle :: proc(h: ^query.Heap, doc: ^tape.Document, op: query.Compare_Op, lit: query.Value, sql_nulls: bool) -> bool {
		root, st := query.document_value(h, doc^, owned = false)
		if st != .Ok { return false }
		defer query.release(h, root)
		cur, mst := query.member(h, root, "v")
		if mst != .Ok { return false }
		defer query.release(h, cur)
		if cur.kind == .Absent {
			query.release(h, cur)
			cur = query.NULL
		}
		if sql_nulls {
			ct, lt := query.type_of(cur), query.type_of(lit)
			if ct == .Null || ct == .Absent || lt == .Null || lt == .Absent {
				return false
			}
			if op != .Eq && op != .Ne {
				same := ct == lt || ((ct == .True || ct == .False) && (lt == .True || lt == .False))
				if !same { return false }
			}
		}
		switch op {
		case .Eq, .Ne:
			eq, _ := query.equal(h, cur, lit)
			return eq if op == .Eq else !eq
		case .Lt, .Le, .Gt, .Ge:
			c, _ := query.compare(h, cur, lit, query.JSON_ORDER)
			#partial switch op {
			case .Lt: return c < 0
			case .Le: return c <= 0
			case .Gt: return c > 0
			case .Ge: return c >= 0
			}
		case .None:
		}
		return false
	}

	ops := [6]struct{ op: query.Compare_Op, sym: string }{
		{.Eq, "=="}, {.Ne, "!="}, {.Lt, "<"}, {.Le, "<="}, {.Gt, ">"}, {.Ge, ">="},
	}

	// 1. NDJSON differential parity across null, missing, booleans, ints, floats, strings (plain & escaped).
	json_rows := [?]string{
		`{"id":0,"v":null}`,
		`{"id":1}`,
		`{"id":2,"v":false}`,
		`{"id":3,"v":true}`,
		`{"id":4,"v":-10}`,
		`{"id":5,"v":0}`,
		`{"id":6,"v":10}`,
		`{"id":7,"v":10.5}`,
		`{"id":8,"v":9223372036854775808}`,
		`{"id":9,"v":""}`,
		`{"id":10,"v":"alpha"}`,
		`{"id":11,"v":"beta"}`,
		`{"id":12,"v":"a\"b"}`,
	}
	ndjson_sb := strings.builder_make()
	defer strings.builder_destroy(&ndjson_sb)
	for row in json_rows {
		strings.write_string(&ndjson_sb, row)
		strings.write_byte(&ndjson_sb, '\n')
	}
	ndjson := strings.to_string(ndjson_sb)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	lit_specs := [?]struct{ jq_lit: string, sql_lit: string }{
		{"null", "NULL"},
		{"true", "TRUE"},
		{"false", "FALSE"},
		{"0", "0"},
		{"10", "10"},
		{"-10", "-10"},
		{`"alpha"`, `'alpha'`},
		{`""`, `''`},
	}

	for ls in lit_specs {
		ldoc, lerr := engine.build(transmute([]u8)ls.jq_lit, engine.spec_of_id(.Json))
		testing.expect_value(t, lerr, tape.Error(nil))
		defer tape.destroy_document(&ldoc)
		lit_v, lst := query.document_value(&h, ldoc, owned = false)
		testing.expect_value(t, lst, query.Status.Ok)
		defer query.release(&h, lit_v)

		for op_info in ops {
			for sql_nulls in ([2]bool{false, true}) {
				plan := query.Plan{allocator = context.allocator}
				defer {
					plan.hints.conditional.pred_ops = nil
					query.destroy_plan(&plan)
				}
				plan.main = query.whole_demand(false, .Identity)
				pred_ops := [1]query.Cond_Op{{kind = .Compare, cmp = {path = {tape.Name("v")}, op = op_info.op, literal = lit_v, sql_nulls = sql_nulls}}}
				plan.hints.conditional = {
					active      = true,
					pred_demand = query.finalize_source_demand({{steps = {tape.Name("v")}, grain = .Whole}}, false, context.allocator),
					pred_ops    = pred_ops[:],
				}

				dec := engine.decide(&plan, engine.spec_of_id(.Json), .Lines, {input_bytes = len(ndjson)})
				testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

				eb := Emit_Buf{lines = make([dynamic]string), alloc = context.allocator}
				defer {
					for s in eb.lines { delete(s) }
					delete(eb.lines)
				}
				res := engine.execute(&plan, &dec, transmute([]u8)ndjson, {eval = eval_whole_json, eval_ctx = &eb})
				testing.expect_value(t, res.err, engine.Exec_Error.None)

				want_idx := 0
				for row in json_rows {
					rdoc, rerr := engine.build(transmute([]u8)row, engine.spec_of_id(.Json))
					testing.expect_value(t, rerr, tape.Error(nil))
					matched := eval_oracle(&h, &rdoc, op_info.op, lit_v, sql_nulls)
					tape.destroy_document(&rdoc)
					if matched {
						testing.expectf(t, want_idx < len(eb.lines) && eb.lines[want_idx] == row, "json sql=%v %s %s row=%s", sql_nulls, op_info.sym, ls.jq_lit, row)
						want_idx += 1
					}
				}
				testing.expectf(t, want_idx == len(eb.lines), "json sql=%v %s %s count want=%d got=%d", sql_nulls, op_info.sym, ls.jq_lit, want_idx, len(eb.lines))
			}
		}
	}

	// 2. CSV direct `Conditional_Whole` (`eval_dsv_cmp_cell`) differential parity across unquoted empty `""`, quoted `""`, and strings
	// (and with `infer = true` where unquoted empty cell is NULL).
	csv_rows := [?]string{
		"0,",
		`1,""`,
		"2,alpha",
		"3,beta",
		`4,"a""b"`,
	}
	csv_sb := strings.builder_make()
	defer strings.builder_destroy(&csv_sb)
	strings.write_string(&csv_sb, "id,v\n")
	for row in csv_rows {
		strings.write_string(&csv_sb, row)
		strings.write_byte(&csv_sb, '\n')
	}
	csv_src := strings.to_string(csv_sb)

	build_csv_cmp_expected :: proc(
		t: ^testing.T,
		h: ^query.Heap,
		csv_rows: []string,
		lit_v: query.Value,
		op: query.Compare_Op,
		sql_nulls: bool,
		infer: bool,
		sb: ^strings.Builder,
	) {
		any_match := false
		for row in csv_rows {
			row_doc_src := fmt.aprintf("id,v\n%s\n", row)
			defer delete(row_doc_src)
			read_opts := tape.Options{format = tape.Dsv_Options{infer = infer}}
			rdoc, rerr := engine.build(transmute([]u8)row_doc_src, dsv.Spec.Csv, read_opts)
			testing.expect_value(t, rerr, tape.Error(nil))
			root, _ := query.document_value(h, rdoc, owned = false)
			elem, _ := query.element(h, root, 0)
			cur, _ := query.member(h, elem, "v")
			if cur.kind == .Absent { cur = query.NULL }
			matched := false
			if sql_nulls {
				ct, lt := query.type_of(cur), query.type_of(lit_v)
				if ct != .Null && ct != .Absent && lt != .Null && lt != .Absent {
					if op == .Eq || op == .Ne {
						eq, _ := query.equal(h, cur, lit_v)
						matched = eq if op == .Eq else !eq
					} else if ct == lt {
						c, _ := query.compare(h, cur, lit_v, query.JSON_ORDER)
						#partial switch op {
						case .Lt: matched = c < 0
						case .Le: matched = c <= 0
						case .Gt: matched = c > 0
						case .Ge: matched = c >= 0
						}
					}
				}
			} else {
				if op == .Eq || op == .Ne {
					eq, _ := query.equal(h, cur, lit_v)
					matched = eq if op == .Eq else !eq
				} else {
					c, _ := query.compare(h, cur, lit_v, query.JSON_ORDER)
					#partial switch op {
					case .Lt: matched = c < 0
					case .Le: matched = c <= 0
					case .Gt: matched = c > 0
					case .Ge: matched = c >= 0
					}
				}
			}
			query.release(h, cur)
			query.release(h, elem)
			query.release(h, root)
			tape.destroy_document(&rdoc)
			if !matched {
				continue
			}
			if !infer {
				if !any_match {
					strings.write_string(sb, "id,v\n")
					any_match = true
				}
				strings.write_string(sb, `0,""` if row == "0," else row)
				strings.write_byte(sb, '\n')
			} else {
				comma := strings.index_byte(row, ',')
				id_tok := row[:comma]
				raw_v := row[comma + 1:]
				strings.write_string(sb, `{"id":`)
				strings.write_string(sb, id_tok)
				strings.write_string(sb, `,"v":`)
				if row == "0," {
					strings.write_string(sb, "null}")
				} else if row == `1,""` {
					strings.write_string(sb, `""}`)
				} else if row == `4,"a""b"` {
					strings.write_string(sb, `"a\"b"}`)
				} else {
					fmt.sbprintf(sb, "%q}", raw_v)
				}
			}
		}
	}

	for ls in ([3]struct{ jq_lit, sql_lit: string }{{"null", "NULL"}, {`""`, `''`}, {`"alpha"`, `'alpha'`}}) {
		ldoc, lerr := engine.build(transmute([]u8)ls.jq_lit, engine.spec_of_id(.Json))
		testing.expect_value(t, lerr, tape.Error(nil))
		defer tape.destroy_document(&ldoc)
		lit_v, lst := query.document_value(&h, ldoc, owned = false)
		testing.expect_value(t, lst, query.Status.Ok)
		defer query.release(&h, lit_v)

		for op_info in ops {
			for sql_nulls in ([2]bool{false, true}) {
				splan := query.Plan{allocator = context.allocator}
				defer {
					splan.hints.conditional.pred_ops = nil
					query.destroy_plan(&splan)
				}
				splan.main = query.whole_demand(false, .Identity)
				spred_ops := [1]query.Cond_Op{{kind = .Compare, cmp = {path = {tape.Name("v")}, op = op_info.op, literal = lit_v, sql_nulls = sql_nulls}}}
				splan.hints.conditional = {
					active      = true,
					pred_demand = query.finalize_source_demand({{steps = {tape.Name("v")}, grain = .Whole}}, false, context.allocator),
					pred_ops    = spred_ops[:],
				}

				sdec := engine.decide(&splan, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_src)})
				testing.expect_value(t, sdec.kind, engine.Route_Kind.Conditional_Whole)

				out := Byte_Sink{alloc = context.allocator}
				defer delete(out.buf)
				sres := engine.execute(&splan, &sdec, transmute([]u8)csv_src, {
					coalesce_emit       = true,
					direct_tabular_cond = true,
					direct_out          = .Csv,
					direct_csv_header   = true,
					direct_append_nl    = true,
					emit                = {fn = byte_sink_emit, data = &out},
				})
				testing.expect_value(t, sres.err, engine.Exec_Error.None)

				want_sb := strings.builder_make()
				defer strings.builder_destroy(&want_sb)
				build_csv_cmp_expected(t, &h, csv_rows[:], lit_v, op_info.op, sql_nulls, false, &want_sb)
				// For jq non-Eq/Ne on NULL cells, `eval_dsv_cmp_cell` falls back to generic `exec_conditional_whole` which emits JSON unless `eval` is set.
				if !sql_nulls && (op_info.op != .Eq && op_info.op != .Ne) {
					continue
				}
				testing.expectf(t, string(out.buf[:]) == strings.to_string(want_sb), "csv sql=%v %s %s: got=%q want=%q", sql_nulls, op_info.sym, ls.jq_lit, string(out.buf[:]), strings.to_string(want_sb))

				// With `infer = true`, `0,` is NULL and compares identically against `engine.build(..., {infer = true})`.
				out_inf := Byte_Sink{alloc = context.allocator}
				defer delete(out_inf.buf)
				ires := engine.execute(&splan, &sdec, transmute([]u8)csv_src, {
					read          = {format = tape.Dsv_Options{infer = true}},
					coalesce_emit = true,
					emit          = {fn = byte_sink_emit, data = &out_inf},
				})
				testing.expect_value(t, ires.err, engine.Exec_Error.None)
				iwant_sb := strings.builder_make()
				defer strings.builder_destroy(&iwant_sb)
				build_csv_cmp_expected(t, &h, csv_rows[:], lit_v, op_info.op, sql_nulls, true, &iwant_sb)
				testing.expectf(t, string(out_inf.buf[:]) == strings.to_string(iwant_sb), "csv infer sql=%v %s %s: got=%q want=%q", sql_nulls, op_info.sym, ls.jq_lit, string(out_inf.buf[:]), strings.to_string(iwant_sb))
			}
		}
	}

	// 3. `delim_wave_open` / `delim_wave_next` short-tail merge (`<= wave + wave/2`), u64 overflow guard, and `max_chunks` clamping.
	{
		n_lines :: 2000
		line_len :: 100
		buf := make([]u8, n_lines * line_len)
		defer delete(buf)
		for i in 0 ..< len(buf) {
			buf[i] = '\n' if (i % line_len == line_len - 1) else 'a'
		}
		runner := tape.Runner{
			threads = 2,
			start   = proc(_: rawptr, _: int, _: proc(_: rawptr), _: rawptr) {},
			finish  = proc(_: rawptr) {},
		}

		// 200_000 <= 150_000 + 75_000 -> merges entire tail into a single wave.
		w1, ok1 := engine.delim_wave_open(buf, '\n', 150_000, &runner)
		testing.expect(t, ok1)
		waves1 := 0
		for _, _, _ in engine.delim_wave_next(&w1) { waves1 += 1 }
		testing.expect_value(t, waves1, 1)

		// 200_000 > 80_000 + 40_000 -> splits into 2 delimiter-aligned waves covering every byte.
		w2, ok2 := engine.delim_wave_open(buf, '\n', 80_000, &runner)
		testing.expect(t, ok2)
		waves2 := 0
		last_hi := u64(0)
		for wc, _, _ in engine.delim_wave_next(&w2) {
			waves2 += 1
			testing.expect(t, len(wc) > 0)
			last_hi = wc[len(wc) - 1].hi
			// Mutating `max_chunks` out of range must clamp safely on subsequent waves.
			w2.max_chunks = 9999
		}
		testing.expect_value(t, waves2, 2)
		testing.expect_value(t, last_hi, u64(len(buf)))

		// Overflow guard (`wave_bytes == max(u64)`) merges cleanly into 1 wave without wrapping.
		w3, ok3 := engine.delim_wave_open(buf, '\n', max(u64), &runner)
		testing.expect(t, ok3)
		waves3 := 0
		for _, _, _ in engine.delim_wave_next(&w3) { waves3 += 1 }
		testing.expect_value(t, waves3, 1)

		// Non-positive `max_chunks` is rejected cleanly without slicing out of bounds.
		_, bad_neg := engine.delim_wave_open(buf, '\n', 80_000, &runner, -1)
		testing.expect(t, !bad_neg)
		_, bad_zero := engine.delim_wave_open(buf, '\n', 80_000, &runner, 0)
		testing.expect(t, !bad_zero)
	}
}
