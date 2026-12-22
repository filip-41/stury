package sql_tests

import "base:runtime"
import "core:testing"
import "core:thread"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:testkit"

@(test)
from_input_uris_and_derived_subqueries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Quoted URI table refs record `is_uri = true` in `plan.aux`.
	{
		prog, cerr := sql.compile(`SELECT u.name, o.total FROM 'users.json' AS u JOIN 'orders.csv' AS o ON u.id = o.uid ORDER BY u.name`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, len(prog.plan.aux), 2)
		if len(prog.plan.aux) == 2 {
			testing.expect_value(t, prog.plan.aux[0].name, "users.json")
			testing.expect(t, prog.plan.aux[0].is_uri)
			testing.expect_value(t, prog.plan.aux[1].name, "orders.csv")
			testing.expect(t, prog.plan.aux[1].is_uri)
		}
	}

	expect_sql_cases(t, []Sql_Case{
		// 1. Explicit `FROM input` and nested `FROM input.items`.
		{
			sql = `SELECT name FROM input WHERE active = TRUE ORDER BY name`,
			doc = `[{"name":"bob","active":false},{"name":"ada","active":true},{"name":"grace","active":true}]`,
			want = {`{"name":"ada"}`, `{"name":"grace"}`},
		},
		{
			sql = `SELECT sku, qty FROM input.order.items WHERE qty >= 2`,
			doc = `{"order":{"items":[{"sku":"A","qty":1},{"sku":"B","qty":3}]}}`,
			want = {`{"sku":"B","qty":3}`},
		},
		// 2. Quoted URI table refs execute when bound via Aux_Table; unbound URI fails cleanly.
		{
			sql = `SELECT u.name, o.total FROM 'users.json' AS u JOIN 'orders.csv' AS o ON u.id = o.uid ORDER BY u.name`,
			doc = `null`,
			want = {`{"name":"ada","total":50}`, `{"name":"grace","total":75}`},
			aux_names = {"users.json", "orders.csv"},
			aux_jsons = {`[{"id":1,"name":"ada"},{"id":2,"name":"grace"}]`, `[{"uid":2,"total":75},{"uid":1,"total":50}]`},
			uri_aux = true,
		},
		{sql = `SELECT name FROM 'missing.json'`, doc = `null`, want_end = .Failed},
		// 3. Derived subqueries in FROM and JOIN.
		{
			sql = `SELECT sub.dept, sub.tot FROM (SELECT dept, SUM(v) AS tot FROM input GROUP BY dept) AS sub WHERE sub.tot > 10 ORDER BY sub.dept`,
			doc = `[{"dept":"eng","v":15},{"dept":"ops","v":5},{"dept":"eng","v":5}]`,
			want = {`{"dept":"eng","tot":20}`},
		},
		{
			sql = `SELECT o.id, t.avg_v FROM input o JOIN (SELECT dept, AVG(v) AS avg_v FROM input GROUP BY dept) AS t ON o.dept = t.dept ORDER BY o.id`,
			doc = `[{"id":1,"dept":"a","v":10},{"id":2,"dept":"a","v":20},{"id":3,"dept":"b","v":6}]`,
			want = {`{"id":1,"avg_v":15}`, `{"id":2,"avg_v":15}`, `{"id":3,"avg_v":6}`},
		},
	})
}

@(test)
unnest_and_lateral_queries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	orders := `[{"id":1,"items":[{"sku":"A","p":10},{"sku":"B","p":20}]},{"id":2,"items":[]},{"id":3,"items":null},{"id":4,"items":[{"sku":"C","p":5}]}]`

	expect_sql_cases(t, []Sql_Case{
		// 1. Comma / CROSS JOIN UNNEST WITH ORDINALITY + column aliases.
		{
			sql = `SELECT o.id, it.sku, it.ord FROM input o, UNNEST(o.items) WITH ORDINALITY AS it(item, ord) ORDER BY o.id, it.ord`,
			want = {`{"id":1,"sku":null,"ord":1}`, `{"id":1,"sku":null,"ord":2}`, `{"id":4,"sku":null,"ord":1}`},
			permissive = true,
		},
		{
			sql = `SELECT o.id, it.item.sku AS sku, it.ord FROM input o, UNNEST(o.items) WITH ORDINALITY AS it(item, ord) ORDER BY o.id, it.ord`,
			want = {`{"id":1,"sku":"A","ord":1}`, `{"id":1,"sku":"B","ord":2}`, `{"id":4,"sku":"C","ord":1}`},
		},
		// 2. Scalar array UNNEST WITH ORDINALITY.
		{
			sql = `SELECT o.id, t.tag, t.pos FROM input o CROSS JOIN UNNEST(o.tags) WITH ORDINALITY AS t(tag, pos) ORDER BY o.id, t.pos`,
			doc = `[{"id":1,"tags":["x","y"]},{"id":2,"tags":["z"]}]`,
			want = {`{"id":1,"tag":"x","pos":1}`, `{"id":1,"tag":"y","pos":2}`, `{"id":2,"tag":"z","pos":1}`},
		},
		// 3. LEFT JOIN UNNEST preserves outer rows with empty/NULL arrays as NULLs.
		{
			sql = `SELECT o.id, it.sku FROM input o LEFT JOIN UNNEST(o.items) AS it ON TRUE ORDER BY o.id, it.sku`,
			want = {`{"id":1,"sku":"A"}`, `{"id":1,"sku":"B"}`, `{"id":2,"sku":null}`, `{"id":3,"sku":null}`, `{"id":4,"sku":"C"}`},
		},
		// 4. Strict ISO SQL: UNNEST on a non-array non-NULL fails cleanly at runtime.
		{sql = `SELECT x.value FROM input, UNNEST(bad) AS x`, doc = `[{"bad":42}]`, want_end = .Failed},
		// 6. Correlated LATERAL derived table (`CROSS JOIN LATERAL`, `LEFT JOIN LATERAL ... ON TRUE`).
		{
			sql = `SELECT o.id, top.sku, top.p FROM input o CROSS JOIN LATERAL (SELECT it.sku, it.p FROM UNNEST(o.items) AS it WHERE it.p >= 10 ORDER BY it.p DESC LIMIT 1) AS top ORDER BY o.id`,
			want = {`{"id":1,"sku":"B","p":20}`},
		},
		{
			sql = `SELECT o.id, top.sku FROM input o LEFT JOIN LATERAL (SELECT it.sku FROM UNNEST(o.items) AS it WHERE it.p >= 10 ORDER BY it.p DESC LIMIT 1) AS top ON TRUE ORDER BY o.id`,
			want = {`{"id":1,"sku":"B"}`, `{"id":2,"sku":null}`, `{"id":3,"sku":null}`, `{"id":4,"sku":null}`},
		},
	}, default_doc = orders)

	// 5. Demand_Path propagation backward through UNNEST(o.items): demands `[.id, .items[].sku]`.
	{
		prog, cerr := sql.compile(`SELECT o.id, it.sku FROM input o, UNNEST(o.items) AS it`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, prog.plan.main.mode, query.Demand_Mode.Partial)
		has_id, has_sku := false, false
		for p in prog.plan.main.paths {
			if tape.steps_equal(p.steps, {tape.Name("id")}) { has_id = true }
			if tape.steps_equal(p.steps, {tape.Name("items"), tape.All{}, tape.Name("sku")}) { has_sku = true }
		}
		testing.expect(t, has_id)
		testing.expect(t, has_sku)
	}
}

@(test)
joins_right_full_cross_using_and_frozen_concurrent :: proc(t: ^testing.T) {
	testkit.deadline(t)

	left_json := `[{"id":1,"l":"a"},{"id":2,"l":"b"},{"id":null,"l":"n"}]`
	right_json := `[{"id":2,"r":"B"},{"id":3,"r":"C"},{"id":null,"r":"N"}]`

	expect_sql_cases(t, []Sql_Case{
		// 1. RIGHT OUTER JOIN (NULL != NULL in SQL joins!).
		{
			sql = `SELECT l.id AS lid, r.id AS rid, l.l, r.r FROM input l RIGHT OUTER JOIN rhs r ON l.id = r.id ORDER BY rid NULLS LAST`,
			doc = left_json,
			want = {`{"lid":2,"rid":2,"l":"b","r":"B"}`, `{"lid":null,"rid":3,"l":null,"r":"C"}`, `{"lid":null,"rid":null,"l":null,"r":"N"}`},
			aux_names = {"rhs"},
			aux_jsons = {right_json},
		},
		// 2. FULL OUTER JOIN.
		{
			sql = `SELECT l.id AS lid, r.id AS rid, l.l, r.r FROM input l FULL OUTER JOIN rhs r ON l.id = r.id ORDER BY lid NULLS LAST, rid NULLS LAST`,
			doc = left_json,
			want = {
				`{"lid":1,"rid":null,"l":"a","r":null}`,
				`{"lid":2,"rid":2,"l":"b","r":"B"}`,
				`{"lid":null,"rid":3,"l":null,"r":"C"}`,
				`{"lid":null,"rid":null,"l":"n","r":null}`,
				`{"lid":null,"rid":null,"l":null,"r":"N"}`,
			},
			aux_names = {"rhs"},
			aux_jsons = {right_json},
		},
		// 3. CROSS JOIN.
		{
			sql = `SELECT a.x, b.y FROM input a CROSS JOIN rhs b ORDER BY a.x, b.y`,
			doc = `[{"x":1},{"x":2}]`,
			want = {`{"x":1,"y":"p"}`, `{"x":1,"y":"q"}`, `{"x":2,"y":"p"}`, `{"x":2,"y":"q"}`},
			aux_names = {"rhs"},
			aux_jsons = {`[{"y":"p"},{"y":"q"}]`},
		},
		// 4. JOIN ... USING (id) with SELECT * coalescing the join key once.
		{
			sql = `SELECT * FROM input FULL JOIN rhs USING (id) ORDER BY id NULLS LAST`,
			doc = `[{"id":1,"l":"a"},{"id":2,"l":"b"}]`,
			want = {`{"id":1,"l":"a"}`, `{"id":2,"l":"b","r":"B"}`, `{"id":3,"r":"C"}`},
			aux_names = {"rhs"},
			aux_jsons = {`[{"id":2,"r":"B"},{"id":3,"r":"C"}]`},
		},
	})

	// 5. Concurrent multi-thread probing of `sql.Shared_Join_Cache` (frozen read-only Hash_Index!).
	{
		prog, cerr := sql.compile(
			`SELECT o.oid, u.name FROM input o LEFT JOIN users u ON o.uid = u.id`,
			{aux_names = {"users"}},
		)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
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
		testing.expect_value(t, cend, query.Run_End.Done)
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
				if end != .Done { return }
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

	// `$param` `referenced_vars` tracking.
	{
		prog, cerr := sql.compile(
			`SELECT name FROM input WHERE score >= $min_score`,
			{visible_vars = {"min_score"}},
		)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)
		testing.expect_value(t, len(prog.referenced_vars), 1)
		if len(prog.referenced_vars) == 1 {
			testing.expect_value(t, prog.referenced_vars[0], "min_score")
		}
	}

	expect_sql_cases(t, []Sql_Case{
		// 1. ARRAY_AGG (preserves NULLs), ARRAY_AGG(DISTINCT), STRING_AGG (skips NULLs), STRING_AGG(DISTINCT).
		{
			sql = `SELECT g, ARRAY_AGG(v) AS all_v, ARRAY_AGG(DISTINCT v) AS dist_v, STRING_AGG(s, ',') AS joined, STRING_AGG(DISTINCT s, '-') AS dist_s FROM input GROUP BY g ORDER BY g`,
			doc = `[{"g":"a","v":1,"s":"x"},{"g":"a","v":1,"s":"y"},{"g":"a","v":2,"s":"x"},{"g":"a","v":null,"s":null}]`,
			want = {`{"g":"a","all_v":[1,1,2,null],"dist_v":[1,2,null],"joined":"x,y,x","dist_s":"x-y"}`},
		},
		// 2. String, math, null, JSON, and ISO-8601 UTC date functions + EXTRACT.
		{
			sql = `SELECT CONCAT_WS('-', 'a', NULL, 'b') AS cw, REPLACE('hello world', 'world', 'sql') AS rep, SPLIT_PART('x:y:z', ':', 2) AS sp, LEFT('abcdef', 3) AS lf, RIGHT('abcdef', 2) AS rt, INSTR('banana', 'na') AS idx, STARTS_WITH('stury', 'stu') AS sw, ENDS_WITH('stury', 'ry') AS ew, CONTAINS('stury', 'tur') AS ct`,
			doc = `null`,
			want = {`{"cw":"a-b","rep":"hello sql","sp":"y","lf":"abc","rt":"ef","idx":3,"sw":true,"ew":true,"ct":true}`},
		},
		{
			sql = `SELECT LEFT('abcdef', 0) AS l0, RIGHT('abcdef', 0) AS r0, LEFT('abcdef', -2) AS ln, RIGHT('abcdef', -2) AS rn, LEFT('abc', -5) AS lb, RIGHT('abc', -5) AS rb`,
			doc = `null`,
			want = {`{"l0":"","r0":"","ln":"abcd","rn":"cdef","lb":"","rb":""}`},
		},
		{
			sql = `SELECT POWER(2, 10) AS p, SQRT(9) AS sq, SIGN(-5) AS sg, MOD(10, 3) AS m, GREATEST(3, 9, 5) AS gr, LEAST(3, 9, 5) AS le, TYPEOF(42) AS ti, TYPEOF('hi') AS ts, JSON_KEYS(obj) AS ks, ARRAY_CONTAINS(arr, 2) AS ac FROM input`,
			doc = `[{"obj":{"b":1,"a":2},"arr":[1,2,3]}]`,
			want = {`{"p":1024,"sq":3,"sg":-1,"m":1,"gr":9,"le":3,"ti":"integer","ts":"text","ks":["b","a"],"ac":true}`},
		},
		{
			sql = `SELECT EXTRACT(YEAR FROM ts) AS y, EXTRACT(MONTH FROM ts) AS mo, EXTRACT(DAY FROM ts) AS d, DATE_PART('hour', ts) AS h, DATE_TRUNC('day', ts) AS day, EPOCH_SECONDS('1970-01-02T00:00:00Z') AS ep, TO_TIMESTAMP(86400) AS iso FROM input`,
			doc = `[{"ts":"2026-07-15T14:30:45Z"}]`,
			want = {`{"y":2026,"mo":7,"d":15,"h":14,"day":"2026-07-15T00:00:00Z","ep":86400,"iso":"1970-01-02T00:00:00Z"}`},
		},
		// 3. `$param` scalar parameters.
		{
			sql = `SELECT name FROM input WHERE score >= $min_score ORDER BY name`,
			doc = `[{"name":"ada","score":95},{"name":"bob","score":70},{"name":"grace","score":90}]`,
			want = {`{"name":"ada"}`, `{"name":"grace"}`},
			copts = {visible_vars = {"min_score"}},
			params_names = {"min_score"},
			params_jsons = {"90"},
		},
	})
}

@(test)
guardrails_and_self_embedded_sql :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Read-only DDL/DML and invalid OVER() window function guardrails.
	expect_sql_compile_err(t, {
		`CREATE TABLE t (id INT)`,
		`INSERT INTO t VALUES (1)`,
		`UPDATE t SET x = 1`,
		`DELETE FROM t`,
		`DROP TABLE t`,
		`ALTER TABLE t ADD c INT`,
		`SELECT id, ABS(id) OVER () FROM input`,
	}, any_error = true)

	// 2. Embed registry guardrails: format names rejected, missing registry rejected, dynamic arg 0 rejected.
	reg: query.Embed_Registry
	reg.providers[.Sql] = sql.embed_provider()

	expect_sql_compile_err(t, {`SELECT * FROM ~json('x')`}, .Semantic, {embed = &reg})
	expect_sql_compile_err(t, {`SELECT * FROM ~sql('SELECT 1')`}, .Semantic)
	expect_sql_compile_err(t, {`SELECT ~sql(col) FROM input`}, .Syntax, {embed = &reg})
	expect_sql_compile_err(t, {`SELECT * FROM ~sql('SELECT 1')`}, .Depth, {embed = &reg, embed_depth = 8, max_embed_depth = 8})

	// 3. Self-embedded `~sql(...)` in FROM, scalar SELECT, ARRAY(~sql(...)), EXISTS(~sql(...)), scalar >1 row error,
	//    scalar `value` pseudo-column, subquery `AS t(a, b)` column aliases, and `FROM ~sql(...) AS t(item)`.
	expect_sql_cases(t, []Sql_Case{
		{
			sql = `SELECT s.id, s.v FROM ~sql('SELECT id, v * 2 AS v FROM input WHERE v > 1') AS s ORDER BY s.id`,
			doc = `[{"id":1,"v":1},{"id":2,"v":5},{"id":3,"v":10}]`,
			want = {`{"id":2,"v":10}`, `{"id":3,"v":20}`},
			copts = {embed = &reg},
		},
		{
			sql = `SELECT o.id, ~sql('SELECT SUM(p) AS s FROM input', o.items) AS tot, ARRAY(~sql('SELECT sku FROM input ORDER BY sku', o.items)) AS skus, EXISTS(~sql('SELECT 1 FROM input WHERE p > 15', o.items)) AS has_big FROM input o ORDER BY o.id`,
			doc = `[{"id":1,"items":[{"sku":"B","p":20},{"sku":"A","p":5}]},{"id":2,"items":[{"sku":"C","p":3}]}]`,
			want = {
				`{"id":1,"tot":{"s":25},"skus":[{"sku":"A"},{"sku":"B"}],"has_big":true}`,
				`{"id":2,"tot":{"s":3},"skus":[{"sku":"C"}],"has_big":false}`,
			},
			copts = {embed = &reg},
		},
		{
			sql = `SELECT ~sql('SELECT v FROM input', arr) AS x FROM input`,
			doc = `[{"arr":[{"v":1},{"v":2}]}]`,
			copts = {embed = &reg},
			want_end = .Failed,
		},
		{
			sql = `SELECT value FROM _ WHERE value > 10 ORDER BY value DESC`,
			doc = `[5, 15, 25]`,
			want = {`{"value":25}`, `{"value":15}`},
		},
		{
			sql = `SELECT x, y FROM (SELECT a, b FROM _) AS t(x, y) ORDER BY x`,
			doc = `[{"a":2,"b":"two"},{"a":1,"b":"one"}]`,
			want = {`{"x":1,"y":"one"}`, `{"x":2,"y":"two"}`},
		},
		{
			sql = `SELECT item.v FROM ~sql('SELECT v FROM _ ORDER BY v DESC') AS t(item)`,
			doc = `[{"v":10},{"v":20}]`,
			want = {`{"v":20}`, `{"v":10}`},
			copts = {embed = &reg},
		},
	})

	// 4. Plan.embeds populated.
	{
		p, cerr := sql.compile(`SELECT * FROM ~sql('SELECT id FROM input')`, {embed = &reg})
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p)
		testing.expect_value(t, len(p.plan.embeds), 1)
		if len(p.plan.embeds) == 1 {
			testing.expect_value(t, p.plan.embeds[0].lang, query.Embed_Lang.Sql)
			testing.expect_value(t, p.plan.embeds[0].role, query.Embed_Role.Table)
		}
	}
}

@(test)
sql_date_toolkit_intervals_and_temporal_compare :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_sql_cases(t, []Sql_Case{
		// INTERVAL literals + date/ts +/- INTERVAL + DATE_ADD/DATE_SUB + month-end clamping.
		{
			sql = `SELECT CAST('2026-01-31' AS DATE) + INTERVAL '1 month' AS m1, CAST('2024-02-29' AS DATE) + INTERVAL '1 year' AS y1, CAST('2026-01-10' AS DATE) - INTERVAL 3 DAY AS d1, CAST('2026-01-10T10:00:00Z' AS TIMESTAMPTZ) + INTERVAL '2 hours' AS ts1, DATE_ADD('2026-01-01', INTERVAL '1 week') AS da, DATE_SUB('2026-01-15', INTERVAL '5 days') AS ds, DATE_ADD('2026-01-01', 4) AS dai, DATE_SUB('2026-01-10', 4) AS dsi, CAST('2026-01-01' AS DATE) + 5 AS di, 5 + CAST('2026-01-01' AS DATE) AS id, CAST('2026-01-10' AS DATE) - 3 AS dm, CAST('2026-01-10' AS DATE) - CAST('2026-01-01' AS DATE) AS dd, CAST('2026-01-01T01:00:00Z' AS TIMESTAMPTZ) - CAST('2026-01-01T00:00:00Z' AS TIMESTAMPTZ) AS tsdiff FROM input`,
			doc = `[{}]`,
			want = {`{"m1":"2026-02-28","y1":"2025-02-28","d1":"2026-01-07","ts1":"2026-01-10T12:00:00Z","da":"2026-01-08","ds":"2026-01-10","dai":"2026-01-05","dsi":"2026-01-06","di":"2026-01-06","id":"2026-01-06","dm":"2026-01-07","dd":9,"tsdiff":3600}`},
		},
		// Unary negation on INTERVAL and commutative INTERVAL + date.
		{
			sql = `SELECT '2026-03-10' + (-INTERVAL '2 days') AS neg, INTERVAL '3' DAY + '2026-03-10' AS comm FROM input`,
			doc = `[{}]`,
			want = {`{"neg":"2026-03-08","comm":"2026-03-13"}`},
		},
		// STRFTIME `%z` emits ±HHMM without colon; DATE_DIFF uses civil offsets for day/week/month/year.
		{
			sql = `SELECT STRFTIME('2026-03-15T14:05:09+05:30', '%Y-%m-%d %z') AS sfp, STRFTIME('2026-03-15T14:05:09-04:00', '%z') AS sfn, STRFTIME('2026-03-15T14:05:09Z', '%z') AS sfz, DATE_DIFF('day', '2026-01-01T23:30:00+02:00', '2026-01-02T00:30:00+02:00') AS dday, DATE_DIFF('month', '2026-01-31T23:30:00+02:00', '2026-02-01T00:30:00+02:00') AS dmo, DATE_DIFF('year', '2025-12-31T23:30:00+02:00', '2026-01-01T00:30:00+02:00') AS dyr, DATE_DIFF('hour', '2026-01-01T23:30:00+02:00', '2026-01-02T00:30:00+02:00') AS dhr FROM input`,
			doc = `[{}]`,
			want = {`{"sfp":"2026-03-15 +0530","sfn":"-0400","sfz":"+0000","dday":1,"dmo":1,"dyr":1,"dhr":1}`},
		},
		// Date_Kind-tagged timestamps compare by instant; untagged strings stay lexicographic.
		{
			sql = `SELECT CAST('2026-01-01T00:00:00Z' AS TIMESTAMPTZ) = CAST('2026-01-01T01:00:00+01:00' AS TIMESTAMPTZ) AS eq_ts, CAST('2026-01-01T02:00:00+05:00' AS TIMESTAMPTZ) < CAST('2026-01-01T00:00:00Z' AS TIMESTAMPTZ) AS lt_ts, '2026-01-01T02:00:00+05:00' < '2026-01-01T00:00:00Z' AS lt_lex FROM input`,
			doc = `[{}]`,
			want = {`{"eq_ts":true,"lt_ts":true,"lt_lex":false}`},
		},
		// Standard SQL DATE / TIME / TIMESTAMP / TIMESTAMPTZ typed literals alongside DATE() calls and column names.
		{
			sql = `SELECT DATE '2020-01-01' AS d, TIMESTAMP '2020-01-01 10:00:00' AS t, TIMESTAMP '2020-01-01T10:00:00Z' AS tz, TIME '08:30:00' AS tm, TIMESTAMPTZ '2020-01-01 10:00:00' AS tz2, TIMESTAMP WITH TIME ZONE '2020-01-01 10:00:00' AS tz3, TIMESTAMP WITHOUT TIME ZONE '2020-01-01 10:00:00' AS nt, DATE '2020-01-01' + INTERVAL '1 day' AS d_next, DATE '2020-01-10' - DATE '2020-01-01' AS d_diff, DATE('2020-01-01T12:00:00Z') AS fn_d, date, timestamp FROM input`,
			doc = `[{"date":"dcol","timestamp":"tcol"}]`,
			want = {`{"d":"2020-01-01","t":"2020-01-01T10:00:00","tz":"2020-01-01T10:00:00Z","tm":"08:30:00","tz2":"2020-01-01T10:00:00Z","tz3":"2020-01-01T10:00:00Z","nt":"2020-01-01T10:00:00","d_next":"2020-01-02","d_diff":9,"fn_d":"2020-01-01","date":"dcol","timestamp":"tcol"}`},
		},
	})

	for bad in ([?]string{
		`SELECT DATE 'not-a-date'`,
		`SELECT TIMESTAMP 'bogus'`,
		`SELECT TIME '99:99:99'`,
	}) {
		p, cerr := sql.compile(bad)
		testing.expectf(t, cerr.kind == .Syntax, "expected syntax error for %s, got %v", bad, cerr.kind)
		if p != nil { sql.destroy_program(p) }
	}
}

@(test)
sql_filter_bare_column_and_pivot_filter :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_sql_cases(t, []Sql_Case{
		// Bare boolean and numeric column predicates inside aggregate FILTER.
		{
			sql  = `SELECT COUNT(*) FILTER (WHERE b) AS c FROM _`,
			doc  = `[{"b":true},{"b":false}]`,
			want = {`{"c":1}`},
		},
		{
			sql  = `SELECT SUM(i) FILTER (WHERE b) AS s FROM _`,
			doc  = `[{"b":true,"i":5},{"b":false,"i":7}]`,
			want = {`{"s":5}`},
		},
		{
			sql  = `SELECT COUNT(*) FILTER (WHERE i) AS c FROM _`,
			doc  = `[{"i":5},{"i":0},{"i":7}]`,
			want = {`{"c":2}`},
		},
		{
			sql  = `SELECT COUNT(*) FILTER (WHERE i) OVER () AS c FROM _`,
			doc  = `[{"i":5},{"i":0},{"i":7}]`,
			want = {`{"c":2}`, `{"c":2}`, `{"c":2}`},
		},
		// PIVOT with FILTER resolves filter predicates and excludes filter columns from implicit GROUP BY.
		{
			sql  = `SELECT * FROM (SELECT s, i FROM _) PIVOT (SUM(i) FILTER (WHERE i > 0) FOR s IN ('a','b'))`,
			doc  = `[{"s":"a","i":1},{"s":"a","i":2},{"s":"b","i":-1},{"s":"b","i":3}]`,
			want = {`{"a":3,"b":3}`},
		},
		{
			sql  = `SELECT * FROM (SELECT s, i, b FROM _) PIVOT (SUM(i) FILTER (WHERE b) FOR s IN ('a','b'))`,
			doc  = `[{"s":"a","i":1,"b":true},{"s":"a","i":2,"b":false},{"s":"b","i":3,"b":true},{"s":"b","i":4,"b":false}]`,
			want = {`{"a":1,"b":3}`},
		},
	})
}
