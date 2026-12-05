package engine_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:dsv"
import "stury:engine"
import "stury:html"
import "stury:jq"
import "stury:json"
import "stury:jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/schema"
import "stury:sql"
import "stury:testkit"

@(private = "file")
make_full_embed_registry :: proc() -> query.Embed_Registry {
	reg: query.Embed_Registry
	reg.providers[.Jq] = jq.embed_provider()
	reg.providers[.Sql] = sql.embed_provider()
	reg.providers[.Jsonpath] = jsonpath.embed_provider()
	reg.providers[.Css] = engine.css_embed_provider()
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
		exp := engine.explain_plan(&plan.contract)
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
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, prog.doc_plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(&prog.doc_plan.main, {tape.Name("orders"), tape.All{}, tape.Name("id")}))
		testing.expect(t, has_path(&prog.doc_plan.main, {tape.Name("orders"), tape.All{}, tape.Name("total")}))
		testing.expect_value(t, prog.doc_plan.hints.split.kind, query.Split_Kind.Stream)
		testing.expect(t, tape.steps_equal(prog.doc_plan.hints.split.prefix, {tape.Name("orders")}))

		exp := engine.explain_plan(&prog.doc_plan)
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
		end := sql.eval(prog, &h, root, collect_sql_out, &col)
		testing.expect_value(t, end, sql.Run_End.Done)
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
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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
		end := sql.eval(prog, &h, main_val, collect_sql_out, &col, {{name = "users", value = u_val}})
		testing.expect_value(t, end, sql.Run_End.Done)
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
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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
		end := sql.eval(prog, &h, root, collect_sql_out, &col)
		testing.expect_value(t, end, sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"k":"a","v":"1"}`)
			testing.expect_value(t, col.rows[1], `{"k":"b","v":"2"}`)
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
		testing.expect_value(t, e_ok.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_ok)
		sp_ok, _ := sql.static_paths(p_ok)
		defer query.destroy_demand_paths(sp_ok, context.allocator)
		res_ok, _ := engine.check_filter_paths(sp_ok, sc.description, {lang = .Sql})
		defer engine.filter_check_result_destroy(&res_ok)
		testing.expect(t, res_ok.valid)

		// Typo in SQL over ~jq('.items[]') caught!
		p_bad, e_bad := sql.compile(`SELECT namme FROM ~jq('.items[]')`, {embed = &reg})
		testing.expect_value(t, e_bad.kind, sql.Error_Kind.None)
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

@(test)
engine_conditional_whole_sql_nulls_ndjson_and_csv :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Execute `SELECT * FROM _ WHERE status != 'paid'` and `score > 90` directly through `engine.execute`
	// on `.Conditional_Whole` over NDJSON and CSV to verify SQL 3-valued NULL & strict typing!
	Emit_Buf :: struct {
		lines: [dynamic]string,
		alloc: runtime.Allocator,
	}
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

	// 1. NDJSON: `status != 'paid'` MUST drop NULL and missing status rows (unlike jq!).
	{
		ndjson := `{"id":1,"status":"paid"}` + "\n" +
			`{"id":2,"status":"open"}` + "\n" +
			`{"id":3,"status":null}` + "\n" +
			`{"id":4}` + "\n"

		prog, cerr := sql.compile(`SELECT * FROM _ WHERE status != 'paid'`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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

		prog, cerr := sql.compile(`SELECT * FROM _ WHERE score > 90`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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

	// 3. CSV direct `Conditional_Whole`: `status != 'paid'` MUST drop empty (NULL) cells!
	{
		csv_src := "id,status\n1,paid\n2,open\n3,\n"
		prog, cerr := sql.compile(`SELECT * FROM _ WHERE status != 'paid'`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		plan := sql.plan_for_framing(prog, true)
		dec := engine.decide(plan, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		out_buf := make([dynamic]u8)
		defer delete(out_buf)
		emit_raw :: proc(ctx: rawptr, b: []u8) -> bool {
			append((^[dynamic]u8)(ctx), ..b)
			return true
		}
		res := engine.execute(plan, &dec, transmute([]u8)csv_src, {
			coalesce_emit       = true,
			direct_tabular_cond = true,
			direct_out          = .Csv,
			direct_csv_header   = true,
			direct_append_nl    = true,
			emit                = {fn = emit_raw, data = &out_buf},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, string(out_buf[:]), "id,status\n2,open\n")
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
			testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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
			end := sql.eval(prog, &h, root, collect_sql_out, &col)
			testing.expect_value(t, end, sql.Run_End.Done)
			testing.expect_value(t, len(col.rows), 2)
			if len(col.rows) == 2 {
				testing.expect_value(t, col.rows[0], q.w0)
				testing.expect_value(t, col.rows[1], q.w1)
			}
		}
	}
}
