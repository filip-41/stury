package sql_tests

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/json"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:stury"
import "stury:testkit"

@(test)
sql_limits_and_compile_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Flat left-deep chained expressions (additive, AND, postfix) hit `.Depth` cleanly, never stack overflow.
	Depth_Case :: struct {
		prefix, repeat_part, suffix: string,
		count:                       int,
	}
	for dc in ([?]Depth_Case{
		{"SELECT 1", " + 1", " FROM _", 600},
		{"SELECT a FROM _ WHERE a = 1", " AND a = 1", "", 600},
		{"SELECT a", ".b", " FROM _", 400},
	}) {
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, dc.prefix)
		for _ in 0 ..< dc.count { strings.write_string(&sb, dc.repeat_part) }
		strings.write_string(&sb, dc.suffix)
		expect_sql_compile_err(t, {strings.to_string(sb)}, .Depth)
	}

	// Step budget & cancellation enforced in joins, ORDER BY comparator, LIKE backtracking, and unnest/loops.
	{
		arr_sb := strings.builder_make()
		defer strings.builder_destroy(&arr_sb)
		strings.write_byte(&arr_sb, '[')
		for i in 0 ..< 40 {
			if i > 0 { strings.write_byte(&arr_sb, ',') }
			strings.write_string(&arr_sb, `{"id":`)
			strings.write_int(&arr_sb, 40 - i)
			strings.write_byte(&arr_sb, '}')
		}
		strings.write_byte(&arr_sb, ']')
		arr40 := strings.to_string(arr_sb)

		like_sql := strings.concatenate({"SELECT s LIKE '", "%a%a%a%a%a%a%a%a%a%a%a%a%b", "' AS m FROM _"})
		defer delete(like_sql)
		big_s := strings.repeat("a", 2000)
		defer delete(big_s)
		like_doc := strings.concatenate({`[{"s":"`, big_s, `"}]`})
		defer delete(like_doc)
		cancel_flag := u32(1)

		expect_sql_cases(t, []Sql_Case{
			{sql = `SELECT a.id FROM _ a CROSS JOIN r b`, doc = arr40, aux_names = {"r"}, aux_jsons = {arr40}, budget = {steps = 50}, want_end = .Exceeded},
			{sql = `SELECT id FROM _ ORDER BY id`, doc = arr40, budget = {steps = 120}, want_end = .Exceeded},
			{sql = like_sql, doc = like_doc, budget = {steps = 10}, want_end = .Exceeded},
			{sql = `SELECT id FROM _`, doc = arr40, cancel = &cancel_flag, want_end = .Exceeded},
		})
	}

	// Embedded `~sql(...)` compile error messages survive `destroy_program` (zero UAF under ASan):
	// static rodata messages stay zero-alloc (`!message_owned`), dynamic messages stay caller-owned (`message_owned`).
	reg := stury.embed_registry()
	{
		p, cerr := sql.compile(`SELECT * FROM ~sql('SELECT FROM')`, {embed = &reg})
		defer query.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, p == nil)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.Syntax)
		testing.expect(t, !cerr.message_owned)
		testing.expect(t, len(cerr.message) > 0)
	}
	{
		p, cerr := sql.compile(`SELECT * FROM ~sql('SELECT no_such_fn(1)')`, {embed = &reg})
		defer query.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, p == nil)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.Semantic)
		testing.expect(t, cerr.message_owned)
		testing.expect_value(t, cerr.message, "unknown SQL function 'no_such_fn'")
	}

	// `sql -> ~sql` forwards `--with` / URI aux tables and `$param`s into nested `~sql(...)`.
	expect_sql_cases(t, []Sql_Case{
		{
			sql = `SELECT id, ~sql('SELECT name FROM users WHERE id = $uid') AS uname FROM input ORDER BY id`,
			doc = `[{"id":1},{"id":2}]`,
			want = {`{"id":1,"uname":{"name":"ada"}}`, `{"id":2,"uname":{"name":"ada"}}`},
			copts = {aux_names = {"users"}, visible_vars = {"uid"}, embed = &reg},
			aux_names = {"users"},
			aux_jsons = {`[{"id":10,"name":"ada"},{"id":20,"name":"grace"}]`},
			params_names = {"uid"},
			params_jsons = {`10`},
		},
		{
			sql = `SELECT s.name FROM ~sql('SELECT name FROM users ORDER BY id') AS s`,
			doc = `[{}]`,
			want = {`{"name":"ada"}`, `{"name":"grace"}`},
			copts = {aux_names = {"users"}, embed = &reg},
			aux_names = {"users"},
			aux_jsons = {`[{"id":10,"name":"ada"},{"id":20,"name":"grace"}]`},
		},
	})
}

@(test)
sql_joins_having_lateral_and_unnest :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Reject RIGHT/FULL with UNNEST or LATERAL, and non-LATERAL outer alias.
	expect_sql_compile_err(t, {
		`SELECT * FROM _ o RIGHT JOIN UNNEST(o.tags) AS t ON TRUE`,
		`SELECT * FROM _ o FULL JOIN UNNEST(o.tags) AS t ON TRUE`,
		`SELECT * FROM _ o RIGHT JOIN LATERAL (SELECT 1 AS x) AS l ON TRUE`,
		`SELECT * FROM _ o FULL JOIN LATERAL (SELECT 1 AS x) AS l ON TRUE`,
		`SELECT * FROM _ o JOIN (SELECT o.id AS x FROM _) AS s ON s.x = o.id`,
	}, .Semantic)

	expect_sql_compile_err(t, {
		`WITH a AS (SELECT 1), a AS (SELECT 2) SELECT * FROM a`,
		`WITH RECURSIVE r AS (SELECT 1 FROM r) SELECT * FROM r`,
		`SELECT id FROM _ ORDER BY 0`,
		`SELECT id FROM _ ORDER BY 5`,
		`SELECT * FROM _ a LEFT RIGHT JOIN _ b ON a.id = b.id`,
	}, any_error = true)

	data := `[{"id":1,"tags":["go","rust"]},{"id":2,"tags":["py"]},{"id":3,"tags":[]}]`
	expect_sql_cases(t, []Sql_Case{
		// SEMI / ANTI JOIN UNNEST and LATERAL.
		{sql = `SELECT o.id FROM _ o SEMI JOIN UNNEST(o.tags) AS t ON t = 'rust' ORDER BY o.id`, doc = data, want = {`{"id":1}`}},
		{sql = `SELECT o.id FROM _ o ANTI JOIN UNNEST(o.tags) AS t ON t = 'rust' ORDER BY o.id`, doc = data, want = {`{"id":2}`, `{"id":3}`}},
		{sql = `SELECT o.id FROM _ o SEMI JOIN LATERAL (SELECT tag FROM UNNEST(o.tags) AS t(tag) WHERE tag = 'go') AS l ON TRUE ORDER BY o.id`, doc = data, want = {`{"id":1}`}},
		{sql = `SELECT o.id FROM _ o ANTI JOIN LATERAL (SELECT tag FROM UNNEST(o.tags) AS t(tag) WHERE tag = 'go') AS l ON TRUE ORDER BY o.id`, doc = data, want = {`{"id":2}`, `{"id":3}`}},
		// 3-table join does not leak stale tuple[2] across iterations into USING/ON.
		{
			sql = `SELECT a.id, b.tag, c.flag FROM _ a LEFT JOIN b USING (id) LEFT JOIN c ON b.tag = c.tag ORDER BY a.id`,
			doc = `[{"id":1},{"id":2}]`,
			want = {`{"id":1,"tag":"x","flag":true}`, `{"id":2,"tag":null,"flag":null}`},
			aux_names = {"b", "c"},
			aux_jsons = {`[{"id":1,"tag":"x"}]`, `[{"tag":"x","flag":true}]`},
		},
		// Multiple `.Main` references with different `tbl.path` and array unwrapping in CTE/self-join.
		{
			sql = `WITH u AS (SELECT id, name FROM input.users) SELECT u.name, o.amt FROM u JOIN input.orders AS o ON u.id = o.uid ORDER BY o.amt`,
			doc = `{"users":[{"id":1,"name":"ada"},{"id":2,"name":"bob"}],"orders":[{"uid":1,"amt":50},{"uid":2,"amt":90}]}`,
			want = {`{"name":"ada","amt":50}`, `{"name":"bob","amt":90}`},
		},
		// HAVING runs BEFORE SELECT (excluded groups and 0-row aggregate never trigger SELECT divide-by-zero).
		{sql = `SELECT k, SUM(a) / COUNT(b) AS ratio FROM _ GROUP BY k HAVING COUNT(b) > 0 ORDER BY k`, doc = `[{"k":"bad","a":10,"b":null},{"k":"ok","a":20,"b":1},{"k":"ok","a":10,"b":2}]`, want = {`{"k":"ok","ratio":15}`}},
		{sql = `SELECT SUM(a) / COUNT(b) AS ratio FROM _ HAVING COUNT(b) > 0`, doc = `[]`, want = {}},
		{sql = `SELECT k, COUNT(b) AS cnt, SUM(a) / COUNT(b) AS ratio FROM _ GROUP BY k HAVING cnt > 0 ORDER BY k`, doc = `[{"k":"bad","a":10,"b":null},{"k":"ok","a":12,"b":1}]`, want = {`{"k":"ok","cnt":1,"ratio":12}`}},
		// LATERAL derived table preserves `AS t(col1, col2)` column aliases.
		{
			sql = `SELECT o.id, l.first_sku, l.top_price FROM _ o CROSS JOIN LATERAL (SELECT it.sku, it.p FROM UNNEST(o.items) AS it ORDER BY it.p DESC LIMIT 1) AS l(first_sku, top_price) ORDER BY o.id`,
			doc = `[{"id":1,"items":[{"sku":"A","p":5},{"sku":"B","p":25}]}]`,
			want = {`{"id":1,"first_sku":"B","top_price":25}`},
		},
		// UNNEST edge cases (top-level array unwrap, scalar UNNEST in SELECT *, unaliased `unnest`).
		{sql = `SELECT t FROM UNNEST(tags) AS t ORDER BY t`, doc = `[{"tags":["b","a"]},{"tags":["c"]}]`, want = {`{"t":"a"}`, `{"t":"b"}`, `{"t":"c"}`}},
		{sql = `SELECT * FROM _ o, UNNEST(o.tags) AS tag ORDER BY o.id, tag`, doc = `[{"id":1,"tags":["x","y"]}]`, want = {`{"id":1,"tags":["x","y"],"tag":"x"}`, `{"id":1,"tags":["x","y"],"tag":"y"}`}},
		{sql = `SELECT o.id, unnest FROM _ o, UNNEST(o.tags) ORDER BY o.id, unnest`, doc = `[{"id":1,"tags":["k","m"]}]`, want = {`{"id":1,"unnest":"k"}`, `{"id":1,"unnest":"m"}`}},
		// Nested LATERAL preserves grandparent alias `o`.
		{
			sql = `SELECT o.id, l2.pair FROM _ o CROSS JOIN LATERAL (SELECT it.k FROM UNNEST(o.items) AS it) AS l1 CROSS JOIN LATERAL (SELECT o.id || ':' || l1.k AS pair) AS l2 ORDER BY l2.pair`,
			doc = `[{"id":1,"items":[{"k":"a"},{"k":"b"}]}]`,
			want = {`{"id":1,"pair":"1:a"}`, `{"id":1,"pair":"1:b"}`},
		},
		// `IS NULL` / `IS TRUE` binds looser than `=` / `IN` / `LIKE`.
		{sql = `SELECT (a = 1) IS TRUE AS e1, a = 1 IS TRUE AS e2, a = b IS NULL AS e3 FROM _`, doc = `[{"a":1,"b":null}]`, want = {`{"e1":true,"e2":true,"e3":true}`}},
		// Subquery `WITH` extends outer `WITH` CTEs.
		{sql = `WITH base AS (SELECT id FROM _) SELECT * FROM (WITH doubled AS (SELECT id * 2 AS d FROM base) SELECT d FROM doubled) AS s ORDER BY d`, doc = `[{"id":2},{"id":1}]`, want = {`{"d":2}`, `{"d":4}`}},
	})
}

@(test)
sql_nan_math_dates_groupby_and_detach :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// NaN consistency (YAML `.nan` `.Node` + computed `CAST('-NaN' AS FLOAT)` `.Double`) across `=`, `!=`, `<`,
	// `GROUP BY`, `SELECT DISTINCT`, `COUNT(DISTINCT)`, and order-independent `MIN`/`MAX`.
	{
		yaml_src := "- k: 1\n  x: .nan\n- k: 2\n  x: .NaN\n- k: 3\n  x: 5\n"
		ydoc, yerr := yaml.build(transmute([]u8)yaml_src, .Yaml_1_2)
		testing.expect(t, yerr == nil)
		defer tape.destroy_document(&ydoc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		yroot, yst := query.document_value(&h, ydoc, owned = false)
		testing.expect_value(t, yst, query.Status.Ok)
		defer query.release(&h, yroot)

		p_cmp, c1 := sql.compile(`SELECT k, x = x AS eq_self, x != 1 AS ne_one, x < 10 AS lt_ten FROM _ ORDER BY k`)
		defer query.destroy_compile_error(&c1)
		testing.expect_value(t, c1.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p_cmp)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)
		testing.expect_value(t, eval_sql(p_cmp, &h, yroot, collect_cb, &col), query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 3)
		if len(col.rows) == 3 {
			testing.expect_value(t, col.rows[0], `{"k":1,"eq_self":false,"ne_one":true,"lt_ten":null}`)
			testing.expect_value(t, col.rows[1], `{"k":2,"eq_self":false,"ne_one":true,"lt_ten":null}`)
			testing.expect_value(t, col.rows[2], `{"k":3,"eq_self":true,"ne_one":true,"lt_ten":true}`)
		}

		// GROUP BY groups `.nan` and `-.nan` into ONE group, COUNT(DISTINCT x) == 2, order-independent MAX.
		p_grp, c2 := sql.compile(`SELECT COUNT(DISTINCT x) AS dist_n, MAX(x) AS mx FROM _`)
		defer query.destroy_compile_error(&c2)
		testing.expect_value(t, c2.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p_grp)
		for ysrc in ([?]string{yaml_src, "- x: 5\n- x: .nan\n"}) {
			yd, ye := yaml.build(transmute([]u8)ysrc, .Yaml_1_2)
			testing.expect(t, ye == nil)
			defer tape.destroy_document(&yd)
			yr, _ := query.document_value(&h, yd, owned = false)
			defer query.release(&h, yr)
			c := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&c)
			testing.expect_value(t, eval_sql(p_grp, &h, yr, collect_cb, &c), query.Run_End.Done)
			testing.expect_value(t, len(c.rows), 1)
			if len(c.rows) == 1 {
				testing.expect_value(t, c.rows[0], `{"dist_n":2,"mx":5}`)
			}
		}
	}

	// `min(i64)`, big-int literals, `ABS(min(i64))`, checked float-to-int `CAST`, `CAST(NaN AS BOOL)`, `%`/`MOD`,
	// positional GROUP BY 1, alias GROUP BY, REPLACE + spell-backed ISO-8601 dates.
	expect_sql_cases(t, []Sql_Case{
		{
			sql = `SELECT -9223372036854775808 AS min_i, ABS(-9223372036854775808) AS abs_min, 99999999999999999999 + 1 AS big_sum, TRY_CAST(1e30 AS INT) AS big_c, TRY_CAST(CAST('NaN' AS FLOAT) AS BOOL) AS nan_b, (-7) % 3 AS m1, MOD(-7, 3) AS m2, 5.5 % 2.0 AS mf`,
			doc = `null`,
			want = {`{"min_i":-9223372036854775808,"abs_min":9223372036854775808,"big_sum":100000000000000000000,"big_c":null,"nan_b":null,"m1":-1,"m2":-1,"mf":1.5}`},
		},
		{sql = `SELECT CAST(1e30 AS INT)`, doc = `null`, want_end = .Failed},
		{sql = `SELECT CAST(CAST('NaN' AS FLOAT) AS BOOL)`, doc = `null`, want_end = .Failed},
		{sql = `SELECT COUNT(DISTINCT CASE WHEN k = 1 THEN CAST('NaN' AS FLOAT) ELSE CAST('-NaN' AS FLOAT) END) AS n FROM _`, doc = `[{"k":1},{"k":2}]`, want = {`{"n":1}`}},
		{sql = `SELECT LOWER(dept) AS d, COUNT(*) AS n FROM _ GROUP BY 1 ORDER BY d`, doc = `[{"dept":"Eng"},{"dept":"eng"},{"dept":"Ops"}]`, want = {`{"d":"eng","n":2}`, `{"d":"ops","n":1}`}},
		{sql = `SELECT dept AS d, COUNT(*) AS n FROM _ GROUP BY d ORDER BY d`, doc = `[{"dept":"a"},{"dept":"b"},{"dept":"a"}]`, want = {`{"d":"a","n":2}`, `{"d":"b","n":1}`}},
		{
			sql = `SELECT REPLACE('a-b-a', 'a', 'xyz') AS r, EPOCH_SECONDS('2024-03-01T02:00:00+02:00') AS ep, TO_TIMESTAMP(EPOCH_SECONDS('2024-03-01T02:00:00+02:00')) AS ts`,
			doc = `null`,
			want = {`{"r":"xyz-b-xyz","ep":1709251200,"ts":"2024-03-01T00:00:00Z"}`},
		},
		{sql = `SELECT EPOCH_SECONDS('2024-02-31') AS bad`, doc = `null`, want_end = .Failed},
		{sql = `SELECT DATE_TRUNC('month', '2024-02-31') AS bad`, doc = `null`, want_end = .Failed},
	})

	// GROUP BY validation.
	expect_sql_compile_err(t, {
		`SELECT dept, name, COUNT(*) FROM _ GROUP BY dept`,
		`SELECT * FROM _ GROUP BY dept`,
		`SELECT dept, COUNT(*) AS c FROM _ GROUP BY c`,
		`SELECT dept, COUNT(*) FROM _ GROUP BY dept HAVING age > 10`,
		`SELECT dept, COUNT(*) FROM _ GROUP BY dept ORDER BY age`,
		`SELECT dept FROM _ GROUP BY 0`,
		`SELECT dept FROM _ GROUP BY 5`,
	}, .Semantic)

	// Partial-document demand & pipeline detach.
	{
		reg := stury.embed_registry()
		p_ex, cex := sql.compile(`SELECT id FROM _ WHERE ~jq('.', payload) IS NOT NULL`, {embed = &reg})
		defer query.destroy_compile_error(&cex)
		testing.expect_value(t, cex.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p_ex)
		testing.expect_value(t, p_ex.plan.main.mode, query.Demand_Mode.Partial)
		has_payload := false
		for dp in p_ex.plan.main.paths {
			if len(dp.steps) == 1 {
				if nm, ok := dp.steps[0].(tape.Name); ok && string(nm) == "payload" { has_payload = true }
			}
		}
		testing.expect(t, has_payload)

		Partial_Case :: struct {
			sql, src: string,
			framing:  engine.Framing,
			want:     []string,
		}
		for pc in ([?]Partial_Case{
			{`SELECT a, COUNT(*) AS n FROM ~jq('.items[]') GROUP BY a ORDER BY a`, `{"unused":123,"items":[{"a":"x","drop":1},{"a":"y","drop":2},{"a":"x","drop":3}]}`, .Single, {`{"a":"x","n":2}`, `{"a":"y","n":1}`}},
			{`SELECT arr[-1] AS last FROM _ ORDER BY last`, "{\"arr\":[10,30],\"drop\":\"big\"}\n{\"arr\":[20,15],\"drop\":\"big2\"}\n", .Lines, {`{"last":15}`, `{"last":30}`}},
			{`SELECT o.id, it.sku, COUNT(*) AS n FROM _ o, UNNEST(o.items) AS it GROUP BY o.id, it.sku ORDER BY o.id, it.sku`, "{\"id\":1,\"unused\":99,\"items\":[{\"sku\":\"A\",\"extra\":1},{\"sku\":\"A\",\"extra\":2},{\"sku\":\"B\",\"extra\":3}]}\n", .Lines, {`{"id":1,"sku":"A","n":2}`, `{"id":1,"sku":"B","n":1}`}},
		}) {
			p, cerr := sql.compile(pc.sql, {embed = &reg})
			defer query.destroy_compile_error(&cerr)
			testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
			if cerr.kind != .None { continue }
			defer sql.destroy_program(p)

			col := make([dynamic]string)
			defer { for s in col { delete(s) }; delete(col) }
			emit_json :: proc(ctx: rawptr, b: []u8) -> bool {
				c := (^([dynamic]string))(ctx)
				append(c, strings.clone(string(b)))
				return true
			}
			sres := stury.sql_eval(p, transmute([]u8)pc.src, json.Spec.Json, emit_json, &col, {framing = pc.framing})
			defer stury.query_result_destroy(&sres)
			testing.expect_value(t, sres.err, stury.Query_Error.None)
			testing.expect_value(t, len(col), len(pc.want))
			for i in 0 ..< min(len(col), len(pc.want)) { testing.expect_value(t, col[i], pc.want[i]) }
		}
	}

	// `shared_join_cache_build` skips caching when right equi-key uses `$param`.
	{
		p, cerr := sql.compile(`SELECT o.id, u.name FROM _ o JOIN users u ON o.k = u.k + $off`, {aux_names = {"users"}, visible_vars = {"off"}})
		defer query.destroy_compile_error(&cerr)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p)
		dummy_loader :: proc(_: rawptr, _: ^query.Heap, _: runtime.Allocator) -> ([]sql.Aux_Table, bool) { return nil, true }
		cache, cend := sql.shared_join_cache_build(p, dummy_loader, nil)
		testing.expect_value(t, cend, query.Run_End.Done)
		testing.expect(t, cache == nil)
	}
}

@(test)
sql_spine_demand_atomic_taint_and_semantics :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Spine-existence demand for COUNT(*) / SELECT 1 over arrays, nested paths, aux tables, URIs, and table embeds.
	{
		p_arr, c1 := sql.compile(`SELECT COUNT(*) AS n FROM _`)
		defer query.destroy_compile_error(&c1); defer sql.destroy_program(p_arr)
		testing.expect_value(t, c1.kind, query.Compile_Error_Kind.None)
		testing.expect(t, p_arr.doc_plan.main.mode != .None)
		testing.expect_value(t, p_arr.plan.main.mode, query.Demand_Mode.None)

		p_lit, c2 := sql.compile(`SELECT 1 + 2 AS s`)
		defer query.destroy_compile_error(&c2); defer sql.destroy_program(p_lit)
		testing.expect_value(t, c2.kind, query.Compile_Error_Kind.None)
		testing.expect_value(t, p_lit.plan.main.mode, query.Demand_Mode.None)
		testing.expect_value(t, p_lit.doc_plan.main.mode, query.Demand_Mode.None)

		p_nested, c3 := sql.compile(`SELECT COUNT(*) AS n FROM input.items`)
		defer query.destroy_compile_error(&c3); defer sql.destroy_program(p_nested)
		testing.expect_value(t, c3.kind, query.Compile_Error_Kind.None)
		testing.expect_value(t, p_nested.doc_plan.main.mode, query.Demand_Mode.Partial)
		testing.expect_value(t, p_nested.plan.main.mode, query.Demand_Mode.Whole)

		p_aux, c4 := sql.compile(`SELECT COUNT(*) AS n FROM users`, {aux_names = {"users"}})
		defer query.destroy_compile_error(&c4); defer sql.destroy_program(p_aux)
		testing.expect_value(t, c4.kind, query.Compile_Error_Kind.None)
		testing.expect_value(t, len(p_aux.plan.aux), 1)
		if len(p_aux.plan.aux) == 1 { testing.expect(t, p_aux.plan.aux[0].demand.mode != .None) }

		p_nd, c5 := sql.compile(`SELECT x FROM _.items`)
		defer query.destroy_compile_error(&c5); defer sql.destroy_program(p_nd)
		testing.expect_value(t, c5.kind, query.Compile_Error_Kind.None)
		testing.expect_value(t, p_nd.plan.main.mode, query.Demand_Mode.Partial)
		found_items_all_x := false
		for dp in p_nd.plan.main.paths {
			if tape.steps_equal(dp.steps, {tape.Name("items"), tape.All{}, tape.Name("x")}) { found_items_all_x = true }
		}
		testing.expect(t, found_items_all_x)

		reg := stury.embed_registry()
		p_facts, c6 := sql.compile(`SELECT ~jq('.@comment', COALESCE(a, b)) FROM _`, {embed = &reg})
		defer query.destroy_compile_error(&c6); defer sql.destroy_program(p_facts)
		testing.expect_value(t, c6.kind, query.Compile_Error_Kind.None)
		testing.expect(t, p_facts.uses_facts)
		testing.expect(t, p_facts.plan.main.facts)
	}

	// 2. DISTINCT compaction mid-loop budget abort (no double-free/UAF under ASan) + iterative ORDER BY merge sort abort.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '[')
		for i in 0 ..< 32 {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_string(&sb, `{"v":`); strings.write_int(&sb, i % 8)
			strings.write_string(&sb, `,"ord":`); strings.write_int(&sb, 32 - i)
			strings.write_byte(&sb, '}')
		}
		strings.write_byte(&sb, ']')
		arr32 := strings.to_string(sb)

		for budget_steps in ([?]u64{10, 40, 80, 140, 220, 320}) {
			p, cerr := sql.compile(`SELECT DISTINCT v FROM _ ORDER BY v DESC`)
			defer query.destroy_compile_error(&cerr); defer sql.destroy_program(p)
			testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
			h: query.Heap; query.heap_init(&h, context.allocator)
			defer { testing.expect_value(t, query.heap_live(&h), u64(0)); query.heap_destroy(&h) }
			doc, _ := json.build(transmute([]u8)arr32, .Json)
			root, _ := query.document_value(&h, doc, true); defer query.release(&h, root)
			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}; defer destroy_collected(&col)
			end := eval_sql(p, &h, root, collect_cb, &col, nil, {budget = {steps = budget_steps}})
			testing.expect(t, end == .Exceeded || end == .Done)
		}
	}

	// 3-6 & 13: LATERAL, CTE UNNEST, HAVING, GROUP BY alias, SUBSTR/CAST/ABS/ORDINALITY, and W8 Chunk 1 regressions.
	expect_sql_cases(t, []Sql_Case{
		{sql = `SELECT u.id, sub.n FROM _ u CROSS JOIN LATERAL (SELECT COUNT(*) AS n FROM _ m WHERE m.id > u.id) AS sub ORDER BY u.id`, doc = `[{"id":1},{"id":2},{"id":3}]`, want = {`{"id":1,"n":2}`, `{"id":2,"n":1}`, `{"id":3,"n":0}`}},
		{sql = `WITH t AS (SELECT x FROM UNNEST(tags) AS x) SELECT u.id, t.x FROM _ u JOIN t ON t.x = u.want ORDER BY u.id`, doc = `[{"id":1,"want":"b","tags":["a","b"]},{"id":2,"want":"c","tags":["c"]}]`, want = {`{"id":1,"x":"b"}`, `{"id":2,"x":"c"}`}},
		{sql = `SELECT k, SUM(a) / COUNT(b) AS ratio FROM _ GROUP BY k HAVING COUNT(b) > 0 AND ratio > 10 ORDER BY k`, doc = `[{"k":"zero","a":10,"b":null},{"k":"small","a":5,"b":1},{"k":"big","a":30,"b":1},{"k":"big","a":10,"b":1}]`, want = {`{"k":"big","ratio":20}`}},
		{sql = `SELECT a AS b, b AS c, COUNT(*) AS n FROM _ GROUP BY a, b ORDER BY b, c`, doc = `[{"a":1,"b":10},{"a":1,"b":20},{"a":1,"b":10}]`, want = {`{"b":1,"c":10,"n":2}`, `{"b":1,"c":20,"n":1}`}},
		{sql = `SELECT 1 AS k FROM _ HAVING FALSE`, doc = `[{"a":1},{"a":2}]`, want = {}},
		{sql = `SELECT 1 AS k FROM _ HAVING TRUE`, doc = `[{"a":1},{"a":2}]`, want = {`{"k":1}`}},
		{sql = `SELECT 1 AS k FROM _ HAVING TRUE`, doc = `[]`, want = {`{"k":1}`}},
		{sql = `SELECT SUBSTR('abc', 0) AS s0, SUBSTR('abc', -4) AS sm4, SUBSTR('abc', -4, 2) AS sm4_2, SUBSTR('abc', 0, 2) AS s0_2, SUBSTR('abc', -5, 2) AS sm5_2`, doc = `null`, want = {`{"s0":"abc","sm4":"abc","sm4_2":"a","s0_2":"a","sm5_2":""}`}},
		{sql = `SELECT CAST(9223372036854775808 AS INT)`, doc = `null`, want_end = .Failed},
		{sql = `SELECT CAST(-9223372036854775809 AS INT)`, doc = `null`, want_end = .Failed},
		{sql = `SELECT CAST('-9223372036854775809' AS INT)`, doc = `null`, want_end = .Failed},
		{sql = `SELECT TRY_CAST(-9223372036854775809 AS INT) AS a, TRY_CAST('-9223372036854775809' AS INT) AS b, CAST('3.7' AS INT) AS c, -0009223372036854775808 AS min_lz, ROUND(9223372036854775807) AS rmax`, doc = `null`, want = {`{"a":null,"b":null,"c":4,"min_lz":-9223372036854775808,"rmax":9223372036854775807}`}},
		{sql = `SELECT ABS(z) AS az FROM _`, doc = `[{"z":-0.0}]`, want = {`{"az":0}`}},
		{sql = `SELECT UNNEST AS val, ORDINALITY AS ord FROM UNNEST(arr) WITH ORDINALITY ORDER BY ord`, doc = `{"arr":["p","q"]}`, want = {`{"val":"p","ord":1}`, `{"val":"q","ord":2}`}},
		{sql = `SELECT col AS v, pos AS p FROM UNNEST(arr) WITH ORDINALITY AS t(Col, Pos) ORDER BY p`, doc = `{"arr":["x","y"]}`, want = {`{"v":"x","p":1}`, `{"v":"y","p":2}`}},
		{sql = `SELECT MIN(v) AS mn, MAX(v) AS mx FROM _`, doc = `[{"v":10},{"v":"a"},{"v":true},{"v":2}]`, want_end = .Failed},
		{sql = `SELECT MIN(v) AS mn, MAX(v) AS mx FROM _`, doc = `[{"v":"a"},{"v":true},{"v":2},{"v":10}]`, want_end = .Failed},
		{sql = `SELECT * FROM _`, doc = `[null]`, want = {`{"value":null}`}},
		{sql = `SELECT *, 1 AS k FROM _`, doc = `[null]`, want = {`{"value":null,"k":1}`}},
		{sql = `WITH RECURSIVE r AS (SELECT 1 AS n UNION ALL SELECT n + 1 FROM r WHERE n < 10) SELECT n FROM r LIMIT 3`, doc = `null`, want = {`{"n":1}`, `{"n":2}`, `{"n":3}`}},
		{sql = `SELECT COUNT(*) FILTER (WHERE a > 1) AS n FROM _`, doc = `[{"a":1},{"a":2},{"a":3}]`, want = {`{"n":2}`}},
		{sql = `SELECT PERCENTILE_CONT(0.5, v) AS p50 FROM _`, doc = `[{"v":10},{"v":20},{"v":30}]`, want = {`{"p50":20}`}},
		{sql = `SELECT DATE_PART('hour', '2026-01-02T23:30:00+02:00') AS h, DATE_PART('day', '2026-01-02T23:30:00+02:00') AS d, DATE_PART('epoch', '1970-01-01T01:00:00+01:00') AS ep`, doc = `null`, want = {`{"h":23,"d":2,"ep":0}`}},
		{sql = `SELECT ROUND(1e308, 2) AS r, FLOOR(9223372036854775807) AS f, CEIL(9223372036854775807) AS c`, doc = `null`, want = {`{"r":1e+308,"f":9223372036854775807,"c":9223372036854775807}`}},
		{sql = `SELECT * FROM (SELECT 1 AS k, 'a' AS p) PIVOT (COUNT(*) FOR p IN ('k', 'k'))`, doc = `null`, want_end = .Failed},
		{sql = `SELECT * FROM (SELECT 'x' AS k, 'k' AS p, 5 AS v) PIVOT (SUM(v) FOR p IN ('k'))`, doc = `null`, want = {`{"k":"x","k_2":5}`}},
		{sql = `SELECT v, VAR_POP(v) OVER (ORDER BY v) AS vp FROM _ ORDER BY v`, doc = `[{"v":1},{"v":3}]`, want = {`{"v":1,"vp":0}`, `{"v":3,"vp":1}`}},
		{sql = `SELECT QUANTILE(v, 0.5) AS q, MEDIAN(v) AS m FROM _`, doc = `[{"v":1},{"v":2}]`, want = {`{"q":1.5,"m":1.5}`}},
	})

	// Semantic errors: compound GROUP BY alias, HAVING without GROUP BY, blocked_outer, duplicate CTE aliases, no-FROM sub GROUP BY.
	expect_sql_compile_err(t, {
		`SELECT dept AS d, COUNT(*) FROM _ GROUP BY LOWER(d)`,
		`SELECT a FROM _ HAVING TRUE`,
		`SELECT * FROM users JOIN (SELECT users.id AS x FROM orders) AS s ON s.x = users.id`,
		`SELECT * FROM _ a JOIN (SELECT * FROM _ b JOIN (SELECT a.id FROM _ c) AS s2 ON TRUE) AS s1 ON TRUE`,
		`SELECT * FROM _ o, UNNEST(o.tags) AS t JOIN (SELECT t FROM _ x) AS s ON TRUE`,
		`WITH c(a, A) AS (SELECT 1, 2) SELECT * FROM c`,
		`SELECT a, (SELECT b) FROM _ GROUP BY a`,
	}, .Semantic, {aux_names = {"users", "orders"}})

	// 7. Streaming LIMIT returns `.Done`, while caller stop returns `.Stopped`.
	{
		p_lim, cerr := sql.compile(`SELECT id FROM _ LIMIT 2`)
		defer query.destroy_compile_error(&cerr); defer sql.destroy_program(p_lim)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)

		h: query.Heap; query.heap_init(&h, context.allocator)
		defer { testing.expect_value(t, query.heap_live(&h), u64(0)); query.heap_destroy(&h) }
		doc, _ := json.build(transmute([]u8)string(`[{"id":1},{"id":2},{"id":3}]`), .Json)
		root, _ := query.document_value(&h, doc, true); defer query.release(&h, root)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}; defer destroy_collected(&col)
		testing.expect_value(t, eval_sql(p_lim, &h, root, collect_cb, &col), query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)

		Stop_Ctx :: struct { h: ^query.Heap, seen: int }
		sctx := Stop_Ctx{h = &h}
		stop_cb :: proc(d: rawptr, v: query.Value) -> bool {
			c := (^Stop_Ctx)(d)
			query.release(c.h, v)
			c.seen += 1
			return false
		}
		testing.expect_value(t, eval_sql(p_lim, &h, root, stop_cb, &sctx), query.Run_End.Stopped)
		testing.expect_value(t, sctx.seen, 1)
	}

	// 9. Nested LATERAL outer slot demand mapping with 3 outer tables.
	{
		p_lat, c_lat := sql.compile(
			`SELECT a.id, l1.val, b.tag FROM _ a CROSS JOIN LATERAL (SELECT l2.x AS val FROM (SELECT 1) d CROSS JOIN LATERAL (SELECT a.score AS x) l2) l1 JOIN aux_b b ON a.id = b.id`,
			{aux_names = {"aux_b"}},
		)
		defer query.destroy_compile_error(&c_lat); defer sql.destroy_program(p_lat)
		testing.expect_value(t, c_lat.kind, query.Compile_Error_Kind.None)
		has_score := false
		for dp in p_lat.plan.main.paths {
			if tape.steps_equal(dp.steps, {tape.Name("score")}) { has_score = true }
		}
		testing.expect(t, has_score || p_lat.plan.main.mode == .Whole)
	}

	// 10. Negative index `arr[-2]` detachment & missing nested object key detachment.
	{
		p_neg, c_neg := sql.compile(`SELECT arr[-2] AS second_last, meta.missing AS m FROM _ ORDER BY second_last`)
		defer query.destroy_compile_error(&c_neg); defer sql.destroy_program(p_neg)
		testing.expect_value(t, c_neg.kind, query.Compile_Error_Kind.None)

		col := make([dynamic]string)
		defer { for s in col { delete(s) }; delete(col) }
		emit_s :: proc(ctx: rawptr, b: []u8) -> bool {
			append((^([dynamic]string))(ctx), strings.clone(string(b)))
			return true
		}
		nd := "{\"arr\":[10,20,30,40],\"meta\":{\"present\":1},\"drop\":99}\n{\"arr\":[5,15,25],\"meta\":{\"present\":2},\"drop\":88}\n"
		sres := stury.sql_eval(p_neg, transmute([]u8)nd, json.Spec.Json, emit_s, &col, {framing = .Lines})
		defer stury.query_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col), 2)
		if len(col) == 2 {
			testing.expect_value(t, col[0], `{"second_last":15,"m":null}`)
			testing.expect_value(t, col[1], `{"second_last":30,"m":null}`)
		}
	}

	// 11. Atomic taint rollback in `group_table_feed`.
	{
		p_grp, cerr := sql.compile(`SELECT k, COUNT(*) AS n, SUM(v) AS s FROM _ GROUP BY k ORDER BY k`)
		defer query.destroy_compile_error(&cerr); defer sql.destroy_program(p_grp)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)

		h: query.Heap; query.heap_init(&h, context.allocator)
		defer { testing.expect_value(t, query.heap_live(&h), u64(0)); query.heap_destroy(&h) }
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, p_grp, &h), query.Run_End.Done)
		defer sql.run_destroy(&run)

		for rec in ([?]struct{ src: string, want: query.Run_End }{
			{`{"k":"a","v":10}`, .Done},
			{`{"k":"a","v":"oops"}`, .Failed},
			{`{"k":"a","v":5}`, .Done},
		}) {
			d, _ := json.build(transmute([]u8)rec.src, .Json)
			r, _ := query.document_value(&h, d, true); defer query.release(&h, r)
			testing.expect_value(t, sql.run_doc(&run, r, true, nil, nil), rec.want)
		}
		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}; defer destroy_collected(&col)
		testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 { testing.expect_value(t, col.rows[0], `{"k":"a","n":2,"s":15}`) }
	}

	// 12. Reused `sql.Run` error lifetime + `Embed_Var.is_aux`.
	{
		reg := stury.embed_registry()
		p_err, cerr := sql.compile(`SELECT ~jq('error("boom")') AS x FROM _`, {embed = &reg})
		defer query.destroy_compile_error(&cerr); defer sql.destroy_program(p_err)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)

		h: query.Heap; query.heap_init(&h, context.allocator)
		defer { testing.expect_value(t, query.heap_live(&h), u64(0)); query.heap_destroy(&h) }
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, p_err, &h), query.Run_End.Done)
		defer sql.run_destroy(&run)

		d, _ := json.build(transmute([]u8)string(`{"a":1}`), .Json)
		v, _ := query.document_value(&h, d, true); defer query.release(&h, v)
		for _ in 0 ..< 2 {
			testing.expect_value(t, sql.run_doc(&run, v, true, nil, nil), query.Run_End.Failed)
			testing.expect(t, strings.contains(sql.run_error_message(&run), "boom"))
		}

		p_ns, cns := sql.compile(`SELECT name, $x AS param_x FROM x ORDER BY name`, {aux_names = {"x"}, visible_vars = {"x"}})
		defer query.destroy_compile_error(&cns); defer sql.destroy_program(p_ns)
		testing.expect_value(t, cns.kind, query.Compile_Error_Kind.None)
		dx, _ := json.build(transmute([]u8)string(`[{"name":"ada"},{"name":"bob"}]`), .Json)
		vx, _ := query.document_value(&h, dx, true); defer query.release(&h, vx)
		evars := [2]query.Embed_Var{{name = "x", value = vx, is_aux = true}, {name = "x", value = query.int_value(99), is_aux = false}}
		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}; defer destroy_collected(&col)
		testing.expect_value(t, eval_sql(p_ns, &h, query.NULL, collect_cb, &col, nil, {params = evars[:]}), query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"name":"ada","param_x":99}`)
			testing.expect_value(t, col.rows[1], `{"name":"bob","param_x":99}`)
		}
	}

	// 14. Streaming LIMIT stops subsequent `run_doc` calls once satisfied, and failing subquery CTEs leak zero bytes.
	{
		p_lim, c_lim := sql.compile(`SELECT id FROM _ LIMIT 2`)
		defer query.destroy_compile_error(&c_lim); defer sql.destroy_program(p_lim)
		testing.expect_value(t, c_lim.kind, query.Compile_Error_Kind.None)

		h: query.Heap; query.heap_init(&h, context.allocator)
		defer { testing.expect_value(t, query.heap_live(&h), u64(0)); query.heap_destroy(&h) }
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, p_lim, &h), query.Run_End.Done)
		defer sql.run_destroy(&run)

		d1, _ := json.build(transmute([]u8)string(`[{"id":1},{"id":2},{"id":3}]`), .Json)
		v1, _ := query.document_value(&h, d1, true); defer query.release(&h, v1)
		d2, _ := json.build(transmute([]u8)string(`[{"id":4},{"id":5}]`), .Json)
		v2, _ := query.document_value(&h, d2, true); defer query.release(&h, v2)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}; defer destroy_collected(&col)
		testing.expect_value(t, sql.run_doc(&run, v1, false, collect_cb, &col), query.Run_End.Stopped)
		testing.expect(t, run.limit_reached)
		testing.expect_value(t, sql.run_doc(&run, v2, false, collect_cb, &col), query.Run_End.Stopped)
		testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"id":1}`)
			testing.expect_value(t, col.rows[1], `{"id":2}`)
		}

		// Subquery with two local CTEs where CTE #2 fails must release CTE #1 rows and slices with 0 leaks.
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		talloc := mem.tracking_allocator(&track)

		p_cte, c_cte := sql.compile(`SELECT * FROM (WITH c1 AS (SELECT id FROM _), c2 AS (SELECT 1 / 0 AS x FROM c1) SELECT * FROM c2) s`, {}, talloc)
		testing.expect_value(t, c_cte.kind, query.Compile_Error_Kind.None)
		query.destroy_compile_error(&c_cte)

		th: query.Heap; query.heap_init(&th, talloc)
		td, _ := json.build(transmute([]u8)string(`[{"id":1},{"id":2}]`), .Json, {}, talloc)
		tv, _ := query.document_value(&th, td, true)
		tcol := Collected{h = &th, rows = make([dynamic]string, talloc), alloc = talloc}
		testing.expect_value(t, eval_sql(p_cte, &th, tv, collect_cb, &tcol), query.Run_End.Failed)
		destroy_collected(&tcol)
		query.release(&th, tv)
		testing.expect_value(t, query.heap_live(&th), u64(0))
		query.heap_destroy(&th)
		sql.destroy_program(p_cte)
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			"subquery CTE failure leaked: allocs=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
	}

	// Embed compile error caret maps directly onto `lit_tok.lo + cerr.offset`.
	{
		reg: query.Embed_Registry
		reg.providers[.Sql] = sql.embed_provider()
		q := `SELECT ~sql('SELECT @') FROM _`
		p_bad, c_bad := sql.compile(q, {embed = &reg})
		defer query.destroy_compile_error(&c_bad); defer sql.destroy_program(p_bad)
		testing.expect_value(t, c_bad.kind, query.Compile_Error_Kind.Syntax)
		testing.expect_value(t, c_bad.offset, strings.index_byte(q, '@'))
	}
}

@(test)
test_like_round_ordinal_merge_and_join_pushdown_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1-3 & 6: LIKE ESCAPE '%', ROUND NULL propagation, out-of-range array indices, pre_where join pushdown, duplicate explicit alias.
	expect_sql_cases(t, []Sql_Case{
		{
			sql = `SELECT ('a' LIKE 'a%%' ESCAPE '%') AS a_a2, ('' LIKE '%%' ESCAPE '%') AS e_2, ('a%' LIKE 'a%%' ESCAPE '%') AS ap_a2, ('a' LIKE 'a%' ESCAPE '%') AS a_a1, ('a%' LIKE 'a%' ESCAPE '%') AS ap_a1, ('a_' LIKE 'a%_' ESCAPE '%') AS au_au, ('ax' LIKE 'a%_' ESCAPE '%') AS ax_au, ('A%' ILIKE 'a%%' ESCAPE '%') AS il_ap`,
			doc = `null`,
			want = {`{"a_a2":false,"e_2":false,"ap_a2":true,"a_a1":false,"ap_a1":true,"au_au":true,"ax_au":false,"il_ap":true}`},
		},
		{sql = `SELECT ROUND(NULL, 'bad') AS a, ROUND(3.14, NULL) AS b`, doc = `null`, want = {`{"a":null,"b":null}`}},
		{sql = `SELECT ROUND(3.14, 'bad') AS a`, doc = `null`, want_end = .Failed},
		{sql = `SELECT arr[4294967296] AS hi, arr[-4294967296] AS lo FROM _`, doc = `[{"arr":[10,20]}]`, want = {`{"hi":null,"lo":null}`}},
		// Unmatched left row must NOT trigger `1 / 0` from `post_where`.
		{
			sql = `SELECT l.id, r.tag FROM _ l JOIN rhs r ON l.k = r.k WHERE l.v > 0 AND 1 / 0 = 1`,
			doc = `[{"id":1,"k":"miss","v":5}]`,
			want = {},
			aux_names = {"rhs"},
			aux_jsons = {`[{"k":"other","tag":"x"}]`},
		},
		// LEFT JOIN with pure table-0 WHERE pushdown + unmatched left row.
		{
			sql = `SELECT l.id, r.tag FROM _ l LEFT JOIN rhs r ON l.k = r.k WHERE l.v >= 10 ORDER BY l.id`,
			doc = `[{"id":1,"k":"other","v":5},{"id":2,"k":"miss","v":10},{"id":3,"k":"other","v":20}]`,
			want = {`{"id":2,"tag":null}`, `{"id":3,"tag":"x"}`},
			aux_names = {"rhs"},
			aux_jsons = {`[{"k":"other","tag":"x"}]`},
		},
		// Duplicate explicit SELECT alias disambiguates with `_2` instead of silently overwriting.
		{sql = `SELECT a AS x, b AS x FROM _`, doc = `[{"a":1,"b":2}]`, want = {`{"x":1,"x_2":2}`}},
	})

	// 3. 32-bit-safe GROUP BY / ORDER BY ordinals.
	expect_sql_compile_err(t, {`SELECT a FROM _ GROUP BY 4294967297`, `SELECT a FROM _ ORDER BY 4294967297`}, .Semantic)

	// 4. Iterative `sql_group_equal` & `query.copy_to_heap` on deeply nested values (depth 200) across `run_merge_groups`.
	{
		depth :: 200
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"k":`)
		for _ in 0 ..< depth { strings.write_byte(&sb, '[') }
		strings.write_byte(&sb, '1')
		for _ in 0 ..< depth { strings.write_byte(&sb, ']') }
		strings.write_string(&sb, `,"v":10}`)
		deep_row := strings.to_string(sb)

		p, cerr := sql.compile(`SELECT COUNT(*) AS n, SUM(v) AS s, MIN(k) AS mn, MAX(k) AS mx FROM _ GROUP BY k`)
		defer query.destroy_compile_error(&cerr); defer sql.destroy_program(p)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		testing.expect(t, sql.is_parallel_algebraic_group(p))

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		talloc := mem.tracking_allocator(&track)

		h1, h2: query.Heap
		query.heap_init(&h1, talloc, depth = 512)
		query.heap_init(&h2, talloc, depth = 512)
		r1, r2: sql.Run
		testing.expect_value(t, sql.run_init(&r1, p, &h1, nil, {budget = {depth = 512}}), query.Run_End.Done)
		testing.expect_value(t, sql.run_init(&r2, p, &h2, nil, {budget = {depth = 512}}), query.Run_End.Done)

		d1, _ := json.build(transmute([]u8)deep_row, .Json, {budget = {depth = 512}}, talloc)
		v1, _ := query.document_value(&h1, d1, true)
		testing.expect_value(t, sql.run_doc(&r1, v1, true, nil, nil), query.Run_End.Done)
		query.release(&h1, v1)

		d2, _ := json.build(transmute([]u8)deep_row, .Json, {budget = {depth = 512}}, talloc)
		v2, _ := query.document_value(&h2, d2, true)
		testing.expect_value(t, sql.run_doc(&r2, v2, true, nil, nil), query.Run_End.Done)
		query.release(&h2, v2)

		testing.expect_value(t, sql.run_merge_groups(&r1, &r2), query.Run_End.Done)
		col := Collected{h = &h1, rows = make([dynamic]string, talloc), alloc = talloc}
		testing.expect_value(t, sql.run_finish(&r1, collect_cb, &col), query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect(t, strings.contains(col.rows[0], `"n":2`))
			testing.expect(t, strings.contains(col.rows[0], `"s":20`))
		}
		destroy_collected(&col)
		sql.run_destroy(&r2); sql.run_destroy(&r1)
		testing.expect_value(t, query.heap_live(&h1), u64(0))
		testing.expect_value(t, query.heap_live(&h2), u64(0))
		query.heap_destroy(&h1); query.heap_destroy(&h2)
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			"deep merge leaked: allocs=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
	}

	// 5. Nil-guard checks on `run_init` / `eval_where`, and OOM check on `compile` with `nil_allocator`.
	{
		testing.expect_value(t, sql.run_init(nil, nil, nil), query.Run_End.Failed)
		p, cerr := sql.compile(`SELECT a FROM _ WHERE a > 0`)
		defer query.destroy_compile_error(&cerr); defer sql.destroy_program(p)
		matched, wend := sql.eval_where(p, nil, query.NULL)
		testing.expect(t, !matched)
		testing.expect_value(t, wend, query.Run_End.Failed)

		p_oom, c_oom := sql.compile(`SELECT a FROM _ WHERE a > 0`, {}, mem.nil_allocator())
		defer query.destroy_compile_error(&c_oom); defer sql.destroy_program(p_oom)
		testing.expect_value(t, c_oom.kind, query.Compile_Error_Kind.Memory)
	}
}

@(test)
sql_window_subquery_and_recursive_cte_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_sql_cases(t, []Sql_Case{
		// 1. Unused named WINDOW containing an aggregate does not mark query as grouped; referenced one does.
		{sql = `SELECT id FROM _ WINDOW w AS (ORDER BY SUM(v))`, doc = `[{"id":1,"v":10},{"id":2,"v":20}]`, want = {`{"id":1}`, `{"id":2}`}},
		{sql = `SELECT 1 AS c FROM _ WINDOW w AS (ORDER BY SUM(v))`, doc = `[{"id":1,"v":10},{"id":2,"v":20},{"id":3,"v":30}]`, want = {`{"c":1}`, `{"c":1}`, `{"c":1}`}},
		{sql = `SELECT g, ROW_NUMBER() OVER w AS rn FROM _ GROUP BY g WINDOW w AS (ORDER BY SUM(v)) ORDER BY rn`, doc = `[{"g":"a","v":10},{"g":"a","v":20},{"g":"b","v":5}]`, want = {`{"g":"b","rn":1}`, `{"g":"a","rn":2}`}},
		// 2. Correlated subquery inside nested grouped subquery referencing unqualified outer-outer column.
		{
			sql = `SELECT o.id, (SELECT COUNT(*) + (SELECT COUNT(*) FROM UNNEST(tags)) FROM items AS i GROUP BY i.k LIMIT 1) AS total FROM _ AS o`,
			doc = `[{"id":1,"tags":["a","b"]},{"id":2,"tags":["x"]}]`,
			want = {`{"id":1,"total":4}`, `{"id":2,"total":3}`},
			aux_names = {"items"},
			aux_jsons = {`[{"k":1},{"k":1}]`},
		},
		// 3. Non-lateral derived table inside a correlated subquery has its own isolated outer scope.
		{
			sql = `SELECT a.k, (SELECT COUNT(*) FROM (SELECT (SELECT COUNT(*) FROM _ AS t WHERE t.id = u.id) AS c FROM _ AS u) AS d) AS n FROM _ AS a GROUP BY a.k`,
			doc = `[{"k":"x","id":1},{"k":"x","id":2}]`,
			want = {`{"k":"x","n":2}`},
		},
		// 4. Recursive CTE validates column counts when lead branch is empty and a later anchor branch yields rows.
		{sql = `WITH RECURSIVE r AS (SELECT * FROM _ WHERE false UNION ALL SELECT * FROM _ UNION ALL SELECT * FROM r WHERE false) SELECT * FROM r`, doc = `[{"a":1},{"a":2,"b":3}]`, want_end = .Failed},
		{sql = `WITH RECURSIVE r AS (SELECT * FROM _ WHERE false UNION ALL SELECT * FROM _ UNION ALL SELECT * FROM r WHERE false) SELECT * FROM r ORDER BY a`, doc = `[{"a":2},{"a":1}]`, want = {`{"a":1}`, `{"a":2}`}},
	})

	// Unused named WINDOW definitions and correlated ungrouped outer columns inside PIVOT/UNPIVOT/DESCRIBE/SUMMARIZE.
	expect_sql_compile_err(t, {
		`SELECT id FROM _ WINDOW w AS (w)`,
		`SELECT id FROM _ WINDOW w AS (ROWS BETWEEN 1 FOLLOWING AND 1 PRECEDING)`,
		`SELECT id FROM _ WINDOW w AS (ORDER BY ROW_NUMBER() OVER ())`,
		`SELECT a.k, (SELECT COUNT(*) FROM (DESCRIBE UNNEST(a.items))) FROM _ AS a GROUP BY a.k`,
		`SELECT a.k, (SELECT COUNT(*) FROM (SUMMARIZE UNNEST(a.items))) FROM _ AS a GROUP BY a.k`,
		`SELECT a.k, (SELECT COUNT(*) FROM (UNPIVOT UNNEST(a.items) ON x, y)) FROM _ AS a GROUP BY a.k`,
		`SELECT a.k, (SELECT COUNT(*) FROM (PIVOT UNNEST(a.items) ON c USING COUNT(*))) FROM _ AS a GROUP BY a.k`,
	}, .Semantic)
}

@(test)
sql_ambiguity_hints_budget_division_and_distinct :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. S1-01: Compile-time explicit column alias ambiguity.
	{
		p_amb, cerr := sql.compile(`SELECT id FROM (SELECT 1) AS a(id) JOIN (SELECT 1) AS b(id) ON a.id = b.id`)
		defer query.destroy_compile_error(&cerr); defer sql.destroy_program(p_amb)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.Semantic)
		testing.expect(t, strings.contains(cerr.message, "ambiguous column reference"), cerr.message)
	}

	// Runtime ambiguity, unknown column hint, USING coalescing, expansion budget, MIN/MAX mixed types, float division & TYPEOF, DISTINCT+ORDER BY.
	expect_sql_cases(t, []Sql_Case{
		{sql = `SELECT a.id FROM _ a JOIN b ON id = id`, doc = `[{"id":1,"x":10}]`, aux_names = {"b"}, aux_jsons = {`[{"id":1,"y":20}]`}, want_end = .Failed},
		{
			sql = `SELECT id FROM _ a JOIN b ON a.id = b.id`,
			doc = `[{"id":1,"x":10}]`,
			aux_names = {"b"},
			aux_jsons = {`[{"id":1,"y":20}]`},
			want_end = .Failed,
			want_err_msg = "ambiguous column: id (qualify with table alias)",
		},
		{
			sql = `SELECT nope FROM _`,
			doc = `[{"a":1}]`,
			want_end = .Failed,
			want_err_msg = "unknown column: nope (pass --null-missing-columns to treat missing fields as NULL)",
		},
		{sql = `SELECT id, x, y FROM _ JOIN b USING (id) ORDER BY id`, doc = `[{"id":1,"x":10},{"id":2,"x":20}]`, want = {`{"id":1,"x":10,"y":"a"}`}, aux_names = {"b"}, aux_jsons = {`[{"id":1,"y":"a"},{"id":3,"y":"c"}]`}},
		{sql = `SELECT id, x, y FROM _ FULL JOIN b USING (id) ORDER BY id`, doc = `[{"id":1,"x":10},{"id":2,"x":20}]`, want = {`{"id":1,"x":10,"y":"a"}`, `{"id":2,"x":20,"y":null}`, `{"id":3,"x":null,"y":"c"}`}, aux_names = {"b"}, aux_jsons = {`[{"id":1,"y":"a"},{"id":3,"y":"c"}]`}},
		{sql = `SELECT id, x, y, z FROM _ JOIN b USING (id) JOIN c USING (id) ORDER BY id`, doc = `[{"id":1,"x":10}]`, want = {`{"id":1,"x":10,"y":"a","z":true}`}, aux_names = {"b", "c"}, aux_jsons = {`[{"id":1,"y":"a"}]`, `[{"id":1,"z":true}]`}},
		{sql = `SELECT a.id, y FROM _ a LEFT JOIN b ON a.id = b.id ORDER BY a.id`, doc = `[{"id":1,"x":10},{"id":2,"x":20}]`, want = {`{"id":1,"y":"a"}`, `{"id":2,"y":null}`}, aux_names = {"b"}, aux_jsons = {`[{"id":1,"y":"a"}]`}},
		// S2-17: SQL join expansion budget (`budget.expansion`).
		{
			sql = `SELECT a.id AS aid, b.id AS bid FROM _ a CROSS JOIN b`,
			doc = `[{"id":1},{"id":2},{"id":3}]`,
			aux_names = {"b"},
			aux_jsons = {`[{"id":10},{"id":20},{"id":30}]`},
			budget = {expansion = 5},
			want_end = .Exceeded,
			want_err_msg = "join expansion exceeded limit",
		},
		{
			sql = `SELECT a.id AS aid, b.id AS bid FROM _ a CROSS JOIN b`,
			doc = `[{"id":1},{"id":2},{"id":3}]`,
			aux_names = {"b"},
			aux_jsons = {`[{"id":10},{"id":20},{"id":30}]`},
			budget = {expansion = 9},
			want = {
				`{"aid":1,"bid":10}`, `{"aid":1,"bid":20}`, `{"aid":1,"bid":30}`,
				`{"aid":2,"bid":10}`, `{"aid":2,"bid":20}`, `{"aid":2,"bid":30}`,
				`{"aid":3,"bid":10}`, `{"aid":3,"bid":20}`, `{"aid":3,"bid":30}`,
			},
		},
		// S3-52(a): MIN/MAX over mixed types fails; booleans still succeed.
		{sql = `SELECT MIN(v) AS lo FROM _`, doc = `[{"v":1},{"v":"two"}]`, want_end = .Failed},
		{sql = `SELECT MAX(v) AS hi FROM _`, doc = `[{"v":"two"},{"v":1}]`, want_end = .Failed},
		{sql = `SELECT MIN(v) AS lo, MAX(v) AS hi FROM _`, doc = `[{"v":true},{"v":false}]`, want = {`{"lo":false,"hi":true}`}},
		// S3-52(c): Consistent float division `/` and tag/form-based `TYPEOF`.
		{
			sql = `SELECT TYPEOF(6 / 2) AS t1, TYPEOF(7 / 2) AS t2, (6 / 2) = 3 AS eq3, 6 / 2 AS q1, 7 / 2 AS q2, TYPEOF(CAST(6 AS FLOAT)) AS tf, TYPEOF(6) AS ti, TYPEOF(6.0) AS tl`,
			doc = `null`,
			want = {`{"t1":"float","t2":"float","eq3":true,"q1":3,"q2":3.5,"tf":"float","ti":"integer","tl":"float"}`},
		},
		{sql = `SELECT 6 / 0`, doc = `null`, want_end = .Failed},
		{sql = `SELECT TYPEOF(i) AS ti, TYPEOF(f) AS tf FROM _`, doc = `[{"i":6,"f":6.0}]`, want = {`{"ti":"integer","tf":"float"}`}},
		// S3-53: SELECT DISTINCT with ORDER BY allows selected/derived expressions.
		{sql = `SELECT DISTINCT d FROM _ ORDER BY LOWER(d)`, doc = `[{"d":"B","k":1},{"d":"a","k":2},{"d":"B","k":3}]`, want = {`{"d":"a"}`, `{"d":"B"}`}},
		{sql = `SELECT DISTINCT a AS x FROM _ ORDER BY x DESC`, doc = `[{"a":1,"b":9},{"a":2,"b":1},{"a":1,"b":2}]`, want = {`{"x":2}`, `{"x":1}`}},
		{sql = `SELECT DISTINCT * FROM _ ORDER BY b`, doc = `[{"a":1,"b":2},{"a":1,"b":1},{"a":1,"b":2}]`, want = {`{"a":1,"b":1}`, `{"a":1,"b":2}`}},
		{sql = `SELECT DISTINCT t.* FROM _ t ORDER BY t.b`, doc = `[{"a":1,"b":2},{"a":1,"b":1},{"a":1,"b":2}]`, want = {`{"a":1,"b":1}`, `{"a":1,"b":2}`}},
		{sql = `SELECT DISTINCT dept, COUNT(*) AS c FROM _ GROUP BY dept ORDER BY COUNT(*) DESC, dept`, doc = `[{"dept":"a"},{"dept":"b"},{"dept":"b"}]`, want = {`{"dept":"b","c":2}`, `{"dept":"a","c":1}`}},
	})

	// 2. S1-02: CSV string-vs-number static hint (`program_has_field_num_cmp`) and runtime `saw_str_num_cmp`.
	{
		for q in ([?]string{
			`SELECT * FROM 'data.csv' WHERE age > 30`,
			`SELECT * FROM _ WHERE age IN (10, 20)`,
			`SELECT * FROM _ JOIN rhs r ON _.id = r.id WHERE r.age = 42`,
		}) {
			p, ce := sql.compile(q, {aux_names = {"rhs"}})
			defer query.destroy_compile_error(&ce); defer sql.destroy_program(p)
			testing.expect_value(t, ce.kind, query.Compile_Error_Kind.None)
			testing.expect(t, sql.program_has_field_num_cmp(p), q)
		}

		for tc in ([?]struct{ q, doc: string, want_saw: bool }{
			{`SELECT * FROM _ WHERE age > 30`, `[{"age":"40"}]`, true},
			{`SELECT * FROM _ WHERE age = 30`, `[{"age":"30"}]`, true},
			{`SELECT * FROM _ WHERE age IN (30, 40)`, `[{"age":"40"}]`, true},
			{`SELECT * FROM _ WHERE age BETWEEN 10 AND 50`, `[{"age":"40"}]`, true},
			{`SELECT * FROM _ WHERE age > 30`, `[{"age":40}]`, false},
			{`SELECT * FROM _ WHERE age > '30'`, `[{"age":"40"}]`, false},
		}) {
			p, ce := sql.compile(tc.q)
			defer query.destroy_compile_error(&ce); defer sql.destroy_program(p)
			testing.expect_value(t, ce.kind, query.Compile_Error_Kind.None)

			h: query.Heap; query.heap_init(&h, context.allocator)
			defer { testing.expect_value(t, query.heap_live(&h), u64(0)); query.heap_destroy(&h) }
			d, _ := json.build(transmute([]u8)tc.doc, .Json)
			v, _ := query.document_value(&h, d, true); defer query.release(&h, v)
			run: sql.Run
			testing.expect_value(t, sql.run_init(&run, p, &h), query.Run_End.Done)
			defer sql.run_destroy(&run)
			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}; defer destroy_collected(&col)
			testing.expect_value(t, sql.run_doc(&run, v, false, collect_cb, &col), query.Run_End.Done)
			testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), query.Run_End.Done)
			testing.expect_value(t, sql.run_saw_str_num_cmp(&run), tc.want_saw)
		}
	}

	// 3. String-valued `$param` vs numeric column records `run_param_str_num_mask` (without breaking valid comparisons).
	for tc in ([?]struct{q, param_json: string, want_mask: u64}{
		{`SELECT * FROM _ WHERE qty >= $minqty`, `"10"`, 1},
		{`SELECT * FROM _ WHERE $minqty <= qty`, `"notanumber"`, 1},
		{`SELECT * FROM _ WHERE qty = $minqty`, `"10"`, 1},
		{`SELECT * FROM _ WHERE qty >= $minqty`, `10`, 0},
		{`SELECT * FROM _ WHERE name = $minqty`, `"10"`, 0},
	}) {
		p, ce := sql.compile(tc.q)
		defer query.destroy_compile_error(&ce); defer sql.destroy_program(p)
		h: query.Heap; query.heap_init(&h, context.allocator)
		defer { testing.expect_value(t, query.heap_live(&h), u64(0)); query.heap_destroy(&h) }
		d, _ := json.build(transmute([]u8)string(`[{"qty":12,"name":"10"}]`), .Json)
		v, _ := query.document_value(&h, d, true); defer query.release(&h, v)
		pd, _ := json.build(transmute([]u8)tc.param_json, .Json)
		pv, _ := query.document_value(&h, pd, true); defer query.release(&h, pv)
		params := [1]query.Embed_Var{{name = "minqty", value = pv}}
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, p, &h, nil, {params = params[:]}), query.Run_End.Done)
		defer sql.run_destroy(&run)
		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}; defer destroy_collected(&col)
		testing.expect_value(t, sql.run_doc(&run, v, false, collect_cb, &col), query.Run_End.Done)
		testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), query.Run_End.Done)
		testing.expect_value(t, sql.run_param_str_num_mask(&run), tc.want_mask)
	}

	// 4. Cross-worker group merge detects mixed types too.
	{
		p, ce := sql.compile(`SELECT g, MIN(v) AS lo FROM _ GROUP BY g`)
		defer query.destroy_compile_error(&ce); defer sql.destroy_program(p)
		testing.expect_value(t, ce.kind, query.Compile_Error_Kind.None)

		h1, h2: query.Heap
		query.heap_init(&h1, context.allocator); query.heap_init(&h2, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h1), u64(0))
			testing.expect_value(t, query.heap_live(&h2), u64(0))
			query.heap_destroy(&h1); query.heap_destroy(&h2)
		}
		d1, _ := json.build(transmute([]u8)string(`[{"g":"a","v":1}]`), .Json)
		d2, _ := json.build(transmute([]u8)string(`[{"g":"a","v":"two"}]`), .Json)
		v1, _ := query.document_value(&h1, d1, true); defer query.release(&h1, v1)
		v2, _ := query.document_value(&h2, d2, true); defer query.release(&h2, v2)
		r1, r2: sql.Run
		testing.expect_value(t, sql.run_init(&r1, p, &h1), query.Run_End.Done)
		testing.expect_value(t, sql.run_init(&r2, p, &h2), query.Run_End.Done)
		defer sql.run_destroy(&r1); defer sql.run_destroy(&r2)
		testing.expect_value(t, sql.run_doc(&r1, v1, false, nil, nil), query.Run_End.Done)
		testing.expect_value(t, sql.run_doc(&r2, v2, false, nil, nil), query.Run_End.Done)
		testing.expect_value(t, sql.run_merge_groups(&r1, &r2), query.Run_End.Failed)
		testing.expect_value(t, sql.run_error_message(&r1), "MIN/MAX cannot compare mixed types")
	}

	// 6. S3-53: SELECT DISTINCT with ORDER BY rejects non-selected expressions.
	expect_sql_compile_err(t, {
		`SELECT DISTINCT a FROM _ ORDER BY b`,
		`SELECT DISTINCT a FROM _ ORDER BY a + b`,
		`SELECT DISTINCT dept FROM _ GROUP BY dept ORDER BY COUNT(*)`,
		`SELECT DISTINCT a FROM _ ORDER BY (SELECT 1)`,
	}, .Semantic, want_msg = "ORDER BY expressions must appear in SELECT list when using DISTINCT")
}

@(test)
sql_unbound_param_permissive_join_and_static_aux :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1 & 3. Unbound `$param`, bound `$x`, unqualified right-table column, ambiguous unqualified columns across joins.
	expect_sql_cases(t, []Sql_Case{
		{sql = `SELECT $x AS x`, want_end = .Failed, want_err_msg = `unbound SQL parameter '$x'`},
		{sql = `SELECT 1 LIMIT $lim`, want_end = .Failed, want_err_msg = `unbound SQL parameter '$lim'`},
		{sql = `SELECT 1 OFFSET $off`, want_end = .Failed, want_err_msg = `unbound SQL parameter '$off'`},
		{sql = `SELECT $x AS x`, doc = `null`, want = {`{"x":42}`}, params_names = {"x"}, params_jsons = {"42"}},
		{sql = `SELECT w FROM l JOIN rw ON l.id = rw.id`, doc = `null`, want = {`{"w":99}`}, aux_names = {"l", "rw"}, aux_jsons = {`[{"id":1,"x":10}]`, `[{"id":1,"w":99}]`}},
		{sql = `SELECT v FROM l JOIN r ON l.id = r.id`, doc = `null`, aux_names = {"l", "r"}, aux_jsons = {`[{"id":1,"v":"a"}]`, `[{"id":1,"v":"b"}]`}, want_end = .Failed},
		{sql = `SELECT v FROM l JOIN r ON l.id = r.id`, doc = `null`, aux_names = {"l", "r"}, aux_jsons = {`[{"id":1,"v":"a"}]`, `[{"id":1,"V":"b"}]`}, want_end = .Failed},
		{sql = `SELECT v.x FROM l JOIN r ON l.id = r.id`, doc = `null`, aux_names = {"l", "r"}, aux_jsons = {`[{"id":1,"v":{"x":1}}]`, `[{"id":1,"v":{"y":2}}]`}, want_end = .Failed},
		{sql = `SELECT v FROM l JOIN r USING (v)`, doc = `null`, want = {`{"v":"a"}`}, aux_names = {"l", "r"}, aux_jsons = {`[{"id":1,"v":"a"}]`, `[{"id":1,"v":"a"}]`}},
	})

	// 2. Permissive unquoted paths and unqualified multi-table paths request whole rows.
	{
		p_perm, c_perm := sql.compile(`SELECT a FROM _`, {permissive = true})
		defer query.destroy_compile_error(&c_perm); defer sql.destroy_program(p_perm)
		testing.expect_value(t, c_perm.kind, query.Compile_Error_Kind.None)
		testing.expect_value(t, p_perm.plan.main.mode, query.Demand_Mode.Whole)
		testing.expect_value(t, p_perm.doc_plan.main.mode, query.Demand_Mode.Whole)

		p_join, c_join := sql.compile(`SELECT w FROM l JOIN rw ON l.id = rw.id`, {aux_names = {"l", "rw"}})
		defer query.destroy_compile_error(&c_join); defer sql.destroy_program(p_join)
		testing.expect_value(t, c_join.kind, query.Compile_Error_Kind.None)
		for au in p_join.plan.aux { testing.expect_value(t, au.demand.mode, query.Demand_Mode.Whole) }
	}

	// 4. `static_paths` extracts columns for single file/named `.Aux` tables by default, and skips when disabled or multi-table.
	{
		p_file, c_file := sql.compile(`SELECT nmae FROM 'emp.csv'`)
		defer query.destroy_compile_error(&c_file); defer sql.destroy_program(p_file)
		testing.expect_value(t, c_file.kind, query.Compile_Error_Kind.None)

		paths_on, err_on := sql.static_paths(p_file)
		testing.expect(t, err_on == nil)
		defer query.destroy_demand_paths(paths_on, context.allocator)
		testing.expect_value(t, len(paths_on), 1)
		if len(paths_on) == 1 && len(paths_on[0].steps) == 1 {
			nm, is_nm := paths_on[0].steps[0].(tape.Name)
			testing.expect(t, is_nm && string(nm) == "nmae")
		}

		paths_off, err_off := sql.static_paths(p_file, context.allocator, include_single_aux = false)
		testing.expect(t, err_off == nil)
		defer query.destroy_demand_paths(paths_off, context.allocator)
		testing.expect_value(t, len(paths_off), 0)

		for tc in ([?]struct{ q: string, aux: []string, want_n: int }{
			{`SELECT nmae FROM emp`, {"emp"}, 1},
			{`SELECT a.id, b.other FROM 'a.csv' a JOIN 'b.csv' b ON a.id = b.id`, nil, 0},
		}) {
			p, ce := sql.compile(tc.q, {aux_names = tc.aux})
			defer query.destroy_compile_error(&ce); defer sql.destroy_program(p)
			testing.expect_value(t, ce.kind, query.Compile_Error_Kind.None)
			paths, err := sql.static_paths(p)
			testing.expect(t, err == nil)
			defer query.destroy_demand_paths(paths, context.allocator)
			testing.expect_value(t, len(paths), tc.want_n)
		}
	}
}
