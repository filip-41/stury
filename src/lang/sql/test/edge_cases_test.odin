package sql_tests

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:stury"
import "stury:testkit"
import "stury:formats/yaml"

// Helper: compile, evaluate against JSON with optional aux/params/budget/cancel, assert outputs and zero live heap blocks.
@(private = "file")
run_sql_case :: proc(
	t: ^testing.T,
	src_sql: string,
	json_doc: string,
	want: []string,
	copts: sql.Compile_Options = {},
	aux_names: []string = nil,
	aux_jsons: []string = nil,
	params_names: []string = nil,
	params_jsons: []string = nil,
	budget := tape.Budget{},
	cancel: ^u32 = nil,
	want_end: sql.Run_End = .Done,
	loc := #caller_location,
) {
	prog, cerr := sql.compile(src_sql, copts)
	defer sql.destroy_compile_error(&cerr)
	testing.expect_value(t, cerr.kind, sql.Error_Kind.None, loc = loc)
	if cerr.kind != .None {
		return
	}
	defer sql.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, context.allocator, budget.memory, int(budget.depth))
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0), loc = loc)
		query.heap_destroy(&h)
	}

	aux_tables := make([]sql.Aux_Table, len(aux_names))
	defer {
		for at in aux_tables {
			if at.name != "" { query.release(&h, at.value) }
		}
		delete(aux_tables)
	}
	for aname, i in aux_names {
		adoc, aerr := json.build(transmute([]u8)aux_jsons[i], .Json)
		testing.expect(t, aerr == nil, loc = loc)
		aval, ast := query.document_value(&h, adoc, true)
		testing.expect_value(t, ast, query.Status.Ok, loc = loc)
		aux_tables[i] = {name = aname, value = aval}
	}

	params := make([]query.Embed_Var, len(params_names))
	defer {
		for pv in params { query.release(&h, pv.value) }
		delete(params)
	}
	for pname, i in params_names {
		pdoc, perr := json.build(transmute([]u8)params_jsons[i], .Json)
		testing.expect(t, perr == nil, loc = loc)
		pval, pst := query.document_value(&h, pdoc, true)
		testing.expect_value(t, pst, query.Status.Ok, loc = loc)
		params[i] = {name = pname, value = pval}
	}

	doc, derr := json.build(transmute([]u8)json_doc, .Json)
	testing.expect(t, derr == nil, loc = loc)
	root, rst := query.document_value(&h, doc, true)
	testing.expect_value(t, rst, query.Status.Ok, loc = loc)
	defer query.release(&h, root)

	col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
	defer destroy_collected(&col)

	end := sql.eval(prog, &h, root, collect_cb, &col, aux_tables, {
		budget = budget,
		cancel = cancel,
		params = params,
	})
	testing.expect_value(t, end, want_end, loc = loc)
	if want_end == .Done {
		testing.expect_value(t, len(col.rows), len(want), loc = loc)
		for i in 0 ..< min(len(col.rows), len(want)) {
			testing.expect_value(t, col.rows[i], want[i], loc = loc)
		}
	}
}

@(test)
sql_limits_and_compile_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Flat left-deep chained expressions (additive, AND, postfix) hit `.Depth` cleanly, never stack overflow.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "SELECT 1")
		for _ in 0 ..< 600 {
			strings.write_string(&sb, " + 1")
		}
		strings.write_string(&sb, " FROM _")
		p, cerr := sql.compile(strings.to_string(sb))
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Depth)
	}
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "SELECT a FROM _ WHERE a = 1")
		for _ in 0 ..< 600 {
			strings.write_string(&sb, " AND a = 1")
		}
		p, cerr := sql.compile(strings.to_string(sb))
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Depth)
	}
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "SELECT a")
		for _ in 0 ..< 400 {
			strings.write_string(&sb, ".b")
		}
		strings.write_string(&sb, " FROM _")
		p, cerr := sql.compile(strings.to_string(sb))
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Depth)
	}

	// Step budget & cancellation enforced in joins, ORDER BY comparator, LIKE backtracking, and unnest/loops.
	{
		// Build a 40-element JSON array `[{"id":0}, ..., {"id":39}]`.
		arr_sb := strings.builder_make()
		defer strings.builder_destroy(&arr_sb)
		strings.write_byte(&arr_sb, '[')
		for i in 0 ..< 40 {
			if i > 0 { strings.write_byte(&arr_sb, ',') }
			strings.write_string(&arr_sb, `{"id":`)
			strings.write_int(&arr_sb, 40 - i)
			strings.write_string(&arr_sb, `}`)
		}
		strings.write_byte(&arr_sb, ']')
		arr40 := strings.to_string(arr_sb)

		// Cross join 40x40 (1600 tuples) with tiny step budget -> `.Exceeded`.
		run_sql_case(
			t,
			`SELECT a.id FROM _ a CROSS JOIN r b`,
			arr40,
			nil,
			copts = {aux_names = {"r"}},
			aux_names = {"r"},
			aux_jsons = {arr40},
			budget = {steps = 50},
			want_end = .Exceeded,
		)

		// ORDER BY comparator enforces step budget and reports `.Exceeded` (not `.Failed`).
		run_sql_case(
			t,
			`SELECT id FROM _ ORDER BY id`,
			arr40,
			nil,
			budget = {steps = 120},
			want_end = .Exceeded,
		)

		// LIKE wildcard backtracking enforces step budget.
		like_pat := "%a%a%a%a%a%a%a%a%a%a%a%a%b"
		like_sql := strings.concatenate({"SELECT s LIKE '", like_pat, "' AS m FROM _"})
		defer delete(like_sql)
		big_s := strings.repeat("a", 2000)
		defer delete(big_s)
		like_doc := strings.concatenate({`[{"s":"`, big_s, `"}]`})
		defer delete(like_doc)
		run_sql_case(
			t,
			like_sql,
			like_doc,
			nil,
			budget = {steps = 10},
			want_end = .Exceeded,
		)

		// Pre-set cancellation flag aborts cleanly with `.Exceeded`.
		cancel_flag := u32(1)
		run_sql_case(
			t,
			`SELECT id FROM _`,
			arr40,
			nil,
			cancel = &cancel_flag,
			want_end = .Exceeded,
		)
	}

	// Embedded `~sql(...)` compile error message survives `destroy_program` (zero UAF under ASan).
	{
		reg := stury.embed_registry()
		p, cerr := sql.compile(`SELECT * FROM ~sql('SELECT FROM')`, {embed = &reg})
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, p == nil)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Syntax)
		testing.expect(t, cerr.message_owned)
		testing.expect(t, len(cerr.message) > 0)
	}

	// `sql -> ~sql` forwards `--with` / URI aux tables and `$param`s into nested `~sql(...)`.
	{
		reg := stury.embed_registry()
		run_sql_case(
			t,
			`SELECT id, ~sql('SELECT name FROM users WHERE id = $uid') AS uname FROM input ORDER BY id`,
			`[{"id":1},{"id":2}]`,
			{`{"id":1,"uname":{"name":"ada"}}`, `{"id":2,"uname":{"name":"ada"}}`},
			copts = {aux_names = {"users"}, visible_vars = {"uid"}, embed = &reg},
			aux_names = {"users"},
			aux_jsons = {`[{"id":10,"name":"ada"},{"id":20,"name":"grace"}]`},
			params_names = {"uid"},
			params_jsons = {`10`},
		)
		run_sql_case(
			t,
			`SELECT s.name FROM ~sql('SELECT name FROM users ORDER BY id') AS s`,
			`[{}]`,
			{`{"name":"ada"}`, `{"name":"grace"}`},
			copts = {aux_names = {"users"}, embed = &reg},
			aux_names = {"users"},
			aux_jsons = {`[{"id":10,"name":"ada"},{"id":20,"name":"grace"}]`},
		)
	}
}

@(test)
sql_joins_having_lateral_and_unnest :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Reject RIGHT/FULL with UNNEST or LATERAL; support SEMI/ANTI with UNNEST & LATERAL.
	{
		for bad in ([?]string{
			`SELECT * FROM _ o RIGHT JOIN UNNEST(o.tags) AS t ON TRUE`,
			`SELECT * FROM _ o FULL JOIN UNNEST(o.tags) AS t ON TRUE`,
			`SELECT * FROM _ o RIGHT JOIN LATERAL (SELECT 1 AS x) AS l ON TRUE`,
			`SELECT * FROM _ o FULL JOIN LATERAL (SELECT 1 AS x) AS l ON TRUE`,
		}) {
			p, cerr := sql.compile(bad)
			defer sql.destroy_compile_error(&cerr)
			defer sql.destroy_program(p)
			testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
		}

		// SEMI / ANTI JOIN UNNEST
		data := `[{"id":1,"tags":["go","rust"]},{"id":2,"tags":["py"]},{"id":3,"tags":[]}]`
		run_sql_case(
			t,
			`SELECT o.id FROM _ o SEMI JOIN UNNEST(o.tags) AS t ON t = 'rust' ORDER BY o.id`,
			data,
			{`{"id":1}`},
		)
		run_sql_case(
			t,
			`SELECT o.id FROM _ o ANTI JOIN UNNEST(o.tags) AS t ON t = 'rust' ORDER BY o.id`,
			data,
			{`{"id":2}`, `{"id":3}`},
		)
		// SEMI / ANTI JOIN LATERAL
		run_sql_case(
			t,
			`SELECT o.id FROM _ o SEMI JOIN LATERAL (SELECT tag FROM UNNEST(o.tags) AS t(tag) WHERE tag = 'go') AS l ON TRUE ORDER BY o.id`,
			data,
			{`{"id":1}`},
		)
		run_sql_case(
			t,
			`SELECT o.id FROM _ o ANTI JOIN LATERAL (SELECT tag FROM UNNEST(o.tags) AS t(tag) WHERE tag = 'go') AS l ON TRUE ORDER BY o.id`,
			data,
			{`{"id":2}`, `{"id":3}`},
		)
	}

	// 3-table join does not leak stale tuple[2] across iterations into USING/ON.
	{
		run_sql_case(
			t,
			`SELECT a.id, b.tag, c.flag FROM _ a LEFT JOIN b USING (id) LEFT JOIN c ON b.tag = c.tag ORDER BY a.id`,
			`[{"id":1},{"id":2}]`,
			{`{"id":1,"tag":"x","flag":true}`, `{"id":2,"tag":null,"flag":null}`},
			copts = {aux_names = {"b", "c"}},
			aux_names = {"b", "c"},
			aux_jsons = {`[{"id":1,"tag":"x"}]`, `[{"tag":"x","flag":true}]`},
		)
	}

	// Multiple `.Main` references with different `tbl.path` and array unwrapping in CTE/self-join.
	{
		doc := `{"users":[{"id":1,"name":"ada"},{"id":2,"name":"bob"}],"orders":[{"uid":1,"amt":50},{"uid":2,"amt":90}]}`
		run_sql_case(
			t,
			`WITH u AS (SELECT id, name FROM input.users) SELECT u.name, o.amt FROM u JOIN input.orders AS o ON u.id = o.uid ORDER BY o.amt`,
			doc,
			{`{"name":"ada","amt":50}`, `{"name":"bob","amt":90}`},
		)
	}

	// HAVING runs BEFORE SELECT (excluded groups and 0-row aggregate group never trigger SELECT divide-by-zero).
	{
		run_sql_case(
			t,
			`SELECT k, SUM(a) / COUNT(b) AS ratio FROM _ GROUP BY k HAVING COUNT(b) > 0 ORDER BY k`,
			`[{"k":"bad","a":10,"b":null},{"k":"ok","a":20,"b":1},{"k":"ok","a":10,"b":2}]`,
			{`{"k":"ok","ratio":15}`},
		)
		// 0-row ungrouped aggregate excluded by HAVING never evaluates `SUM(a) / COUNT(b)`.
		run_sql_case(
			t,
			`SELECT SUM(a) / COUNT(b) AS ratio FROM _ HAVING COUNT(b) > 0`,
			`[]`,
			{},
		)
		// HAVING referencing one SELECT alias (`cnt`) evaluates only `cnt`, skipping excluded `ratio`.
		run_sql_case(
			t,
			`SELECT k, COUNT(b) AS cnt, SUM(a) / COUNT(b) AS ratio FROM _ GROUP BY k HAVING cnt > 0 ORDER BY k`,
			`[{"k":"bad","a":10,"b":null},{"k":"ok","a":12,"b":1}]`,
			{`{"k":"ok","cnt":1,"ratio":12}`},
		)
	}

	// LATERAL derived table preserves `AS t(col1, col2)` column aliases.
	{
		run_sql_case(
			t,
			`SELECT o.id, l.first_sku, l.top_price FROM _ o CROSS JOIN LATERAL (SELECT it.sku, it.p FROM UNNEST(o.items) AS it ORDER BY it.p DESC LIMIT 1) AS l(first_sku, top_price) ORDER BY o.id`,
			`[{"id":1,"items":[{"sku":"A","p":5},{"sku":"B","p":25}]}]`,
			{`{"id":1,"first_sku":"B","top_price":25}`},
		)
	}

	// UNNEST edge cases (top-level array unwrap, scalar UNNEST in SELECT *, unaliased `unnest`).
	{
		run_sql_case(
			t,
			`SELECT t FROM UNNEST(tags) AS t ORDER BY t`,
			`[{"tags":["b","a"]},{"tags":["c"]}]`,
			{`{"t":"a"}`, `{"t":"b"}`, `{"t":"c"}`},
		)
		run_sql_case(
			t,
			`SELECT * FROM _ o, UNNEST(o.tags) AS tag ORDER BY o.id, tag`,
			`[{"id":1,"tags":["x","y"]}]`,
			{`{"id":1,"tags":["x","y"],"tag":"x"}`, `{"id":1,"tags":["x","y"],"tag":"y"}`},
		)
		run_sql_case(
			t,
			`SELECT o.id, unnest FROM _ o, UNNEST(o.tags) ORDER BY o.id, unnest`,
			`[{"id":1,"tags":["k","m"]}]`,
			{`{"id":1,"unnest":"k"}`, `{"id":1,"unnest":"m"}`},
		)
	}

	// Non-LATERAL rejects outer alias; nested LATERAL preserves grandparent alias;
	// IS NULL precedence; duplicate CTE & WITH RECURSIVE & ORDER BY 0/99 rejected; subquery WITH sees outer CTE.
	{
		// Non-LATERAL subquery cannot see outer table `o`.
		p_nl, e_nl := sql.compile(`SELECT * FROM _ o JOIN (SELECT o.id AS x FROM _) AS s ON s.x = o.id`)
		defer sql.destroy_compile_error(&e_nl)
		defer sql.destroy_program(p_nl)
		testing.expect_value(t, e_nl.kind, sql.Error_Kind.Semantic)

		// Nested LATERAL preserves grandparent alias `o`.
		run_sql_case(
			t,
			`SELECT o.id, l2.pair FROM _ o CROSS JOIN LATERAL (SELECT it.k FROM UNNEST(o.items) AS it) AS l1 CROSS JOIN LATERAL (SELECT o.id || ':' || l1.k AS pair) AS l2 ORDER BY l2.pair`,
			`[{"id":1,"items":[{"k":"a"},{"k":"b"}]}]`,
			{`{"id":1,"pair":"1:a"}`, `{"id":1,"pair":"1:b"}`},
		)

		// `IS NULL` / `IS TRUE` binds looser than `=` / `IN` / `LIKE`.
		run_sql_case(
			t,
			`SELECT (a = 1) IS TRUE AS e1, a = 1 IS TRUE AS e2, a = b IS NULL AS e3 FROM _`,
			`[{"a":1,"b":null}]`,
			{`{"e1":true,"e2":true,"e3":true}`},
		)

		// Subquery `WITH` extends outer `WITH` CTEs.
		run_sql_case(
			t,
			`WITH base AS (SELECT id FROM _) SELECT * FROM (WITH doubled AS (SELECT id * 2 AS d FROM base) SELECT d FROM doubled) AS s ORDER BY d`,
			`[{"id":2},{"id":1}]`,
			{`{"d":2}`, `{"d":4}`},
		)

		for bad in ([?]string{
			`WITH a AS (SELECT 1), a AS (SELECT 2) SELECT * FROM a`,
			`WITH RECURSIVE r AS (SELECT 1 FROM r) SELECT * FROM r`,
			`SELECT id FROM _ ORDER BY 0`,
			`SELECT id FROM _ ORDER BY 5`,
			`SELECT * FROM _ a LEFT RIGHT JOIN _ b ON a.id = b.id`,
		}) {
			p, cerr := sql.compile(bad)
			defer sql.destroy_compile_error(&cerr)
			defer sql.destroy_program(p)
			testing.expect(t, cerr.kind != .None, bad)
		}
	}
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

		// `x != 1` is TRUE for YAML `.nan`; `x = x` is FALSE; `x < 10` is NULL.
		p_cmp, c1 := sql.compile(`SELECT k, x = x AS eq_self, x != 1 AS ne_one, x < 10 AS lt_ten FROM _ ORDER BY k`)
		defer sql.destroy_compile_error(&c1)
		testing.expect_value(t, c1.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_cmp)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)
		end := sql.eval(p_cmp, &h, yroot, collect_cb, &col)
		testing.expect_value(t, end, sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 3)
		if len(col.rows) == 3 {
			testing.expect_value(t, col.rows[0], `{"k":1,"eq_self":false,"ne_one":true,"lt_ten":null}`)
			testing.expect_value(t, col.rows[1], `{"k":2,"eq_self":false,"ne_one":true,"lt_ten":null}`)
			testing.expect_value(t, col.rows[2], `{"k":3,"eq_self":true,"ne_one":true,"lt_ten":true}`)
		}

		// GROUP BY groups `.nan` and `-.nan` into ONE group, and COUNT(DISTINCT x) == 2!
		p_grp, c2 := sql.compile(`SELECT COUNT(DISTINCT x) AS dist_n, MAX(x) AS mx FROM _`)
		defer sql.destroy_compile_error(&c2)
		testing.expect_value(t, c2.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_grp)
		col2 := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col2)
		testing.expect_value(t, sql.eval(p_grp, &h, yroot, collect_cb, &col2), sql.Run_End.Done)
		testing.expect_value(t, len(col2.rows), 1)
		if len(col2.rows) == 1 {
			testing.expect_value(t, col2.rows[0], `{"dist_n":2,"mx":5}`)
		}

		// Order-independent MAX([5, NaN]) == MAX([NaN, 5]) == 5.
		yaml_rev := "- x: 5\n- x: .nan\n"
		ydoc_rev, yerr2 := yaml.build(transmute([]u8)yaml_rev, .Yaml_1_2)
		testing.expect(t, yerr2 == nil)
		defer tape.destroy_document(&ydoc_rev)
		yrev, _ := query.document_value(&h, ydoc_rev, owned = false)
		defer query.release(&h, yrev)
		col3 := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col3)
		testing.expect_value(t, sql.eval(p_grp, &h, yrev, collect_cb, &col3), sql.Run_End.Done)
		testing.expect_value(t, len(col3.rows), 1)
		if len(col3.rows) == 1 {
			testing.expect_value(t, col3.rows[0], `{"dist_n":2,"mx":5}`)
		}
	}

	// `min(i64)`, big-int literals, `ABS(min(i64))`, checked float-to-int `CAST`, `CAST(NaN AS BOOL)`, `%`/`MOD` non-truncating.
	{
		run_sql_case(
			t,
			`SELECT -9223372036854775808 AS min_i, ABS(-9223372036854775808) AS abs_min, 99999999999999999999 + 1 AS big_sum, TRY_CAST(1e30 AS INT) AS big_c, TRY_CAST(CAST('NaN' AS FLOAT) AS BOOL) AS nan_b, (-7) % 3 AS m1, MOD(-7, 3) AS m2, 5.5 % 2.0 AS mf`,
			`null`,
			{`{"min_i":-9223372036854775808,"abs_min":9223372036854775808,"big_sum":100000000000000000000,"big_c":null,"nan_b":null,"m1":-1,"m2":-1,"mf":1.5}`},
		)
		run_sql_case(t, `SELECT CAST(1e30 AS INT)`, `null`, nil, want_end = .Failed)
		run_sql_case(t, `SELECT CAST(CAST('NaN' AS FLOAT) AS BOOL)`, `null`, nil, want_end = .Failed)
		// Also verify DISTINCT / GROUP BY collapses +NaN and -NaN with different bit payloads!
		run_sql_case(
			t,
			`SELECT COUNT(DISTINCT CASE WHEN k = 1 THEN CAST('NaN' AS FLOAT) ELSE CAST('-NaN' AS FLOAT) END) AS n FROM _`,
			`[{"k":1},{"k":2}]`,
			{`{"n":1}`},
		)
	}

	// GROUP BY validation, positional GROUP BY 1, and bare top-level alias expansion.
	{
		for bad in ([?]string{
			`SELECT dept, name, COUNT(*) FROM _ GROUP BY dept`,
			`SELECT * FROM _ GROUP BY dept`,
			`SELECT dept, COUNT(*) AS c FROM _ GROUP BY c`,
			`SELECT dept, COUNT(*) FROM _ GROUP BY dept HAVING age > 10`,
			`SELECT dept, COUNT(*) FROM _ GROUP BY dept ORDER BY age`,
			`SELECT dept FROM _ GROUP BY 0`,
			`SELECT dept FROM _ GROUP BY 5`,
		}) {
			p, cerr := sql.compile(bad)
			defer sql.destroy_compile_error(&cerr)
			defer sql.destroy_program(p)
			testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
		}

		// Positional GROUP BY 1 and alias inside expression `GROUP BY LOWER(d)` both work!
		run_sql_case(
			t,
			`SELECT LOWER(dept) AS d, COUNT(*) AS n FROM _ GROUP BY 1 ORDER BY d`,
			`[{"dept":"Eng"},{"dept":"eng"},{"dept":"Ops"}]`,
			{`{"d":"eng","n":2}`, `{"d":"ops","n":1}`},
		)
		run_sql_case(
			t,
			`SELECT dept AS d, COUNT(*) AS n FROM _ GROUP BY d ORDER BY d`,
			`[{"dept":"a"},{"dept":"b"},{"dept":"a"}]`,
			{`{"d":"a","n":2}`, `{"d":"b","n":1}`},
		)
	}

	// REPLACE checked builder + spell-backed ISO-8601 dates (rejects Feb 31, honors TZ offsets).
	{
		run_sql_case(
			t,
			`SELECT REPLACE('a-b-a', 'a', 'xyz') AS r, EPOCH_SECONDS('2024-03-01T02:00:00+02:00') AS ep, TO_TIMESTAMP(EPOCH_SECONDS('2024-03-01T02:00:00+02:00')) AS ts`,
			`null`,
			{`{"r":"xyz-b-xyz","ep":1709251200,"ts":"2024-03-01T00:00:00Z"}`},
		)
		run_sql_case(
			t,
			`SELECT EPOCH_SECONDS('2024-02-31') AS bad`,
			`null`,
			nil,
			want_end = .Failed,
		)
		run_sql_case(
			t,
			`SELECT DATE_TRUNC('month', '2024-02-31') AS bad`,
			`null`,
			nil,
			want_end = .Failed,
		)
	}

	// Partial-document demand & pipeline detach
	// (FROM ~jq GROUP BY, CTE FROM input.items, negative index, UNNEST GROUP BY, WHERE ~jq IS NOT NULL).
	{
		reg := stury.embed_registry()
		// 1. `WHERE ~jq('.', payload) IS NOT NULL` demands `payload` with `.Exists` (NOT `.None`).
		p_ex, cex := sql.compile(`SELECT id FROM _ WHERE ~jq('.', payload) IS NOT NULL`, {embed = &reg})
		defer sql.destroy_compile_error(&cex)
		testing.expect_value(t, cex.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_ex)
		testing.expect_value(t, p_ex.plan.main.mode, query.Demand_Mode.Partial)
		has_payload := false
		for dp in p_ex.plan.main.paths {
			if len(dp.steps) == 1 {
				if nm, ok := dp.steps[0].(tape.Name); ok && string(nm) == "payload" {
					has_payload = true
				}
			}
		}
		testing.expect(t, has_payload)

		// 2. Partial scan execution via `engine.execute` for:
		//    - `FROM ~jq('.items[]') GROUP BY a`
		//    - `SELECT arr[-1] AS last FROM _ ORDER BY last`
		//    - `SELECT o.id, it.sku, COUNT(*) AS n FROM _ o, UNNEST(o.items) AS it GROUP BY o.id, it.sku ORDER BY o.id, it.sku`
		run_partial_sql :: proc(t: ^testing.T, query_sql: string, src: string, framing: engine.Framing, want: []string, loc := #caller_location) {
			reg := stury.embed_registry()
			p, cerr := sql.compile(query_sql, {embed = &reg})
			defer sql.destroy_compile_error(&cerr)
			testing.expect_value(t, cerr.kind, sql.Error_Kind.None, loc = loc)
			if cerr.kind != .None { return }
			defer sql.destroy_program(p)

			col := make([dynamic]string)
			defer {
				for s in col { delete(s) }
				delete(col)
			}
			emit_json :: proc(ctx: rawptr, b: []u8) -> bool {
				c := (^([dynamic]string))(ctx)
				append(c, strings.clone(string(b)))
				return true
			}
			sres := stury.sql_eval(p, transmute([]u8)src, json.Spec.Json, emit_json, &col, {framing = framing})
			defer stury.sql_eval_result_destroy(&sres)
			testing.expect_value(t, sres.err, stury.Query_Error.None, loc = loc)
			testing.expect_value(t, len(col), len(want), loc = loc)
			for i in 0 ..< min(len(col), len(want)) {
				testing.expect_value(t, col[i], want[i], loc = loc)
			}
		}

		run_partial_sql(
			t,
			`SELECT a, COUNT(*) AS n FROM ~jq('.items[]') GROUP BY a ORDER BY a`,
			`{"unused":123,"items":[{"a":"x","drop":1},{"a":"y","drop":2},{"a":"x","drop":3}]}`,
			.Single,
			{`{"a":"x","n":2}`, `{"a":"y","n":1}`},
		)
		run_partial_sql(
			t,
			`SELECT arr[-1] AS last FROM _ ORDER BY last`,
			"{\"arr\":[10,30],\"drop\":\"big\"}\n{\"arr\":[20,15],\"drop\":\"big2\"}\n",
			.Lines,
			{`{"last":15}`, `{"last":30}`},
		)
		run_partial_sql(
			t,
			`SELECT o.id, it.sku, COUNT(*) AS n FROM _ o, UNNEST(o.items) AS it GROUP BY o.id, it.sku ORDER BY o.id, it.sku`,
			"{\"id\":1,\"unused\":99,\"items\":[{\"sku\":\"A\",\"extra\":1},{\"sku\":\"A\",\"extra\":2},{\"sku\":\"B\",\"extra\":3}]}\n",
			.Lines,
			{`{"id":1,"sku":"A","n":2}`, `{"id":1,"sku":"B","n":1}`},
		)
	}

	// `shared_join_cache_build` skips caching when right equi-key uses `$param`.
	{
		p, cerr := sql.compile(`SELECT o.id, u.name FROM _ o JOIN users u ON o.k = u.k + $off`, {aux_names = {"users"}, visible_vars = {"off"}})
		defer sql.destroy_compile_error(&cerr)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p)

		dummy_loader :: proc(_: rawptr, _: ^query.Heap, _: runtime.Allocator) -> ([]sql.Aux_Table, bool) {
			return nil, true
		}
		cache, cend := sql.shared_join_cache_build(p, dummy_loader, nil)
		testing.expect_value(t, cend, sql.Run_End.Done)
		testing.expect(t, cache == nil)
	}
}

@(test)
sql_spine_demand_atomic_taint_and_semantics :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Spine-existence demand for COUNT(*) / SELECT 1 over arrays, nested paths, aux tables, URIs, and table embeds.
	{
		p_arr, c1 := sql.compile(`SELECT COUNT(*) AS n FROM _`)
		defer sql.destroy_compile_error(&c1)
		testing.expect_value(t, c1.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_arr)
		testing.expect(t, p_arr.doc_plan.main.mode != .None)
		testing.expect_value(t, p_arr.plan.main.mode, query.Demand_Mode.None)

		p_lit, c2 := sql.compile(`SELECT 1 + 2 AS s`)
		defer sql.destroy_compile_error(&c2)
		testing.expect_value(t, c2.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_lit)
		testing.expect_value(t, p_lit.plan.main.mode, query.Demand_Mode.None)
		testing.expect_value(t, p_lit.doc_plan.main.mode, query.Demand_Mode.None)

		p_nested, c3 := sql.compile(`SELECT COUNT(*) AS n FROM input.items`)
		defer sql.destroy_compile_error(&c3)
		testing.expect_value(t, c3.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_nested)
		// Single-document plan stays `.Partial` with `[items, All]` `.Exists`; framed multi-row pipeline uses `.Whole` for atomic taint.
		testing.expect_value(t, p_nested.doc_plan.main.mode, query.Demand_Mode.Partial)
		testing.expect_value(t, p_nested.plan.main.mode, query.Demand_Mode.Whole)

		p_aux, c4 := sql.compile(`SELECT COUNT(*) AS n FROM users`, {aux_names = {"users"}})
		defer sql.destroy_compile_error(&c4)
		testing.expect_value(t, c4.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_aux)
		testing.expect_value(t, len(p_aux.plan.aux), 1)
		if len(p_aux.plan.aux) == 1 {
			testing.expect(t, p_aux.plan.aux[0].demand.mode != .None)
		}

		// Record-level demand for `FROM _.items` includes `tape.All{}` so framed NDJSON doesn't taint.
		p_nd, c5 := sql.compile(`SELECT x FROM _.items`)
		defer sql.destroy_compile_error(&c5)
		testing.expect_value(t, c5.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_nd)
		testing.expect_value(t, p_nd.plan.main.mode, query.Demand_Mode.Partial)
		found_items_all_x := false
		for dp in p_nd.plan.main.paths {
			if tape.steps_equal(dp.steps, {tape.Name("items"), tape.All{}, tape.Name("x")}) {
				found_items_all_x = true
			}
		}
		testing.expect(t, found_items_all_x)

		// Scalar embed with non-prefixable target still propagates `facts = true`.
		reg := stury.embed_registry()
		p_facts, c6 := sql.compile(`SELECT ~jq('.@comment', COALESCE(a, b)) FROM _`, {embed = &reg})
		defer sql.destroy_compile_error(&c6)
		testing.expect_value(t, c6.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_facts)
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
			strings.write_string(&sb, `{"v":`)
			strings.write_int(&sb, i % 8)
			strings.write_string(&sb, `,"ord":`)
			strings.write_int(&sb, 32 - i)
			strings.write_byte(&sb, '}')
		}
		strings.write_byte(&sb, ']')
		arr32 := strings.to_string(sb)

		// Sweep tight step budgets across DISTINCT + ORDER BY compaction and merge sort.
		for budget_steps in ([?]u64{10, 40, 80, 140, 220, 320}) {
			p, cerr := sql.compile(`SELECT DISTINCT v FROM _ ORDER BY v DESC`)
			defer sql.destroy_compile_error(&cerr)
			testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
			defer sql.destroy_program(p)

			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer {
				testing.expect_value(t, query.heap_live(&h), u64(0))
				query.heap_destroy(&h)
			}
			doc, _ := json.build(transmute([]u8)arr32, .Json)
			root, _ := query.document_value(&h, doc, true)
			defer query.release(&h, root)
			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&col)
			end := sql.eval(p, &h, root, collect_cb, &col, nil, {budget = {steps = budget_steps}})
			testing.expect(t, end == .Exceeded || end == .Done)
		}
	}

	// 3. LATERAL subquery reading `.Main` (`_`) sees all main rows, and CTE `FROM UNNEST` does not clobber outer `row_scratch`.
	{
		run_sql_case(
			t,
			`SELECT u.id, sub.n FROM _ u CROSS JOIN LATERAL (SELECT COUNT(*) AS n FROM _ m WHERE m.id > u.id) AS sub ORDER BY u.id`,
			`[{"id":1},{"id":2},{"id":3}]`,
			{`{"id":1,"n":2}`, `{"id":2,"n":1}`, `{"id":3,"n":0}`},
		)
		run_sql_case(
			t,
			`WITH t AS (SELECT x FROM UNNEST(tags) AS x) SELECT u.id, t.x FROM _ u JOIN t ON t.x = u.want ORDER BY u.id`,
			`[{"id":1,"want":"b","tags":["a","b"]},{"id":2,"want":"c","tags":["c"]}]`,
			{`{"id":1,"x":"b"}`, `{"id":2,"x":"c"}`},
		)
	}

	// 4. Lazy HAVING alias short-circuiting: `COUNT(b) > 0 AND ratio > 1` never triggers divide-by-zero when `COUNT(b) == 0`.
	{
		run_sql_case(
			t,
			`SELECT k, SUM(a) / COUNT(b) AS ratio FROM _ GROUP BY k HAVING COUNT(b) > 0 AND ratio > 10 ORDER BY k`,
			`[{"k":"zero","a":10,"b":null},{"k":"small","a":5,"b":1},{"k":"big","a":30,"b":1},{"k":"big","a":10,"b":1}]`,
			{`{"k":"big","ratio":20}`},
		)
	}

	// 5. GROUP BY alias rules: no alias expansion inside compound expressions, and no shadowing bare input columns.
	{
		// Alias `b` (`a AS b`) must NOT shadow input column `b` (referenced in `b AS c`) in `GROUP BY a, b`.
		run_sql_case(
			t,
			`SELECT a AS b, b AS c, COUNT(*) AS n FROM _ GROUP BY a, b ORDER BY b, c`,
			`[{"a":1,"b":10},{"a":1,"b":20},{"a":1,"b":10}]`,
			{`{"b":1,"c":10,"n":2}`, `{"b":1,"c":20,"n":1}`},
		)
		// Compound `GROUP BY LOWER(d)` does NOT expand SELECT alias `d`; ungrouped `dept` must be rejected.
		p_bad, cerr_bad := sql.compile(`SELECT dept AS d, COUNT(*) FROM _ GROUP BY LOWER(d)`)
		defer sql.destroy_compile_error(&cerr_bad)
		defer sql.destroy_program(p_bad)
		testing.expect_value(t, cerr_bad.kind, sql.Error_Kind.Semantic)
	}

	// 6. HAVING without GROUP BY or aggregates.
	{
		run_sql_case(t, `SELECT 1 AS k FROM _ HAVING FALSE`, `[{"a":1},{"a":2}]`, {})
		run_sql_case(t, `SELECT 1 AS k FROM _ HAVING TRUE`, `[{"a":1},{"a":2}]`, {`{"k":1}`})
		run_sql_case(t, `SELECT 1 AS k FROM _ HAVING TRUE`, `[]`, {`{"k":1}`})
		p_hbad, cerr_hbad := sql.compile(`SELECT a FROM _ HAVING TRUE`)
		defer sql.destroy_compile_error(&cerr_hbad)
		defer sql.destroy_program(p_hbad)
		testing.expect_value(t, cerr_hbad.kind, sql.Error_Kind.Semantic)
	}

	// 7. Streaming LIMIT returns `.Done` from `sql.eval`, while caller stop returns `.Stopped`.
	{
		p_lim, cerr := sql.compile(`SELECT id FROM _ LIMIT 2`)
		defer sql.destroy_compile_error(&cerr)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_lim)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		doc, _ := json.build(transmute([]u8)string(`[{"id":1},{"id":2},{"id":3}]`), .Json)
		root, _ := query.document_value(&h, doc, true)
		defer query.release(&h, root)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)
		testing.expect_value(t, sql.eval(p_lim, &h, root, collect_cb, &col), sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)

		// Caller returning false on first row returns `.Stopped`.
		Stop_Ctx :: struct { h: ^query.Heap, seen: int }
		sctx := Stop_Ctx{h = &h}
		stop_cb :: proc(d: rawptr, v: query.Value) -> bool {
			c := (^Stop_Ctx)(d)
			query.release(c.h, v)
			c.seen += 1
			return false
		}
		testing.expect_value(t, sql.eval(p_lim, &h, root, stop_cb, &sctx), sql.Run_End.Stopped)
		testing.expect_value(t, sctx.seen, 1)
	}

	// 8. `blocked_outer` nested non-LATERAL subqueries, unaliased outer tables, and bare 1-part UNNEST aliases.
	{
		for bad in ([?]string{
			`SELECT * FROM users JOIN (SELECT users.id AS x FROM orders) AS s ON s.x = users.id`,
			`SELECT * FROM _ a JOIN (SELECT * FROM _ b JOIN (SELECT a.id FROM _ c) AS s2 ON TRUE) AS s1 ON TRUE`,
			`SELECT * FROM _ o, UNNEST(o.tags) AS t JOIN (SELECT t FROM _ x) AS s ON TRUE`,
		}) {
			p, cerr := sql.compile(bad, {aux_names = {"users", "orders"}})
			defer sql.destroy_compile_error(&cerr)
			defer sql.destroy_program(p)
			testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
		}
	}

	// 9. Nested LATERAL outer slot demand mapping with 3 outer tables (`t0`, `LATERAL s1`, `t2`).
	{
		p_lat, c_lat := sql.compile(
			`SELECT a.id, l1.val, b.tag FROM _ a CROSS JOIN LATERAL (SELECT l2.x AS val FROM (SELECT 1) d CROSS JOIN LATERAL (SELECT a.score AS x) l2) l1 JOIN aux_b b ON a.id = b.id`,
			{aux_names = {"aux_b"}},
		)
		defer sql.destroy_compile_error(&c_lat)
		testing.expect_value(t, c_lat.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_lat)
		has_score := false
		for dp in p_lat.plan.main.paths {
			if tape.steps_equal(dp.steps, {tape.Name("score")}) {
				has_score = true
			}
		}
		testing.expect(t, has_score || p_lat.plan.main.mode == .Whole)
	}

	// 10. Negative index `arr[-2]` detachment & missing nested object key detachment (no raw ABSENT, length preserved).
	{
		p_neg, c_neg := sql.compile(`SELECT arr[-2] AS second_last, meta.missing AS m FROM _ ORDER BY second_last`)
		defer sql.destroy_compile_error(&c_neg)
		testing.expect_value(t, c_neg.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_neg)

		col := make([dynamic]string)
		defer { for s in col { delete(s) }; delete(col) }
		emit_s :: proc(ctx: rawptr, b: []u8) -> bool {
			c := (^([dynamic]string))(ctx)
			append(c, strings.clone(string(b)))
			return true
		}
		nd := "{\"arr\":[10,20,30,40],\"meta\":{\"present\":1},\"drop\":99}\n{\"arr\":[5,15,25],\"meta\":{\"present\":2},\"drop\":88}\n"
		sres := stury.sql_eval(p_neg, transmute([]u8)nd, json.Spec.Json, emit_s, &col, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col), 2)
		if len(col) == 2 {
			testing.expect_value(t, col[0], `{"second_last":15,"m":null}`)
			testing.expect_value(t, col[1], `{"second_last":30,"m":null}`)
		}
	}

	// 11. Atomic taint rollback in `group_table_feed` and framed multi-row UNNEST+GROUP BY.
	{
		// Record 1 fails/taints on `SUM(v)` bad type (or partial `extra`) AFTER `COUNT(*)` is evaluated:
		// group state must remain completely untouched by the rejected record.
		p_grp, cerr := sql.compile(`SELECT k, COUNT(*) AS n, SUM(v) AS s FROM _ GROUP BY k ORDER BY k`)
		defer sql.destroy_compile_error(&cerr)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_grp)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, p_grp, &h), sql.Run_End.Done)
		defer sql.run_destroy(&run)

		d1, _ := json.build(transmute([]u8)string(`{"k":"a","v":10}`), .Json)
		r1, _ := query.document_value(&h, d1, true)
		defer query.release(&h, r1)
		testing.expect_value(t, sql.run_doc(&run, r1, true, nil, nil), sql.Run_End.Done)

		// Second record fails type check on SUM(v): must NOT increment COUNT(*) on group "a"!
		d2, _ := json.build(transmute([]u8)string(`{"k":"a","v":"oops"}`), .Json)
		r2, _ := query.document_value(&h, d2, true)
		defer query.release(&h, r2)
		testing.expect_value(t, sql.run_doc(&run, r2, true, nil, nil), sql.Run_End.Failed)

		// Third record succeeds; finish must reflect ONLY records 1 and 3 (n=2, s=15, NOT n=3!).
		d3, _ := json.build(transmute([]u8)string(`{"k":"a","v":5}`), .Json)
		r3, _ := query.document_value(&h, d3, true)
		defer query.release(&h, r3)
		testing.expect_value(t, sql.run_doc(&run, r3, true, nil, nil), sql.Run_End.Done)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)
		testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `{"k":"a","n":2,"s":15}`)
		}
	}

	// 12. Reused `sql.Run` error lifetime (no UAF when an owned error is followed by another error) + `Embed_Var.is_aux`.
	{
		reg := stury.embed_registry()
		p_err, cerr := sql.compile(`SELECT ~jq('error("boom")') AS x FROM _`, {embed = &reg})
		defer sql.destroy_compile_error(&cerr)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_err)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, p_err, &h), sql.Run_End.Done)
		defer sql.run_destroy(&run)

		d, _ := json.build(transmute([]u8)string(`{"a":1}`), .Json)
		v, _ := query.document_value(&h, d, true)
		defer query.release(&h, v)
		testing.expect_value(t, sql.run_doc(&run, v, true, nil, nil), sql.Run_End.Failed)
		testing.expect(t, strings.contains(sql.run_error_message(&run), "boom"))
		// Second error frees prior owned `ec.err_msg` and replaces it cleanly (zero UAF under ASan).
		testing.expect_value(t, sql.run_doc(&run, v, true, nil, nil), sql.Run_End.Failed)
		testing.expect(t, strings.contains(sql.run_error_message(&run), "boom"))

		// `Embed_Var.is_aux` keeps table `x` distinct from lexical `$x`.
		p_ns, cns := sql.compile(`SELECT name, $x AS param_x FROM x ORDER BY name`, {aux_names = {"x"}, visible_vars = {"x"}})
		defer sql.destroy_compile_error(&cns)
		testing.expect_value(t, cns.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_ns)
		dx, _ := json.build(transmute([]u8)string(`[{"name":"ada"},{"name":"bob"}]`), .Json)
		vx, _ := query.document_value(&h, dx, true)
		defer query.release(&h, vx)
		evars := [2]query.Embed_Var{
			{name = "x", value = vx, is_aux = true},
			{name = "x", value = query.int_value(99), is_aux = false},
		}
		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)
		testing.expect_value(t, sql.eval(p_ns, &h, query.NULL, collect_cb, &col, nil, {params = evars[:]}), sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"name":"ada","param_x":99}`)
			testing.expect_value(t, col.rows[1], `{"name":"bob","param_x":99}`)
		}
	}

	// 13. SUBSTR edge cases, strict CAST(... AS INT), case-insensitive ORDINALITY/AS t(Col),
	//     order-independent mixed-type MIN/MAX, ABS(-0.0) on JSON node, ROUND(max(i64)),
	//     leading-zero wide integer literals, and `SELECT *` on `[null]`.
	{
		run_sql_case(
			t,
			`SELECT SUBSTR('abc', 0) AS s0, SUBSTR('abc', -4) AS sm4, SUBSTR('abc', -4, 2) AS sm4_2, SUBSTR('abc', 0, 2) AS s0_2, SUBSTR('abc', -5, 2) AS sm5_2`,
			`null`,
			{`{"s0":"abc","sm4":"abc","sm4_2":"a","s0_2":"a","sm5_2":""}`},
		)
		run_sql_case(t, `SELECT CAST(9223372036854775808 AS INT)`, `null`, nil, want_end = .Failed)
		run_sql_case(t, `SELECT CAST(-9223372036854775809 AS INT)`, `null`, nil, want_end = .Failed)
		run_sql_case(t, `SELECT CAST('-9223372036854775809' AS INT)`, `null`, nil, want_end = .Failed)
		run_sql_case(
			t,
			`SELECT TRY_CAST(-9223372036854775809 AS INT) AS a, TRY_CAST('-9223372036854775809' AS INT) AS b, CAST('3.7' AS INT) AS c, -0009223372036854775808 AS min_lz, ROUND(9223372036854775807) AS rmax`,
			`null`,
			{`{"a":null,"b":null,"c":4,"min_lz":-9223372036854775808,"rmax":9223372036854775807}`},
		)
		run_sql_case(
			t,
			`SELECT ABS(z) AS az FROM _`,
			`[{"z":-0.0}]`,
			{`{"az":0}`},
		)
		run_sql_case(
			t,
			`SELECT UNNEST AS val, ORDINALITY AS ord FROM UNNEST(arr) WITH ORDINALITY ORDER BY ord`,
			`{"arr":["p","q"]}`,
			{`{"val":"p","ord":1}`, `{"val":"q","ord":2}`},
		)
		run_sql_case(
			t,
			`SELECT col AS v, pos AS p FROM UNNEST(arr) WITH ORDINALITY AS t(Col, Pos) ORDER BY p`,
			`{"arr":["x","y"]}`,
			{`{"v":"x","p":1}`, `{"v":"y","p":2}`},
		)
		// Mixed types in MIN/MAX are refused regardless of input order (S3-52a); homogeneous + NaN stay order-independent.
		run_sql_case(t, `SELECT MIN(v) AS mn, MAX(v) AS mx FROM _`, `[{"v":10},{"v":"a"},{"v":true},{"v":2}]`, {}, want_end = .Failed)
		run_sql_case(t, `SELECT MIN(v) AS mn, MAX(v) AS mx FROM _`, `[{"v":"a"},{"v":true},{"v":2},{"v":10}]`, {}, want_end = .Failed)
		// `SELECT *` and `SELECT *, 1 AS k` on `[null]` both consistently emit `"value": null`.
		run_sql_case(t, `SELECT * FROM _`, `[null]`, {`{"value":null}`})
		run_sql_case(t, `SELECT *, 1 AS k FROM _`, `[null]`, {`{"value":null,"k":1}`})
	}

	// 14. Streaming LIMIT stops subsequent `run_doc` calls once satisfied, and failing subquery CTEs leak zero bytes.
	{
		p_lim, c_lim := sql.compile(`SELECT id FROM _ LIMIT 2`)
		defer sql.destroy_compile_error(&c_lim)
		testing.expect_value(t, c_lim.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_lim)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, p_lim, &h), sql.Run_End.Done)
		defer sql.run_destroy(&run)

		d1, _ := json.build(transmute([]u8)string(`[{"id":1},{"id":2},{"id":3}]`), .Json)
		v1, _ := query.document_value(&h, d1, true)
		defer query.release(&h, v1)
		d2, _ := json.build(transmute([]u8)string(`[{"id":4},{"id":5}]`), .Json)
		v2, _ := query.document_value(&h, d2, true)
		defer query.release(&h, v2)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)
		testing.expect_value(t, sql.run_doc(&run, v1, false, collect_cb, &col), sql.Run_End.Stopped)
		testing.expect(t, run.limit_reached)
		testing.expect_value(t, sql.run_doc(&run, v2, false, collect_cb, &col), sql.Run_End.Stopped)
		testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), sql.Run_End.Done)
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
		testing.expect_value(t, c_cte.kind, sql.Error_Kind.None)
		sql.destroy_compile_error(&c_cte)

		th: query.Heap
		query.heap_init(&th, talloc)
		td, _ := json.build(transmute([]u8)string(`[{"id":1},{"id":2}]`), .Json, {}, talloc)
		tv, _ := query.document_value(&th, td, true)
		tcol := Collected{h = &th, rows = make([dynamic]string, talloc), alloc = talloc}
		tend := sql.eval(p_cte, &th, tv, collect_cb, &tcol)
		testing.expect_value(t, tend, sql.Run_End.Failed)
		destroy_collected(&tcol)
		query.release(&th, tv)
		testing.expect_value(t, query.heap_live(&th), u64(0))
		query.heap_destroy(&th)
		sql.destroy_program(p_cte)
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			"subquery CTE failure leaked: allocs=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
	}

	// Embed compile error caret maps directly onto `lit_tok.lo + cerr.offset` (no off-by-one past opening quote).
	{
		reg: query.Embed_Registry
		reg.providers[.Sql] = sql.embed_provider()
		q := `SELECT ~sql('SELECT @') FROM _`
		p_bad, c_bad := sql.compile(q, {embed = &reg})
		defer sql.destroy_compile_error(&c_bad)
		defer sql.destroy_program(p_bad)
		testing.expect_value(t, c_bad.kind, sql.Error_Kind.Syntax)
		want_off := strings.index_byte(q, '@')
		testing.expect_value(t, c_bad.offset, want_off)
	}
}

@(test)
test_like_round_ordinal_merge_and_join_pushdown_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. LIKE / ILIKE with ESCAPE '%' (escaped '%' must match literal '%', not wildcard).
	{
		run_sql_case(
			t,
			`SELECT
				('a' LIKE 'a%%' ESCAPE '%') AS a_a2,
				('' LIKE '%%' ESCAPE '%') AS e_2,
				('a%' LIKE 'a%%' ESCAPE '%') AS ap_a2,
				('a' LIKE 'a%' ESCAPE '%') AS a_a1,
				('a%' LIKE 'a%' ESCAPE '%') AS ap_a1,
				('a_' LIKE 'a%_' ESCAPE '%') AS au_au,
				('ax' LIKE 'a%_' ESCAPE '%') AS ax_au,
				('A%' ILIKE 'a%%' ESCAPE '%') AS il_ap`,
			`null`,
			{`{"a_a2":false,"e_2":false,"ap_a2":true,"a_a1":false,"ap_a1":true,"au_au":true,"ax_au":false,"il_ap":true}`},
		)
	}

	// 2. ROUND NULL propagation before non-numeric precision check.
	{
		run_sql_case(t, `SELECT ROUND(NULL, 'bad') AS a, ROUND(3.14, NULL) AS b`, `null`, {`{"a":null,"b":null}`})
		run_sql_case(t, `SELECT ROUND(3.14, 'bad') AS a`, `null`, nil, want_end = .Failed)
	}

	// 3. 32-bit-safe GROUP BY / ORDER BY ordinals and out-of-range array indices (no i64->i32 wrap on wasm32).
	{
		for bad in ([?]string{
			`SELECT a FROM _ GROUP BY 4294967297`,
			`SELECT a FROM _ ORDER BY 4294967297`,
		}) {
			p, cerr := sql.compile(bad)
			defer sql.destroy_compile_error(&cerr)
			defer sql.destroy_program(p)
			testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
		}
		run_sql_case(
			t,
			`SELECT arr[4294967296] AS hi, arr[-4294967296] AS lo FROM _`,
			`[{"arr":[10,20]}]`,
			{`{"hi":null,"lo":null}`},
		)
	}

	// 4. Iterative `sql_group_equal` & `copy_value_to_heap` on deeply nested values (depth 200) across `run_merge_groups`.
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
		defer sql.destroy_compile_error(&cerr)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p)
		testing.expect(t, sql.is_parallel_algebraic_group(p))

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		talloc := mem.tracking_allocator(&track)

		h1, h2: query.Heap
		query.heap_init(&h1, talloc, depth = 512)
		query.heap_init(&h2, talloc, depth = 512)

		r1, r2: sql.Run
		testing.expect_value(t, sql.run_init(&r1, p, &h1, nil, {budget = {depth = 512}}), sql.Run_End.Done)
		testing.expect_value(t, sql.run_init(&r2, p, &h2, nil, {budget = {depth = 512}}), sql.Run_End.Done)

		d1, _ := json.build(transmute([]u8)deep_row, .Json, {budget = {depth = 512}}, talloc)
		v1, _ := query.document_value(&h1, d1, true)
		testing.expect_value(t, sql.run_doc(&r1, v1, true, nil, nil), sql.Run_End.Done)
		query.release(&h1, v1)

		d2, _ := json.build(transmute([]u8)deep_row, .Json, {budget = {depth = 512}}, talloc)
		v2, _ := query.document_value(&h2, d2, true)
		testing.expect_value(t, sql.run_doc(&r2, v2, true, nil, nil), sql.Run_End.Done)
		query.release(&h2, v2)

		testing.expect_value(t, sql.run_merge_groups(&r1, &r2), sql.Run_End.Done)

		col := Collected{h = &h1, rows = make([dynamic]string, talloc), alloc = talloc}
		testing.expect_value(t, sql.run_finish(&r1, collect_cb, &col), sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect(t, strings.contains(col.rows[0], `"n":2`))
			testing.expect(t, strings.contains(col.rows[0], `"s":20`))
		}
		destroy_collected(&col)
		sql.run_destroy(&r2)
		sql.run_destroy(&r1)
		testing.expect_value(t, query.heap_live(&h1), u64(0))
		testing.expect_value(t, query.heap_live(&h2), u64(0))
		query.heap_destroy(&h1)
		query.heap_destroy(&h2)
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			"deep merge leaked: allocs=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
	}

	// 5. Nil-guard checks on `run_init` / `eval_where`, and OOM check on `compile` with `nil_allocator`.
	{
		testing.expect_value(t, sql.run_init(nil, nil, nil), sql.Run_End.Failed)
		p, cerr := sql.compile(`SELECT a FROM _ WHERE a > 0`)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		matched, wend := sql.eval_where(p, nil, query.NULL)
		testing.expect(t, !matched)
		testing.expect_value(t, wend, sql.Run_End.Failed)

		p_oom, c_oom := sql.compile(`SELECT a FROM _ WHERE a > 0`, {}, mem.nil_allocator())
		defer sql.destroy_compile_error(&c_oom)
		defer sql.destroy_program(p_oom)
		testing.expect_value(t, c_oom.kind, sql.Error_Kind.Memory)
	}

	// 6. `pre_where` join pushdown preserves semantics across INNER, LEFT, RIGHT, FULL, and throwing WHERE conjuncts,
	//    and duplicate explicit SELECT aliases still overwrite cleanly.
	{
		p_inner, c1 := sql.compile(
			`SELECT l.id, r.tag FROM _ l JOIN rhs r ON l.k = r.k WHERE l.v > 0 AND 1 / 0 = 1`,
			{aux_names = {"rhs"}},
		)
		defer sql.destroy_compile_error(&c1)
		testing.expect_value(t, c1.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_inner)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		dl, _ := json.build(transmute([]u8)string(`[{"id":1,"k":"miss","v":5}]`), .Json)
		vl, _ := query.document_value(&h, dl, true)
		defer query.release(&h, vl)
		dr, _ := json.build(transmute([]u8)string(`[{"k":"other","tag":"x"}]`), .Json)
		vr, _ := query.document_value(&h, dr, true)
		defer query.release(&h, vr)
		aux := [1]sql.Aux_Table{{name = "rhs", value = vr}}
		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)
		// Unmatched left row must NOT trigger `1 / 0` from `post_where`.
		testing.expect_value(t, sql.eval(p_inner, &h, vl, collect_cb, &col, aux[:]), sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 0)

		// LEFT JOIN with pure table-0 WHERE pushdown + unmatched left row.
		p_left, c2 := sql.compile(
			`SELECT l.id, r.tag FROM _ l LEFT JOIN rhs r ON l.k = r.k WHERE l.v >= 10 ORDER BY l.id`,
			{aux_names = {"rhs"}},
		)
		defer sql.destroy_compile_error(&c2)
		testing.expect_value(t, c2.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_left)
		dl2, _ := json.build(transmute([]u8)string(`[{"id":1,"k":"other","v":5},{"id":2,"k":"miss","v":10},{"id":3,"k":"other","v":20}]`), .Json)
		vl2, _ := query.document_value(&h, dl2, true)
		defer query.release(&h, vl2)
		testing.expect_value(t, sql.eval(p_left, &h, vl2, collect_cb, &col, aux[:]), sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"id":2,"tag":null}`)
			testing.expect_value(t, col.rows[1], `{"id":3,"tag":"x"}`)
		}

		// Duplicate explicit SELECT alias disambiguates with `_2` instead of silently overwriting.
		run_sql_case(t, `SELECT a AS x, b AS x FROM _`, `[{"a":1,"b":2}]`, {`{"x":1,"x_2":2}`})
	}
}

@(test)
sql_window_subquery_and_recursive_cte_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Unused named WINDOW containing an aggregate does not mark the query as grouped/aggregated.
	run_sql_case(
		t,
		`SELECT id FROM _ WINDOW w AS (ORDER BY SUM(v))`,
		`[{"id":1,"v":10},{"id":2,"v":20}]`,
		{`{"id":1}`, `{"id":2}`},
	)
	run_sql_case(
		t,
		`SELECT 1 AS c FROM _ WINDOW w AS (ORDER BY SUM(v))`,
		`[{"id":1,"v":10},{"id":2,"v":20},{"id":3,"v":30}]`,
		{`{"c":1}`, `{"c":1}`, `{"c":1}`},
	)
	// Referenced named WINDOW with an aggregate still registers the aggregate and evaluates correctly.
	run_sql_case(
		t,
		`SELECT g, ROW_NUMBER() OVER w AS rn FROM _ GROUP BY g WINDOW w AS (ORDER BY SUM(v)) ORDER BY rn`,
		`[{"g":"a","v":10},{"g":"a","v":20},{"g":"b","v":5}]`,
		{`{"g":"b","rn":1}`, `{"g":"a","rn":2}`},
	)
	// Unused named WINDOW definitions are still validated (cyclic reference, bad frame, nested window).
	for bad_q in ([?]string{
		`SELECT id FROM _ WINDOW w AS (w)`,
		`SELECT id FROM _ WINDOW w AS (ROWS BETWEEN 1 FOLLOWING AND 1 PRECEDING)`,
		`SELECT id FROM _ WINDOW w AS (ORDER BY ROW_NUMBER() OVER ())`,
	}) {
		p, cerr := sql.compile(bad_q)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expectf(t, cerr.kind == .Semantic, "expected semantic error for %q, got %v", bad_q, cerr.kind)
	}

	// 2. Correlated subquery inside a nested grouped subquery referencing an unqualified outer-outer column succeeds.
	run_sql_case(
		t,
		`SELECT o.id, (SELECT COUNT(*) + (SELECT COUNT(*) FROM UNNEST(tags)) FROM items AS i GROUP BY i.k LIMIT 1) AS total FROM _ AS o`,
		`[{"id":1,"tags":["a","b"]},{"id":2,"tags":["x"]}]`,
		{`{"id":1,"total":4}`, `{"id":2,"total":3}`},
		copts = {aux_names = {"items"}},
		aux_names = {"items"},
		aux_jsons = {`[{"k":1},{"k":1}]`},
	)

	// 3. Grouped query with correlated references inside PIVOT/UNPIVOT/DESCRIBE/SUMMARIZE rejects ungrouped outer columns.
	for bad_sub in ([?]string{
		`SELECT a.k, (SELECT COUNT(*) FROM (DESCRIBE UNNEST(a.items))) FROM _ AS a GROUP BY a.k`,
		`SELECT a.k, (SELECT COUNT(*) FROM (SUMMARIZE UNNEST(a.items))) FROM _ AS a GROUP BY a.k`,
		`SELECT a.k, (SELECT COUNT(*) FROM (UNPIVOT UNNEST(a.items) ON x, y)) FROM _ AS a GROUP BY a.k`,
		`SELECT a.k, (SELECT COUNT(*) FROM (PIVOT UNNEST(a.items) ON c USING COUNT(*))) FROM _ AS a GROUP BY a.k`,
	}) {
		p, cerr := sql.compile(bad_sub)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expectf(t, cerr.kind == .Semantic, "expected semantic error for %q, got %v", bad_sub, cerr.kind)
	}

	// Non-lateral derived table inside a correlated subquery has its own isolated outer scope and does not false-positive.
	run_sql_case(
		t,
		`SELECT a.k, (SELECT COUNT(*) FROM (SELECT (SELECT COUNT(*) FROM _ AS t WHERE t.id = u.id) AS c FROM _ AS u) AS d) AS n FROM _ AS a GROUP BY a.k`,
		`[{"k":"x","id":1},{"k":"x","id":2}]`,
		{`{"k":"x","n":2}`},
	)

	// 4. Recursive CTE validates column counts when the lead branch is empty and a later anchor branch yields rows.
	run_sql_case(
		t,
		`WITH RECURSIVE r AS (SELECT * FROM _ WHERE false UNION ALL SELECT * FROM _ UNION ALL SELECT * FROM r WHERE false) SELECT * FROM r`,
		`[{"a":1},{"a":2,"b":3}]`,
		nil,
		want_end = .Failed,
	)
	run_sql_case(
		t,
		`WITH RECURSIVE r AS (SELECT * FROM _ WHERE false UNION ALL SELECT * FROM _ UNION ALL SELECT * FROM r WHERE false) SELECT * FROM r ORDER BY a`,
		`[{"a":2},{"a":1}]`,
		{`{"a":1}`, `{"a":2}`},
	)
}

@(test)
sql_ambiguity_hints_budget_division_and_distinct :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. S1-01: Compile-time explicit column alias ambiguity and runtime schemaless multi-table ambiguity.
	{
		p_amb, cerr := sql.compile(`SELECT id FROM (SELECT 1) AS a(id) JOIN (SELECT 1) AS b(id) ON a.id = b.id`)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p_amb)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
		testing.expect(t, strings.contains(cerr.message, "ambiguous column reference"), cerr.message)

		// Runtime ambiguity in ON and SELECT.
		run_sql_case(
			t,
			`SELECT a.id FROM _ a JOIN b ON id = id`,
			`[{"id":1,"x":10}]`,
			nil,
			copts = {aux_names = {"b"}},
			aux_names = {"b"},
			aux_jsons = {`[{"id":1,"y":20}]`},
			want_end = .Failed,
		)
		run_sql_case(
			t,
			`SELECT id FROM _ a JOIN b ON a.id = b.id`,
			`[{"id":1,"x":10}]`,
			nil,
			copts = {aux_names = {"b"}},
			aux_names = {"b"},
			aux_jsons = {`[{"id":1,"y":20}]`},
			want_end = .Failed,
		)

		// Check exact error message for runtime ambiguity and unknown column hint (S3-52(e)).
		{
			p, ce := sql.compile(`SELECT id FROM _ a JOIN b ON a.id = b.id`, {aux_names = {"b"}})
			defer sql.destroy_compile_error(&ce)
			testing.expect_value(t, ce.kind, sql.Error_Kind.None)
			defer sql.destroy_program(p)

			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer {
				testing.expect_value(t, query.heap_live(&h), u64(0))
				query.heap_destroy(&h)
			}
			da, _ := json.build(transmute([]u8)string(`[{"id":1,"x":10}]`), .Json)
			va, _ := query.document_value(&h, da, true)
			defer query.release(&h, va)
			db, _ := json.build(transmute([]u8)string(`[{"id":1,"y":20}]`), .Json)
			vb, _ := query.document_value(&h, db, true)
			defer query.release(&h, vb)
			aux := [1]sql.Aux_Table{{name = "b", value = vb}}

			run: sql.Run
			testing.expect_value(t, sql.run_init(&run, p, &h, aux[:]), sql.Run_End.Done)
			defer sql.run_destroy(&run)
			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&col)
			testing.expect_value(t, sql.run_doc(&run, va, false, collect_cb, &col), sql.Run_End.Failed)
			testing.expect_value(t, sql.run_error_message(&run), "ambiguous column: id (qualify with table alias)")
		}
		{
			p, ce := sql.compile(`SELECT nope FROM _`)
			defer sql.destroy_compile_error(&ce)
			testing.expect_value(t, ce.kind, sql.Error_Kind.None)
			defer sql.destroy_program(p)

			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer {
				testing.expect_value(t, query.heap_live(&h), u64(0))
				query.heap_destroy(&h)
			}
			d, _ := json.build(transmute([]u8)string(`[{"a":1}]`), .Json)
			v, _ := query.document_value(&h, d, true)
			defer query.release(&h, v)
			run: sql.Run
			testing.expect_value(t, sql.run_init(&run, p, &h), sql.Run_End.Done)
			defer sql.run_destroy(&run)
			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&col)
			testing.expect_value(t, sql.run_doc(&run, v, false, collect_cb, &col), sql.Run_End.Failed)
			testing.expect_value(t, sql.run_error_message(&run), "unknown column: nope (pass --null-missing-columns to treat missing fields as NULL)")
		}

		// JOIN ... USING (id) is allowed (including FULL JOIN coalescing non-null right key when left is null)
		// and non-overlapping LEFT JOIN column is allowed.
		run_sql_case(
			t,
			`SELECT id, x, y FROM _ JOIN b USING (id) ORDER BY id`,
			`[{"id":1,"x":10},{"id":2,"x":20}]`,
			{`{"id":1,"x":10,"y":"a"}`},
			copts = {aux_names = {"b"}},
			aux_names = {"b"},
			aux_jsons = {`[{"id":1,"y":"a"},{"id":3,"y":"c"}]`},
		)
		run_sql_case(
			t,
			`SELECT id, x, y FROM _ FULL JOIN b USING (id) ORDER BY id`,
			`[{"id":1,"x":10},{"id":2,"x":20}]`,
			{
				`{"id":1,"x":10,"y":"a"}`,
				`{"id":2,"x":20,"y":null}`,
				`{"id":3,"x":null,"y":"c"}`,
			},
			copts = {aux_names = {"b"}},
			aux_names = {"b"},
			aux_jsons = {`[{"id":1,"y":"a"},{"id":3,"y":"c"}]`},
		)
		run_sql_case(
			t,
			`SELECT id, x, y, z FROM _ JOIN b USING (id) JOIN c USING (id) ORDER BY id`,
			`[{"id":1,"x":10}]`,
			{`{"id":1,"x":10,"y":"a","z":true}`},
			copts = {aux_names = {"b", "c"}},
			aux_names = {"b", "c"},
			aux_jsons = {`[{"id":1,"y":"a"}]`, `[{"id":1,"z":true}]`},
		)
		run_sql_case(
			t,
			`SELECT a.id, y FROM _ a LEFT JOIN b ON a.id = b.id ORDER BY a.id`,
			`[{"id":1,"x":10},{"id":2,"x":20}]`,
			{`{"id":1,"y":"a"}`, `{"id":2,"y":null}`},
			copts = {aux_names = {"b"}},
			aux_names = {"b"},
			aux_jsons = {`[{"id":1,"y":"a"}]`},
		)
	}

	// 2. S1-02: CSV string-vs-number static hint (`program_has_field_num_cmp`) and runtime `saw_str_num_cmp`.
	{
		for q in ([?]string{
			`SELECT * FROM 'data.csv' WHERE age > 30`,
			`SELECT * FROM _ WHERE age IN (10, 20)`,
			`SELECT * FROM _ JOIN rhs r ON _.id = r.id WHERE r.age = 42`,
		}) {
			p, ce := sql.compile(q, {aux_names = {"rhs"}})
			defer sql.destroy_compile_error(&ce)
			testing.expect_value(t, ce.kind, sql.Error_Kind.None)
			defer sql.destroy_program(p)
			testing.expect(t, sql.program_has_field_num_cmp(p), q)
		}

		// Runtime flag sets on string-vs-number comparisons and stays false for matching types.
		for tc in ([?]struct {
			q:        string,
			doc:      string,
			want_saw: bool,
		}{
			{`SELECT * FROM _ WHERE age > 30`, `[{"age":"40"}]`, true},
			{`SELECT * FROM _ WHERE age = 30`, `[{"age":"30"}]`, true},
			{`SELECT * FROM _ WHERE age IN (30, 40)`, `[{"age":"40"}]`, true},
			{`SELECT * FROM _ WHERE age BETWEEN 10 AND 50`, `[{"age":"40"}]`, true},
			{`SELECT * FROM _ WHERE age > 30`, `[{"age":40}]`, false},
			{`SELECT * FROM _ WHERE age > '30'`, `[{"age":"40"}]`, false},
		}) {
			p, ce := sql.compile(tc.q)
			defer sql.destroy_compile_error(&ce)
			testing.expect_value(t, ce.kind, sql.Error_Kind.None)
			defer sql.destroy_program(p)

			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer {
				testing.expect_value(t, query.heap_live(&h), u64(0))
				query.heap_destroy(&h)
			}
			d, _ := json.build(transmute([]u8)tc.doc, .Json)
			v, _ := query.document_value(&h, d, true)
			defer query.release(&h, v)
			run: sql.Run
			testing.expect_value(t, sql.run_init(&run, p, &h), sql.Run_End.Done)
			defer sql.run_destroy(&run)
			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&col)
			testing.expect_value(t, sql.run_doc(&run, v, false, collect_cb, &col), sql.Run_End.Done)
			testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), sql.Run_End.Done)
			testing.expect_value(t, sql.run_saw_str_num_cmp(&run), tc.want_saw)
		}
	}

	// 3. S2-17: SQL join expansion budget (`budget.expansion`).
	{
		p, ce := sql.compile(`SELECT a.id AS aid, b.id AS bid FROM _ a CROSS JOIN b`, {aux_names = {"b"}})
		defer sql.destroy_compile_error(&ce)
		testing.expect_value(t, ce.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		da, _ := json.build(transmute([]u8)string(`[{"id":1},{"id":2},{"id":3}]`), .Json)
		va, _ := query.document_value(&h, da, true)
		defer query.release(&h, va)
		db, _ := json.build(transmute([]u8)string(`[{"id":10},{"id":20},{"id":30}]`), .Json)
		vb, _ := query.document_value(&h, db, true)
		defer query.release(&h, vb)
		aux := [1]sql.Aux_Table{{name = "b", value = vb}}

		// Expansion budget 5 < 3*3=9 fails with .Exceeded and expected message.
		{
			run: sql.Run
			testing.expect_value(t, sql.run_init(&run, p, &h, aux[:], {budget = {expansion = 5}}), sql.Run_End.Done)
			defer sql.run_destroy(&run)
			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&col)
			testing.expect_value(t, sql.run_doc(&run, va, false, collect_cb, &col), sql.Run_End.Exceeded)
			testing.expect_value(t, sql.run_error_message(&run), "join expansion exceeded limit")
		}
		// Expansion budget 9 == 3*3 succeeds.
		{
			run: sql.Run
			testing.expect_value(t, sql.run_init(&run, p, &h, aux[:], {budget = {expansion = 9}}), sql.Run_End.Done)
			defer sql.run_destroy(&run)
			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&col)
			testing.expect_value(t, sql.run_doc(&run, va, false, collect_cb, &col), sql.Run_End.Done)
			testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), sql.Run_End.Done)
			testing.expect_value(t, len(col.rows), 9)
		}
	}

	// 4. S3-52(a): MIN/MAX over mixed types fails cleanly (single-run and parallel merge); booleans still succeed.
	{
		run_sql_case(t, `SELECT MIN(v) AS lo FROM _`, `[{"v":1},{"v":"two"}]`, nil, want_end = .Failed)
		run_sql_case(t, `SELECT MAX(v) AS hi FROM _`, `[{"v":"two"},{"v":1}]`, nil, want_end = .Failed)
		run_sql_case(t, `SELECT MIN(v) AS lo, MAX(v) AS hi FROM _`, `[{"v":true},{"v":false}]`, {`{"lo":false,"hi":true}`})

		// Cross-worker group merge detects mixed types too.
		p, ce := sql.compile(`SELECT g, MIN(v) AS lo FROM _ GROUP BY g`)
		defer sql.destroy_compile_error(&ce)
		testing.expect_value(t, ce.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p)

		h1, h2: query.Heap
		query.heap_init(&h1, context.allocator)
		query.heap_init(&h2, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h1), u64(0))
			testing.expect_value(t, query.heap_live(&h2), u64(0))
			query.heap_destroy(&h1)
			query.heap_destroy(&h2)
		}
		d1, _ := json.build(transmute([]u8)string(`[{"g":"a","v":1}]`), .Json)
		d2, _ := json.build(transmute([]u8)string(`[{"g":"a","v":"two"}]`), .Json)
		v1, _ := query.document_value(&h1, d1, true); defer query.release(&h1, v1)
		v2, _ := query.document_value(&h2, d2, true); defer query.release(&h2, v2)
		r1, r2: sql.Run
		testing.expect_value(t, sql.run_init(&r1, p, &h1), sql.Run_End.Done)
		testing.expect_value(t, sql.run_init(&r2, p, &h2), sql.Run_End.Done)
		defer sql.run_destroy(&r1)
		defer sql.run_destroy(&r2)
		testing.expect_value(t, sql.run_doc(&r1, v1, false, nil, nil), sql.Run_End.Done)
		testing.expect_value(t, sql.run_doc(&r2, v2, false, nil, nil), sql.Run_End.Done)
		testing.expect_value(t, sql.run_merge_groups(&r1, &r2), sql.Run_End.Failed)
		testing.expect_value(t, sql.run_error_message(&r1), "MIN/MAX cannot compare mixed types")
	}

	// 5. S3-52(c): Consistent float division `/` and tag/form-based `TYPEOF`.
	{
		run_sql_case(
			t,
			`SELECT TYPEOF(6 / 2) AS t1, TYPEOF(7 / 2) AS t2, (6 / 2) = 3 AS eq3, 6 / 2 AS q1, 7 / 2 AS q2, TYPEOF(CAST(6 AS FLOAT)) AS tf, TYPEOF(6) AS ti, TYPEOF(6.0) AS tl`,
			`null`,
			{`{"t1":"float","t2":"float","eq3":true,"q1":3,"q2":3.5,"tf":"float","ti":"integer","tl":"float"}`},
		)
		run_sql_case(t, `SELECT 6 / 0`, `null`, nil, want_end = .Failed)
		run_sql_case(
			t,
			`SELECT TYPEOF(i) AS ti, TYPEOF(f) AS tf FROM _`,
			`[{"i":6,"f":6.0}]`,
			{`{"ti":"integer","tf":"float"}`},
		)
	}

	// 6. S3-53: SELECT DISTINCT with ORDER BY rejects non-selected expressions and allows selected/derived ones.
	{
		for bad_q in ([?]string{
			`SELECT DISTINCT a FROM _ ORDER BY b`,
			`SELECT DISTINCT a FROM _ ORDER BY a + b`,
			`SELECT DISTINCT dept FROM _ GROUP BY dept ORDER BY COUNT(*)`,
			`SELECT DISTINCT a FROM _ ORDER BY (SELECT 1)`,
		}) {
			p, cerr := sql.compile(bad_q)
			defer sql.destroy_compile_error(&cerr)
			defer sql.destroy_program(p)
			testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
			testing.expect_value(t, cerr.message, "ORDER BY expressions must appear in SELECT list when using DISTINCT")
		}

		run_sql_case(
			t,
			`SELECT DISTINCT d FROM _ ORDER BY LOWER(d)`,
			`[{"d":"B","k":1},{"d":"a","k":2},{"d":"B","k":3}]`,
			{`{"d":"a"}`, `{"d":"B"}`},
		)
		run_sql_case(
			t,
			`SELECT DISTINCT a AS x FROM _ ORDER BY x DESC`,
			`[{"a":1,"b":9},{"a":2,"b":1},{"a":1,"b":2}]`,
			{`{"x":2}`, `{"x":1}`},
		)
		run_sql_case(
			t,
			`SELECT DISTINCT * FROM _ ORDER BY b`,
			`[{"a":1,"b":2},{"a":1,"b":1},{"a":1,"b":2}]`,
			{`{"a":1,"b":1}`, `{"a":1,"b":2}`},
		)
		run_sql_case(
			t,
			`SELECT DISTINCT t.* FROM _ t ORDER BY t.b`,
			`[{"a":1,"b":2},{"a":1,"b":1},{"a":1,"b":2}]`,
			{`{"a":1,"b":1}`, `{"a":1,"b":2}`},
		)
		run_sql_case(
			t,
			`SELECT DISTINCT dept, COUNT(*) AS c FROM _ GROUP BY dept ORDER BY COUNT(*) DESC, dept`,
			`[{"dept":"a"},{"dept":"b"},{"dept":"b"}]`,
			{`{"dept":"b","c":2}`, `{"dept":"a","c":1}`},
		)
	}
}

@(test)
sql_unbound_param_permissive_join_and_static_aux :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Unbound `$param` in expression and LIMIT/OFFSET fails with named parameter error instead of NULL.
	{
		for tc in ([?]struct{ query, want_msg: string }{
			{`SELECT $x AS x`, `unbound SQL parameter '$x'`},
			{`SELECT 1 LIMIT $lim`, `unbound SQL parameter '$lim'`},
			{`SELECT 1 OFFSET $off`, `unbound SQL parameter '$off'`},
		}) {
			prog, cerr := sql.compile(tc.query)
			defer sql.destroy_compile_error(&cerr)
			testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
			defer sql.destroy_program(prog)

			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer {
				query.clear_error(&h)
				testing.expect_value(t, query.heap_live(&h), u64(0))
				query.heap_destroy(&h)
			}
			run: sql.Run
			init_end := sql.run_init(&run, prog, &h)
			defer sql.run_destroy(&run)
			end := init_end
			if end == .Done {
				end = sql.run_doc(&run, query.NULL, false, proc(_: rawptr, _: query.Value) -> bool { return true }, nil)
			}
			testing.expect_value(t, end, sql.Run_End.Failed)
			testing.expect_value(t, sql.run_error_message(&run), tc.want_msg)
		}

		// Bound `$x` still evaluates normally.
		run_sql_case(
			t,
			`SELECT $x AS x`,
			`null`,
			{`{"x":42}`},
			params_names = {"x"},
			params_jsons = {"42"},
		)
	}

	// 2. Permissive unquoted paths and unqualified multi-table paths request whole rows so partial scans never taint.
	{
		p_perm, c_perm := sql.compile(`SELECT a FROM _`, {permissive = true})
		defer sql.destroy_compile_error(&c_perm)
		testing.expect_value(t, c_perm.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_perm)
		testing.expect_value(t, p_perm.plan.main.mode, query.Demand_Mode.Whole)
		testing.expect_value(t, p_perm.doc_plan.main.mode, query.Demand_Mode.Whole)

		p_join, c_join := sql.compile(`SELECT w FROM l JOIN rw ON l.id = rw.id`, {aux_names = {"l", "rw"}})
		defer sql.destroy_compile_error(&c_join)
		testing.expect_value(t, c_join.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_join)
		for au in p_join.plan.aux {
			testing.expect_value(t, au.demand.mode, query.Demand_Mode.Whole)
		}

		// Unqualified column existing only in right joined table resolves cleanly.
		run_sql_case(
			t,
			`SELECT w FROM l JOIN rw ON l.id = rw.id`,
			`null`,
			{`{"w":99}`},
			copts = {aux_names = {"l", "rw"}},
			aux_names = {"l", "rw"},
			aux_jsons = {`[{"id":1,"x":10}]`, `[{"id":1,"w":99}]`},
		)
	}

	// 3. Ambiguous unqualified columns across joins fail (exact, case-insensitive, nested, 3-way) unless USING-coalesced.
	{
		run_sql_case(
			t,
			`SELECT v FROM l JOIN r ON l.id = r.id`,
			`null`,
			nil,
			copts = {aux_names = {"l", "r"}},
			aux_names = {"l", "r"},
			aux_jsons = {`[{"id":1,"v":"a"}]`, `[{"id":1,"v":"b"}]`},
			want_end = .Failed,
		)
		run_sql_case(
			t,
			`SELECT v FROM l JOIN r ON l.id = r.id`,
			`null`,
			nil,
			copts = {aux_names = {"l", "r"}},
			aux_names = {"l", "r"},
			aux_jsons = {`[{"id":1,"v":"a"}]`, `[{"id":1,"V":"b"}]`},
			want_end = .Failed,
		)
		run_sql_case(
			t,
			`SELECT v.x FROM l JOIN r ON l.id = r.id`,
			`null`,
			nil,
			copts = {aux_names = {"l", "r"}},
			aux_names = {"l", "r"},
			aux_jsons = {`[{"id":1,"v":{"x":1}}]`, `[{"id":1,"v":{"y":2}}]`},
			want_end = .Failed,
		)
		run_sql_case(
			t,
			`SELECT v FROM l JOIN r USING (v)`,
			`null`,
			{`{"v":"a"}`},
			copts = {aux_names = {"l", "r"}},
			aux_names = {"l", "r"},
			aux_jsons = {`[{"id":1,"v":"a"}]`, `[{"id":1,"v":"a"}]`},
		)
	}

	// 4. `static_paths` extracts columns for single file/named `.Aux` tables by default, and skips them when `include_single_aux = false` or on multi-table aux joins.
	{
		p_file, c_file := sql.compile(`SELECT nmae FROM 'emp.csv'`)
		defer sql.destroy_compile_error(&c_file)
		testing.expect_value(t, c_file.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_file)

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

		p_named, c_named := sql.compile(`SELECT nmae FROM emp`, {aux_names = {"emp"}})
		defer sql.destroy_compile_error(&c_named)
		testing.expect_value(t, c_named.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_named)
		paths_named, err_named := sql.static_paths(p_named)
		testing.expect(t, err_named == nil)
		defer query.destroy_demand_paths(paths_named, context.allocator)
		testing.expect_value(t, len(paths_named), 1)

		// Multi-table aux join does not attribute columns to a single checked schema.
		p_multi, c_multi := sql.compile(`SELECT a.id, b.other FROM 'a.csv' a JOIN 'b.csv' b ON a.id = b.id`)
		defer sql.destroy_compile_error(&c_multi)
		testing.expect_value(t, c_multi.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p_multi)
		paths_multi, err_multi := sql.static_paths(p_multi)
		testing.expect(t, err_multi == nil)
		defer query.destroy_demand_paths(paths_multi, context.allocator)
		testing.expect_value(t, len(paths_multi), 0)
	}
}
