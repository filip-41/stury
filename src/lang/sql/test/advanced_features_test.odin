package sql_tests

import "base:runtime"
import "core:testing"
import "core:thread"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:testkit"

@(private = "file")
eval_sql_ext :: proc(
	t: ^testing.T,
	src_sql: string,
	json_doc: string,
	want: []string,
	copts: sql.Compile_Options = {},
	aux_names: []string = nil,
	aux_jsons: []string = nil,
	params_names: []string = nil,
	params_jsons: []string = nil,
	is_framed := false,
	want_end: sql.Run_End = .Done,
	loc := #caller_location,
) {
	prog, cerr := sql.compile(src_sql, copts)
	testing.expect_value(t, cerr.kind, sql.Error_Kind.None, loc = loc)
	if cerr.kind != .None {
		return
	}
	defer sql.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0), loc = loc)
		query.heap_destroy(&h)
	}

	aux_tables := make([]sql.Aux_Table, len(aux_names))
	defer {
		for at in aux_tables {
			if at.name != "" {
				query.release(&h, at.value)
			}
		}
		delete(aux_tables)
	}
	for aname, i in aux_names {
		adoc, aerr := json.build(transmute([]u8)aux_jsons[i], .Json)
		testing.expect(t, aerr == nil, loc = loc)
		aval, st := query.document_value(&h, adoc, true)
		testing.expect_value(t, st, query.Status.Ok, loc = loc)
		aux_tables[i] = sql.Aux_Table{name = aname, value = aval}
	}

	params := make([]query.Embed_Var, len(params_names))
	defer {
		for pv in params {
			query.release(&h, pv.value)
		}
		delete(params)
	}
	for pname, i in params_names {
		pdoc, perr := json.build(transmute([]u8)params_jsons[i], .Json)
		testing.expect(t, perr == nil, loc = loc)
		pval, st := query.document_value(&h, pdoc, true)
		testing.expect_value(t, st, query.Status.Ok, loc = loc)
		params[i] = query.Embed_Var{name = pname, value = pval}
	}

	doc, err := json.build(transmute([]u8)json_doc, .Json)
	testing.expect(t, err == nil, loc = loc)
	root, st := query.document_value(&h, doc, true)
	testing.expect_value(t, st, query.Status.Ok, loc = loc)
	defer query.release(&h, root)

	col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
	defer destroy_collected(&col)

	run: sql.Run
	init_end := sql.run_init(&run, prog, &h, aux_tables, {params = params})
	if init_end != .Done {
		testing.expect_value(t, init_end, want_end, loc = loc)
		return
	}
	defer sql.run_destroy(&run)

	end := sql.run_doc(&run, root, is_framed_row = is_framed, emit = collect_cb, data = &col)
	if end == .Done {
		end = sql.run_finish(&run, collect_cb, &col)
	}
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
from_input_uris_and_derived_subqueries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Explicit `FROM input` and nested `FROM input.items`.
	eval_sql_ext(
		t,
		`SELECT name FROM input WHERE active = TRUE ORDER BY name`,
		`[{"name":"bob","active":false},{"name":"ada","active":true},{"name":"grace","active":true}]`,
		{`{"name":"ada"}`, `{"name":"grace"}`},
	)
	eval_sql_ext(
		t,
		`SELECT sku, qty FROM input.order.items WHERE qty >= 2`,
		`{"order":{"items":[{"sku":"A","qty":1},{"sku":"B","qty":3}]}}`,
		{`{"sku":"B","qty":3}`},
	)

	// 2. Quoted URI table refs record `is_uri = true` in `plan.aux` and execute when bound via Aux_Table.
	{
		prog, cerr := sql.compile(`SELECT u.name, o.total FROM 'users.json' AS u JOIN 'orders.csv' AS o ON u.id = o.uid ORDER BY u.name`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, len(prog.plan.aux), 2)
		if len(prog.plan.aux) == 2 {
			testing.expect_value(t, prog.plan.aux[0].name, "users.json")
			testing.expect(t, prog.plan.aux[0].is_uri)
			testing.expect_value(t, prog.plan.aux[1].name, "orders.csv")
			testing.expect(t, prog.plan.aux[1].is_uri)
		}
	}
	eval_sql_ext(
		t,
		`SELECT u.name, o.total FROM 'users.json' AS u JOIN 'orders.csv' AS o ON u.id = o.uid ORDER BY u.name`,
		`null`,
		{`{"name":"ada","total":50}`, `{"name":"grace","total":75}`},
		aux_names = {"users.json", "orders.csv"},
		aux_jsons = {`[{"id":1,"name":"ada"},{"id":2,"name":"grace"}]`, `[{"uid":2,"total":75},{"uid":1,"total":50}]`},
	)
	// Unbound quoted URI fails cleanly at runtime.
	eval_sql_ext(
		t,
		`SELECT name FROM 'missing.json'`,
		`null`,
		nil,
		want_end = .Failed,
	)

	// 3. Derived subqueries in FROM and JOIN.
	eval_sql_ext(
		t,
		`SELECT sub.dept, sub.tot FROM (SELECT dept, SUM(v) AS tot FROM input GROUP BY dept) AS sub WHERE sub.tot > 10 ORDER BY sub.dept`,
		`[{"dept":"eng","v":15},{"dept":"ops","v":5},{"dept":"eng","v":5}]`,
		{`{"dept":"eng","tot":20}`},
	)
	eval_sql_ext(
		t,
		`SELECT o.id, t.avg_v FROM input o JOIN (SELECT dept, AVG(v) AS avg_v FROM input GROUP BY dept) AS t ON o.dept = t.dept ORDER BY o.id`,
		`[{"id":1,"dept":"a","v":10},{"id":2,"dept":"a","v":20},{"id":3,"dept":"b","v":6}]`,
		{`{"id":1,"avg_v":15}`, `{"id":2,"avg_v":15}`, `{"id":3,"avg_v":6}`},
	)
}

@(test)
unnest_and_lateral_queries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	orders := `[
		{"id":1,"items":[{"sku":"A","p":10},{"sku":"B","p":20}]},
		{"id":2,"items":[]},
		{"id":3,"items":null},
		{"id":4,"items":[{"sku":"C","p":5}]}
	]`

	// 1. Comma / CROSS JOIN UNNEST WITH ORDINALITY + column aliases.
	eval_sql_ext(
		t,
		`SELECT o.id, it.sku, it.ord FROM input o, UNNEST(o.items) WITH ORDINALITY AS it(item, ord) ORDER BY o.id, it.ord`,
		orders,
		{
			`{"id":1,"sku":null,"ord":1}`, // Wait: item is the element! Use `it.item.sku` below!
			`{"id":1,"sku":null,"ord":2}`,
			`{"id":4,"sku":null,"ord":1}`,
		},
		copts = {permissive = true},
	)
	eval_sql_ext(
		t,
		`SELECT o.id, it.item.sku AS sku, it.ord FROM input o, UNNEST(o.items) WITH ORDINALITY AS it(item, ord) ORDER BY o.id, it.ord`,
		orders,
		{
			`{"id":1,"sku":"A","ord":1}`,
			`{"id":1,"sku":"B","ord":2}`,
			`{"id":4,"sku":"C","ord":1}`,
		},
	)

	// 2. Scalar array UNNEST WITH ORDINALITY.
	eval_sql_ext(
		t,
		`SELECT o.id, t.tag, t.pos FROM input o CROSS JOIN UNNEST(o.tags) WITH ORDINALITY AS t(tag, pos) ORDER BY o.id, t.pos`,
		`[{"id":1,"tags":["x","y"]},{"id":2,"tags":["z"]}]`,
		{
			`{"id":1,"tag":"x","pos":1}`,
			`{"id":1,"tag":"y","pos":2}`,
			`{"id":2,"tag":"z","pos":1}`,
		},
	)

	// 3. LEFT JOIN UNNEST preserves outer rows with empty/NULL arrays as NULLs.
	eval_sql_ext(
		t,
		`SELECT o.id, it.sku FROM input o LEFT JOIN UNNEST(o.items) AS it ON TRUE ORDER BY o.id, it.sku`,
		orders,
		{
			`{"id":1,"sku":"A"}`,
			`{"id":1,"sku":"B"}`,
			`{"id":2,"sku":null}`,
			`{"id":3,"sku":null}`,
			`{"id":4,"sku":"C"}`,
		},
	)

	// 4. Strict ISO SQL: UNNEST on a non-array non-NULL fails cleanly at runtime.
	eval_sql_ext(
		t,
		`SELECT x.value FROM input, UNNEST(bad) AS x`,
		`[{"bad":42}]`,
		nil,
		want_end = .Failed,
	)

	// 5. Demand_Path propagation backward through UNNEST(o.items): demands `[.id, .items[].sku]`.
	{
		prog, cerr := sql.compile(`SELECT o.id, it.sku FROM input o, UNNEST(o.items) AS it`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, prog.plan.main.mode, query.Demand_Mode.Partial)
		has_id := false
		has_sku := false
		for p in prog.plan.main.paths {
			if tape.steps_equal(p.steps, {tape.Name("id")}) {
				has_id = true
			}
			if tape.steps_equal(p.steps, {tape.Name("items"), tape.All{}, tape.Name("sku")}) {
				has_sku = true
			}
		}
		testing.expect(t, has_id)
		testing.expect(t, has_sku)
	}

	// 6. Correlated LATERAL derived table (`CROSS JOIN LATERAL`, `, LATERAL`, `LEFT JOIN LATERAL ... ON TRUE`).
	eval_sql_ext(
		t,
		`SELECT o.id, top.sku, top.p FROM input o CROSS JOIN LATERAL (SELECT it.sku, it.p FROM UNNEST(o.items) AS it WHERE it.p >= 10 ORDER BY it.p DESC LIMIT 1) AS top ORDER BY o.id`,
		orders,
		{`{"id":1,"sku":"B","p":20}`},
	)
	eval_sql_ext(
		t,
		`SELECT o.id, top.sku FROM input o LEFT JOIN LATERAL (SELECT it.sku FROM UNNEST(o.items) AS it WHERE it.p >= 10 ORDER BY it.p DESC LIMIT 1) AS top ON TRUE ORDER BY o.id`,
		orders,
		{
			`{"id":1,"sku":"B"}`,
			`{"id":2,"sku":null}`,
			`{"id":3,"sku":null}`,
			`{"id":4,"sku":null}`,
		},
	)
}

@(test)
joins_right_full_cross_using_and_frozen_concurrent :: proc(t: ^testing.T) {
	testkit.deadline(t)

	left_json := `[{"id":1,"l":"a"},{"id":2,"l":"b"},{"id":null,"l":"n"}]`
	right_json := `[{"id":2,"r":"B"},{"id":3,"r":"C"},{"id":null,"r":"N"}]`

	// 1. RIGHT OUTER JOIN (NULL != NULL in SQL joins!).
	eval_sql_ext(
		t,
		`SELECT l.id AS lid, r.id AS rid, l.l, r.r FROM input l RIGHT OUTER JOIN rhs r ON l.id = r.id ORDER BY rid NULLS LAST`,
		left_json,
		{
			`{"lid":2,"rid":2,"l":"b","r":"B"}`,
			`{"lid":null,"rid":3,"l":null,"r":"C"}`,
			`{"lid":null,"rid":null,"l":null,"r":"N"}`,
		},
		copts = {aux_names = {"rhs"}},
		aux_names = {"rhs"},
		aux_jsons = {right_json},
	)

	// 2. FULL OUTER JOIN.
	eval_sql_ext(
		t,
		`SELECT l.id AS lid, r.id AS rid, l.l, r.r FROM input l FULL OUTER JOIN rhs r ON l.id = r.id ORDER BY lid NULLS LAST, rid NULLS LAST`,
		left_json,
		{
			`{"lid":1,"rid":null,"l":"a","r":null}`,
			`{"lid":2,"rid":2,"l":"b","r":"B"}`,
			`{"lid":null,"rid":3,"l":null,"r":"C"}`,
			`{"lid":null,"rid":null,"l":"n","r":null}`,
			`{"lid":null,"rid":null,"l":null,"r":"N"}`,
		},
		copts = {aux_names = {"rhs"}},
		aux_names = {"rhs"},
		aux_jsons = {right_json},
	)

	// 3. CROSS JOIN & comma join.
	eval_sql_ext(
		t,
		`SELECT a.x, b.y FROM input a CROSS JOIN rhs b ORDER BY a.x, b.y`,
		`[{"x":1},{"x":2}]`,
		{`{"x":1,"y":"p"}`, `{"x":1,"y":"q"}`, `{"x":2,"y":"p"}`, `{"x":2,"y":"q"}`},
		copts = {aux_names = {"rhs"}},
		aux_names = {"rhs"},
		aux_jsons = {`[{"y":"p"},{"y":"q"}]`},
	)

	// 4. JOIN ... USING (id) with SELECT * coalescing the join key once (schemaless: only present keys emitted)!
	eval_sql_ext(
		t,
		`SELECT * FROM input FULL JOIN rhs USING (id) ORDER BY id NULLS LAST`,
		`[{"id":1,"l":"a"},{"id":2,"l":"b"}]`,
		{
			`{"id":1,"l":"a"}`,
			`{"id":2,"l":"b","r":"B"}`,
			`{"id":3,"r":"C"}`,
		},
		copts = {aux_names = {"rhs"}},
		aux_names = {"rhs"},
		aux_jsons = {`[{"id":2,"r":"B"},{"id":3,"r":"C"}]`},
	)

	// 5. Concurrent multi-thread probing of `sql.Shared_Join_Cache` (frozen read-only Hash_Index!).
	{
		prog, cerr := sql.compile(
			`SELECT o.oid, u.name FROM input o LEFT JOIN users u ON o.uid = u.id`,
			{aux_names = {"users"}},
		)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		users_json := `[{"id":1,"name":"ada"},{"id":2,"name":"grace"},{"id":3,"name":"linus"}]`
		udoc, uerr := json.build(transmute([]u8)users_json, .Json)
		testing.expect(t, uerr == nil)
		defer tape.destroy_document(&udoc)

		load_users :: proc(ctx: rawptr, h: ^query.Heap, alloc: runtime.Allocator) -> ([]sql.Aux_Table, bool) {
			doc := (^tape.Document)(ctx)
			uval, ust := query.document_value(h, doc^, owned = false)
			if ust != .Ok { return nil, false }
			tbls, err := make([]sql.Aux_Table, 1, alloc)
			if err != nil {
				query.release(h, uval)
				return nil, false
			}
			tbls[0] = {name = "users", value = uval}
			return tbls, true
		}

		cache, cend := sql.shared_join_cache_build(prog, load_users, &udoc, {}, context.allocator)
		testing.expect_value(t, cend, sql.Run_End.Done)
		testing.expect(t, cache != nil)
		defer sql.shared_join_cache_destroy(cache)

		Worker :: struct {
			prog:       ^sql.Program,
			cache:      ^sql.Shared_Join_Cache,
			users_json: string,
			ok:         bool,
			alloc:      runtime.Allocator,
		}
		worker_proc :: proc(th: ^thread.Thread) {
			w := (^Worker)(th.data)
			context.allocator = w.alloc
			lh: query.Heap
			query.heap_init(&lh, w.alloc)
			defer query.heap_destroy(&lh)

			ud, _ := json.build(transmute([]u8)w.users_json, .Json)
			uv, _ := query.document_value(&lh, ud, true)
			defer query.release(&lh, uv)

			run: sql.Run
			if sql.run_init(&run, w.prog, &lh, {{name = "users", value = uv}}, {shared_joins = w.cache}) != .Done {
				return
			}
			defer sql.run_destroy(&run)

			col := Collected{h = &lh, rows = make([dynamic]string, w.alloc), alloc = w.alloc}
			defer destroy_collected(&col)

			for iter in 0 ..< 40 {
				uid := (iter % 4) + 1
				row_src := `{"oid":10,"uid":1}` if uid == 1 else (`{"oid":20,"uid":2}` if uid == 2 else (`{"oid":30,"uid":3}` if uid == 3 else `{"oid":40,"uid":99}`))
				rd, _ := json.build(transmute([]u8)row_src, .Json)
				rv, _ := query.document_value(&lh, rd, true)
				end := sql.run_doc(&run, rv, is_framed_row = true, emit = collect_cb, data = &col)
				query.release(&lh, rv)
				if end != .Done {
					return
				}
			}
			w.ok = len(col.rows) == 40 && col.rows[0] == `{"oid":10,"name":"ada"}` && col.rows[3] == `{"oid":40,"name":null}`
		}

		workers: [4]Worker
		threads: [4]^thread.Thread
		for i in 0 ..< 4 {
			workers[i] = Worker{prog = prog, cache = cache, users_json = users_json, alloc = context.allocator}
			threads[i] = thread.create(worker_proc)
			threads[i].data = &workers[i]
			thread.start(threads[i])
		}
		for i in 0 ..< 4 {
			thread.join(threads[i])
			thread.destroy(threads[i])
			testing.expect(t, workers[i].ok)
		}
	}
}

@(test)
aggregates_scalar_date_json_functions_and_params :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. ARRAY_AGG (ISO SQL preserves NULLs), ARRAY_AGG(DISTINCT), STRING_AGG (skips NULLs), STRING_AGG(DISTINCT).
	eval_sql_ext(
		t,
		`SELECT g, ARRAY_AGG(v) AS all_v, ARRAY_AGG(DISTINCT v) AS dist_v, STRING_AGG(s, ',') AS joined, STRING_AGG(DISTINCT s, '-') AS dist_s FROM input GROUP BY g ORDER BY g`,
		`[
			{"g":"a","v":1,"s":"x"},
			{"g":"a","v":1,"s":"y"},
			{"g":"a","v":2,"s":"x"},
			{"g":"a","v":null,"s":null}
		]`,
		{`{"g":"a","all_v":[1,1,2,null],"dist_v":[1,2,null],"joined":"x,y,x","dist_s":"x-y"}`},
	)

	// 2. String, math, null, JSON, and ISO-8601 UTC date functions + EXTRACT.
	eval_sql_ext(
		t,
		`SELECT CONCAT_WS('-', 'a', NULL, 'b') AS cw, REPLACE('hello world', 'world', 'sql') AS rep, SPLIT_PART('x:y:z', ':', 2) AS sp, LEFT('abcdef', 3) AS lf, RIGHT('abcdef', 2) AS rt, INSTR('banana', 'na') AS idx, STARTS_WITH('stury', 'stu') AS sw, ENDS_WITH('stury', 'ry') AS ew, CONTAINS('stury', 'tur') AS ct`,
		`null`,
		{`{"cw":"a-b","rep":"hello sql","sp":"y","lf":"abc","rt":"ef","idx":3,"sw":true,"ew":true,"ct":true}`},
	)
	eval_sql_ext(
		t,
		`SELECT LEFT('abcdef', 0) AS l0, RIGHT('abcdef', 0) AS r0, LEFT('abcdef', -2) AS ln, RIGHT('abcdef', -2) AS rn, LEFT('abc', -5) AS lb, RIGHT('abc', -5) AS rb`,
		`null`,
		{`{"l0":"","r0":"","ln":"abcd","rn":"cdef","lb":"","rb":""}`},
	)
	eval_sql_ext(
		t,
		`SELECT POWER(2, 10) AS p, SQRT(9) AS sq, SIGN(-5) AS sg, MOD(10, 3) AS m, GREATEST(3, 9, 5) AS gr, LEAST(3, 9, 5) AS le, TYPEOF(42) AS ti, TYPEOF('hi') AS ts, JSON_KEYS(obj) AS ks, ARRAY_CONTAINS(arr, 2) AS ac FROM input`,
		`[{"obj":{"b":1,"a":2},"arr":[1,2,3]}]`,
		{`{"p":1024,"sq":3,"sg":-1,"m":1,"gr":9,"le":3,"ti":"integer","ts":"text","ks":["b","a"],"ac":true}`},
	)
	eval_sql_ext(
		t,
		`SELECT EXTRACT(YEAR FROM ts) AS y, EXTRACT(MONTH FROM ts) AS mo, EXTRACT(DAY FROM ts) AS d, DATE_PART('hour', ts) AS h, DATE_TRUNC('day', ts) AS day, EPOCH_SECONDS('1970-01-02T00:00:00Z') AS ep, TO_TIMESTAMP(86400) AS iso FROM input`,
		`[{"ts":"2026-07-15T14:30:45Z"}]`,
		{`{"y":2026,"mo":7,"d":15,"h":14,"day":"2026-07-15T00:00:00Z","ep":86400,"iso":"1970-01-02T00:00:00Z"}`},
	)

	// 3. `$param` scalar parameters and `referenced_vars` tracking.
	{
		prog, cerr := sql.compile(
			`SELECT name FROM input WHERE score >= $min_score`,
			{visible_vars = {"min_score"}},
		)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)
		testing.expect_value(t, len(prog.referenced_vars), 1)
		if len(prog.referenced_vars) == 1 {
			testing.expect_value(t, prog.referenced_vars[0], "min_score")
		}
	}
	eval_sql_ext(
		t,
		`SELECT name FROM input WHERE score >= $min_score ORDER BY name`,
		`[{"name":"ada","score":95},{"name":"bob","score":70},{"name":"grace","score":90}]`,
		{`{"name":"ada"}`, `{"name":"grace"}`},
		copts = {visible_vars = {"min_score"}},
		params_names = {"min_score"},
		params_jsons = {"90"},
	)
}

@(test)
guardrails_and_self_embedded_sql :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Read-only DDL/DML and invalid OVER() window function guardrails.
	bad_queries := [?]string{
		`CREATE TABLE t (id INT)`,
		`INSERT INTO t VALUES (1)`,
		`UPDATE t SET x = 1`,
		`DELETE FROM t`,
		`DROP TABLE t`,
		`ALTER TABLE t ADD c INT`,
		`SELECT id, ABS(id) OVER () FROM input`,
	}
	for q in bad_queries {
		p, cerr := sql.compile(q)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, cerr.kind != .None, q)
	}

	// 2. Embed registry guardrails: format names rejected, missing registry rejected, dynamic arg 0 rejected.
	reg: query.Embed_Registry
	reg.providers[.Sql] = sql.embed_provider()

	{
		p, cerr := sql.compile(`SELECT * FROM ~json('x')`, {embed = &reg})
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
	}
	{
		p, cerr := sql.compile(`SELECT * FROM ~sql('SELECT 1')`)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
	}
	{
		p, cerr := sql.compile(`SELECT ~sql(col) FROM input`, {embed = &reg})
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Syntax)
	}

	// 3. Self-embedded `~sql(...)` in FROM, scalar SELECT, ARRAY(~sql(...)), EXISTS(~sql(...)), and scalar >1 row error!
	eval_sql_ext(
		t,
		`SELECT s.id, s.v FROM ~sql('SELECT id, v * 2 AS v FROM input WHERE v > 1') AS s ORDER BY s.id`,
		`[{"id":1,"v":1},{"id":2,"v":5},{"id":3,"v":10}]`,
		{`{"id":2,"v":10}`, `{"id":3,"v":20}`},
		copts = {embed = &reg},
	)
	eval_sql_ext(
		t,
		`SELECT o.id, ~sql('SELECT SUM(p) AS s FROM input', o.items) AS tot, ARRAY(~sql('SELECT sku FROM input ORDER BY sku', o.items)) AS skus, EXISTS(~sql('SELECT 1 FROM input WHERE p > 15', o.items)) AS has_big FROM input o ORDER BY o.id`,
		`[{"id":1,"items":[{"sku":"B","p":20},{"sku":"A","p":5}]},{"id":2,"items":[{"sku":"C","p":3}]}]`,
		{
			`{"id":1,"tot":{"s":25},"skus":[{"sku":"A"},{"sku":"B"}],"has_big":true}`,
			`{"id":2,"tot":{"s":3},"skus":[{"sku":"C"}],"has_big":false}`,
		},
		copts = {embed = &reg},
	)
	// Scalar ~sql returning >1 rows fails cleanly at runtime!
	eval_sql_ext(
		t,
		`SELECT ~sql('SELECT v FROM input', arr) AS x FROM input`,
		`[{"arr":[{"v":1},{"v":2}]}]`,
		nil,
		copts = {embed = &reg},
		want_end = .Failed,
	)

	// 4. Plan.embeds populated & nesting depth cap enforced.
	{
		p, cerr := sql.compile(`SELECT * FROM ~sql('SELECT id FROM input')`, {embed = &reg})
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p)
		testing.expect_value(t, len(p.plan.embeds), 1)
		if len(p.plan.embeds) == 1 {
			testing.expect_value(t, p.plan.embeds[0].lang, query.Embed_Lang.Sql)
			testing.expect_value(t, p.plan.embeds[0].role, query.Embed_Role.Table)
		}
	}
	{
		p, cerr := sql.compile(`SELECT * FROM ~sql('SELECT 1')`, {embed = &reg, embed_depth = 8, max_embed_depth = 8})
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Depth)
	}

	// 5. Scalar `value` pseudo-column, subquery `AS t(a, b)` column aliases, and `FROM ~sql(...) AS t(item)`.
	eval_sql_ext(
		t,
		`SELECT value FROM _ WHERE value > 10 ORDER BY value DESC`,
		`[5, 15, 25]`,
		{`{"value":25}`, `{"value":15}`},
	)
	eval_sql_ext(
		t,
		`SELECT x, y FROM (SELECT a, b FROM _) AS t(x, y) ORDER BY x`,
		`[{"a":2,"b":"two"},{"a":1,"b":"one"}]`,
		{`{"x":1,"y":"one"}`, `{"x":2,"y":"two"}`},
	)
	eval_sql_ext(
		t,
		`SELECT item.v FROM ~sql('SELECT v FROM _ ORDER BY v DESC') AS t(item)`,
		`[{"v":10},{"v":20}]`,
		{`{"v":20}`, `{"v":10}`},
		copts = {embed = &reg},
	)
}
