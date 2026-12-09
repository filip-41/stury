package sql_tests

import "base:runtime"
import "core:testing"
import "stury:formats/json"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:testkit"

@(private)
Collected :: struct {
	h:     ^query.Heap,
	rows:  [dynamic]string,
	alloc: runtime.Allocator,
}

@(private)
destroy_collected :: proc(c: ^Collected) {
	for s in c.rows {
		delete(s, c.alloc)
	}
	delete(c.rows)
}

@(private)
collect_cb :: proc(data: rawptr, v: query.Value) -> bool {
	c := (^Collected)(data)
	defer query.release(c.h, v)
	buf := make([dynamic]u8, 0, 32, c.alloc)
	_ = query.write_json(c.h, &buf, v, {})
	append(&c.rows, string(buf[:]))
	return true
}

@(private = "file")
eval_json_sql :: proc(
	t: ^testing.T,
	src_sql: string,
	json_doc: string,
	want: []string,
	is_framed := false,
	aux_names: []string = nil,
	aux_jsons: []string = nil,
	permissive := false,
	loc := #caller_location,
) {
	prog, cerr := sql.compile(src_sql, {aux_names = aux_names, permissive = permissive})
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

	doc, err := json.build(transmute([]u8)json_doc, .Json)
	testing.expect(t, err == nil, loc = loc)
	root, st := query.document_value(&h, doc, true)
	testing.expect_value(t, st, query.Status.Ok, loc = loc)
	defer query.release(&h, root)

	col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
	defer destroy_collected(&col)

	run: sql.Run
	init_end := sql.run_init(&run, prog, &h, aux_tables)
	testing.expect_value(t, init_end, sql.Run_End.Done, loc = loc)
	defer sql.run_destroy(&run)

	end := sql.run_doc(&run, root, is_framed_row = is_framed, emit = collect_cb, data = &col)
	if end == .Done {
		end = sql.run_finish(&run, collect_cb, &col)
	}
	testing.expect_value(t, end, sql.Run_End.Done, loc = loc)
	testing.expect_value(t, len(col.rows), len(want), loc = loc)
	for i in 0 ..< min(len(col.rows), len(want)) {
		testing.expect_value(t, col.rows[i], want[i], loc = loc)
	}
}

@(test)
select_projection_aliases_and_from_forms :: proc(t: ^testing.T) {
	testkit.deadline(t)

	data := `[
		{"id":1,"name":"ada","meta":{"city":"london"},"tags":["a","b"]},
		{"id":2,"name":"grace","meta":{"city":"nyc"},"tags":["x"]}
	]`

	// Basic SELECT with AS, implicit alias, nested path, array index.
	eval_json_sql(
		t,
		`SELECT id, name AS who, meta.city city, tags[0] AS first_tag, tags[-1] AS last_tag FROM _`,
		data,
		{
			`{"id":1,"who":"ada","city":"london","first_tag":"a","last_tag":"b"}`,
			`{"id":2,"who":"grace","city":"nyc","first_tag":"x","last_tag":"x"}`,
		},
	)

	// SELECT * and qualified table.* plus computed column (permissive allows arbitrary FROM alias).
	eval_json_sql(
		t,
		`SELECT t.*, t.id * 10 AS scaled FROM data t WHERE t.id = 2`,
		data,
		{`{"id":2,"name":"grace","meta":{"city":"nyc"},"tags":["x"],"scaled":20}`},
		permissive = true,
	)

	// Omitted FROM on a single framed row.
	eval_json_sql(
		t,
		`SELECT id, name`,
		`{"id":7,"name":"linus","extra":true}`,
		{`{"id":7,"name":"linus"}`},
		is_framed = true,
	)

	// Nested FROM _.items path inside a single object document.
	nested := `{"store":{"items":[{"sku":"a","qty":2},{"sku":"b","qty":5}]}}`
	eval_json_sql(
		t,
		`SELECT sku, qty FROM _.store.items WHERE qty > 3`,
		nested,
		{`{"sku":"b","qty":5}`},
	)

	// Literal-only SELECT without FROM (null input).
	eval_json_sql(
		t,
		`SELECT 1 + 2 * 3 AS math, 'hi' || '!' AS greet`,
		`null`,
		{`{"math":7,"greet":"hi!"}`},
		is_framed = true,
	)
}

@(test)
three_valued_null_logic :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Truth table for AND / OR / NOT with NULL, plus IS [NOT] NULL / TRUE / FALSE.
	eval_json_sql(
		t,
		`SELECT
			(TRUE AND NULL) AS t_and_n,
			(FALSE AND NULL) AS f_and_n,
			(TRUE OR NULL) AS t_or_n,
			(FALSE OR NULL) AS f_or_n,
			(NOT NULL) AS not_n,
			(NULL = NULL) AS n_eq_n,
			(NULL != 5) AS n_ne_5,
			(NULL < 5) AS n_lt_5,
			(NULL IS NULL) AS is_n,
			(NULL IS NOT NULL) AS is_nn,
			(TRUE IS TRUE) AS is_t,
			(NULL IS NOT TRUE) AS n_is_nt,
			(FALSE IS FALSE) AS is_f`,
		`{}`,
		{`{"t_and_n":null,"f_and_n":false,"t_or_n":true,"f_or_n":null,"not_n":null,"n_eq_n":null,"n_ne_5":null,"n_lt_5":null,"is_n":true,"is_nn":false,"is_t":true,"n_is_nt":true,"is_f":true}`},
		is_framed = true,
	)

	// SQL IN / NOT IN with NULL semantics:
	//   1 IN (1, NULL) -> TRUE
	//   2 IN (1, NULL) -> NULL
	//   2 NOT IN (1, NULL) -> NULL (NOT true!)
	//   2 NOT IN (1, 3) -> TRUE
	eval_json_sql(
		t,
		`SELECT
			(1 IN (1, NULL)) AS a,
			(2 IN (1, NULL)) AS b,
			(2 NOT IN (1, NULL)) AS c,
			(2 NOT IN (1, 3)) AS d,
			(NULL IN (1, 2)) AS e`,
		`{}`,
		{`{"a":true,"b":null,"c":null,"d":true,"e":null}`},
		is_framed = true,
	)

	// WHERE rejects both FALSE and UNKNOWN (NULL) — including `x != 5` and `x < 5` when x is NULL or missing (under permissive mode)!
	rows := `[{"id":1,"x":3},{"id":2,"x":5},{"id":3,"x":null},{"id":4}]`
	eval_json_sql(t, `SELECT id FROM _ WHERE x != 5`, rows, {`{"id":1}`}, permissive = true)
	eval_json_sql(t, `SELECT id FROM _ WHERE x < 5`, rows, {`{"id":1}`}, permissive = true)
	eval_json_sql(t, `SELECT id FROM _ WHERE x IS NULL`, rows, {`{"id":3}`, `{"id":4}`}, permissive = true)
	eval_json_sql(t, `SELECT id FROM _ WHERE x NOT IN (5, NULL)`, rows, {}, permissive = true)

	// BETWEEN with NULLs, CASE simple & searched, COALESCE, IFNULL, NULLIF, arithmetic & concat NULL propagation.
	eval_json_sql(
		t,
		`SELECT
			(5 BETWEEN 1 AND 10) AS bt1,
			(5 BETWEEN 6 AND NULL) AS bt2,
			(5 BETWEEN 1 AND NULL) AS bt3,
			CASE WHEN NULL THEN 'bad' ELSE 'ok' END AS c1,
			CASE NULL WHEN NULL THEN 'bad' ELSE 'ok' END AS c2,
			CASE 2 WHEN 1 THEN 'one' WHEN 2 THEN 'two' END AS c3,
			COALESCE(NULL, NULL, 'fallback', 'later') AS co,
			IFNULL(NULL, 42) AS ifn,
			NULLIF(5, 5) AS nf1,
			NULLIF(5, 6) AS nf2,
			(10 + NULL) AS add_n,
			('a' || NULL) AS cat_n`,
		`{}`,
		{`{"bt1":true,"bt2":false,"bt3":null,"c1":"ok","c2":"ok","c3":"two","co":"fallback","ifn":42,"nf1":null,"nf2":5,"add_n":null,"cat_n":null}`},
		is_framed = true,
	)
}

@(test)
expressions_functions_cast_and_like :: proc(t: ^testing.T) {
	testkit.deadline(t)

	eval_json_sql(
		t,
		`SELECT
			LOWER('HeLLo') AS lo,
			UPPER('HeLLo') AS up,
			LENGTH('héllo') AS ln,
			SUBSTR('abcdef', 2, 3) AS sub1,
			SUBSTR('abcdef', 4) AS sub2,
			TRIM('  hi  ') AS tr,
			LTRIM('xxhi', 'x') AS lt,
			RTRIM('hixx', 'x') AS rt,
			ABS(-7.5) AS ab,
			ROUND(3.14159, 2) AS rd,
			FLOOR(2.9) AS fl,
			CEIL(2.1) AS ce,
			CONCAT('a', NULL, 1, 'b') AS cc,
			TYPEOF(42) AS t1,
			TYPEOF('s') AS t2,
			TYPEOF(NULL) AS t3,
			CAST('42' AS INT) AS ci,
			CAST('3.5' AS FLOAT) AS cf,
			CAST(99 AS TEXT) AS ct,
			TRY_CAST('nope' AS INT) AS tc,
			('123'::INT) AS pg_cast`,
		`{}`,
		{`{"lo":"hello","up":"HELLO","ln":5,"sub1":"bcd","sub2":"def","tr":"hi","lt":"hi","rt":"hi","ab":7.5,"rd":3.14,"fl":2,"ce":3,"cc":"a1b","t1":"integer","t2":"text","t3":"null","ci":42,"cf":3.5,"ct":"99","tc":null,"pg_cast":123}`},
		is_framed = true,
	)

	// LIKE / ILIKE / NOT LIKE / ESCAPE and linear-time behavior on adversarial pattern.
	eval_json_sql(
		t,
		`SELECT
			('hello world' LIKE 'hello%') AS l1,
			('hello world' LIKE 'HELLO%') AS l2,
			('hello world' ILIKE 'HELLO%') AS l3,
			('abc' LIKE 'a_c') AS l4,
			('abc' NOT LIKE 'z%') AS l5,
			('100%' LIKE '100!%' ESCAPE '!') AS l6,
			('100x' LIKE '100!%' ESCAPE '!') AS l7,
			('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaac' LIKE '%a%a%a%a%a%a%a%a%a%b') AS adv`,
		`{}`,
		{`{"l1":true,"l2":false,"l3":true,"l4":true,"l5":true,"l6":true,"l7":false,"adv":false}`},
		is_framed = true,
	)

	// Division by zero returns runtime Error (not panic / NaN).
	{
		prog, cerr := sql.compile(`SELECT 10 / 0 AS bad FROM _`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			query.clear_error(&h)
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		doc, derr := json.build(transmute([]u8)string(`{}`), .Json)
		testing.expect(t, derr == nil)
		root, _ := query.document_value(&h, doc, true)
		defer query.release(&h, root)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)
		end := sql.eval(prog, &h, root, collect_cb, &col)
		testing.expect_value(t, end, sql.Run_End.Failed)
	}
}

@(test)
aggregates_group_by_having_order_distinct_limit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sales := `[
		{"dept":"eng","emp":"a","sal":100,"bonus":10},
		{"dept":"eng","emp":"b","sal":200,"bonus":null},
		{"dept":"eng","emp":"a","sal":150,"bonus":20},
		{"dept":"ops","emp":"c","sal":80,"bonus":5},
		{"dept":"hr","emp":"d","sal":60,"bonus":null}
	]`

	// GROUP BY + COUNT(*), COUNT(col), COUNT(DISTINCT col), SUM, AVG, MIN, MAX + HAVING + ORDER BY alias DESC + LIMIT.
	eval_json_sql(
		t,
		`SELECT
			dept,
			COUNT(*) AS rows_n,
			COUNT(bonus) AS bonus_n,
			COUNT(DISTINCT emp) AS uniq_emp,
			SUM(sal) AS total_sal,
			AVG(sal) AS avg_sal,
			MIN(sal) AS min_sal,
			MAX(sal) AS max_sal
		FROM _
		GROUP BY dept
		HAVING SUM(sal) >= 80
		ORDER BY total_sal DESC
		LIMIT 2`,
		sales,
		{
			`{"dept":"eng","rows_n":3,"bonus_n":2,"uniq_emp":2,"total_sal":450,"avg_sal":150,"min_sal":100,"max_sal":200}`,
			`{"dept":"ops","rows_n":1,"bonus_n":1,"uniq_emp":1,"total_sal":80,"avg_sal":80,"min_sal":80,"max_sal":80}`,
		},
	)

	// Empty input ungrouped aggregate emits 1 row: COUNT(*)=0, SUM=null, AVG=null.
	eval_json_sql(
		t,
		`SELECT COUNT(*) AS n, SUM(sal) AS s, AVG(sal) AS a FROM _ WHERE sal > 9999`,
		sales,
		{`{"n":0,"s":null,"a":null}`},
	)

	// Empty input grouped aggregate emits 0 rows.
	eval_json_sql(
		t,
		`SELECT dept, COUNT(*) AS n FROM _ WHERE sal > 9999 GROUP BY dept`,
		sales,
		{},
	)

	// DISTINCT + ORDER BY NULLS FIRST / NULLS LAST + ordinal + OFFSET/LIMIT.
	vals := `[{"v":3},{"v":null},{"v":1},{"v":3},{"v":2}]`
	eval_json_sql(
		t,
		`SELECT DISTINCT v FROM _ ORDER BY 1 ASC NULLS FIRST LIMIT 3 OFFSET 1`,
		vals,
		{`{"v":1}`, `{"v":2}`, `{"v":3}`},
	)
	eval_json_sql(
		t,
		`SELECT DISTINCT v FROM _ ORDER BY v DESC NULLS LAST`,
		vals,
		{`{"v":3}`, `{"v":2}`, `{"v":1}`, `{"v":null}`},
	)
}

@(test)
joins_inner_left_semi_anti_composite_and_null_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)

	orders := `[
		{"oid":1,"uid":10,"region":"eu","total":50},
		{"oid":2,"uid":20,"region":"us","total":30},
		{"oid":3,"uid":99,"region":"eu","total":70},
		{"oid":4,"uid":null,"region":"eu","total":40}
	]`
	users := `[
		{"id":10,"region":"eu","name":"ada"},
		{"id":10,"region":"eu","name":"ada-dup"},
		{"id":20,"region":"ap","name":"grace"},
		{"id":null,"region":"eu","name":"ghost"}
	]`

	// INNER JOIN: SQL NULL keys MUST NOT match `ghost`! 1-to-many preserves order.
	eval_json_sql(
		t,
		`SELECT o.oid, u.name FROM _ o INNER JOIN users u ON o.uid = u.id ORDER BY o.oid, u.name`,
		orders,
		{
			`{"oid":1,"name":"ada"}`,
			`{"oid":1,"name":"ada-dup"}`,
			`{"oid":2,"name":"grace"}`,
		},
		aux_names = {"users"},
		aux_jsons = {users},
	)

	// Composite equi-key JOIN (uid = id AND region = region).
	eval_json_sql(
		t,
		`SELECT o.oid, u.name FROM _ o JOIN users u ON o.uid = u.id AND o.region = u.region ORDER BY o.oid, u.name`,
		orders,
		{
			`{"oid":1,"name":"ada"}`,
			`{"oid":1,"name":"ada-dup"}`,
		},
		aux_names = {"users"},
		aux_jsons = {users},
	)

	// LEFT OUTER JOIN preserves unmatched left rows with NULL right columns.
	eval_json_sql(
		t,
		`SELECT o.oid, u.name FROM _ o LEFT OUTER JOIN users u ON o.uid = u.id AND o.region = u.region ORDER BY o.oid, u.name`,
		orders,
		{
			`{"oid":1,"name":"ada"}`,
			`{"oid":1,"name":"ada-dup"}`,
			`{"oid":2,"name":null}`,
			`{"oid":3,"name":null}`,
			`{"oid":4,"name":null}`,
		},
		aux_names = {"users"},
		aux_jsons = {users},
	)

	// SEMI JOIN emits each matching left row at most once (even with 2 matches in users).
	eval_json_sql(
		t,
		`SELECT o.oid FROM _ o SEMI JOIN users u ON o.uid = u.id ORDER BY o.oid`,
		orders,
		{`{"oid":1}`, `{"oid":2}`},
		aux_names = {"users"},
		aux_jsons = {users},
	)

	// ANTI JOIN emits left rows with zero matches (including NULL uid).
	eval_json_sql(
		t,
		`SELECT o.oid FROM _ o ANTI JOIN users u ON o.uid = u.id ORDER BY o.oid`,
		orders,
		{`{"oid":3}`, `{"oid":4}`},
		aux_names = {"users"},
		aux_jsons = {users},
	)

	// Non-equi JOIN fallback (ON a.total > b.limit).
	tiers := `[{"tier":"gold","min_total":45},{"tier":"silver","min_total":25}]`
	eval_json_sql(
		t,
		`SELECT o.oid, t.tier FROM _ o JOIN tiers t ON o.total >= t.min_total WHERE o.oid <= 2 ORDER BY o.oid, t.tier`,
		orders,
		{
			`{"oid":1,"tier":"gold"}`,
			`{"oid":1,"tier":"silver"}`,
			`{"oid":2,"tier":"silver"}`,
		},
		aux_names = {"tiers"},
		aux_jsons = {tiers},
	)
}

@(test)
cte_with_chained_queries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	orders := `[
		{"dept":"eng","total":100,"status":"paid"},
		{"dept":"eng","total":50,"status":"void"},
		{"dept":"eng","total":200,"status":"paid"},
		{"dept":"ops","total":80,"status":"paid"}
	]`

	eval_json_sql(
		t,
		`WITH
			paid AS (SELECT dept, total FROM _ WHERE status = 'paid'),
			totals AS (SELECT dept, SUM(total) AS rev FROM paid GROUP BY dept)
		SELECT dept, rev FROM totals WHERE rev >= 100 ORDER BY rev DESC`,
		orders,
		{`{"dept":"eng","rev":300}`},
	)
}

@(test)
order_by_limit_topk_ties_offset_and_error_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Ties across the top-K heap cutoff must preserve exact stable input order.
	rows := `[
		{"id":1,"k":20,"x":1},
		{"id":2,"k":30,"x":1},
		{"id":3,"k":20,"x":1},
		{"id":4,"k":null,"x":1},
		{"id":5,"k":20,"x":1},
		{"id":6,"k":10,"x":1},
		{"id":7,"k":30,"x":0},
		{"id":8,"k":20,"x":1}
	]`
	eval_json_sql(
		t,
		`SELECT id, k FROM _ ORDER BY k DESC NULLS LAST LIMIT 4`,
		rows,
		{`{"id":2,"k":30}`, `{"id":7,"k":30}`, `{"id":1,"k":20}`, `{"id":3,"k":20}`},
	)
	eval_json_sql(
		t,
		`SELECT id, k FROM _ ORDER BY k DESC NULLS LAST LIMIT 3 OFFSET 2`,
		rows,
		{`{"id":1,"k":20}`, `{"id":3,"k":20}`, `{"id":5,"k":20}`},
	)
	eval_json_sql(
		t,
		`SELECT id, k FROM _ ORDER BY k ASC NULLS FIRST LIMIT 3`,
		rows,
		{`{"id":4,"k":null}`, `{"id":6,"k":10}`, `{"id":1,"k":20}`},
	)
	// Non-pure SELECT expression (division by zero on a non-top-K row) must still fail rather than be silently skipped.
	prog, cerr := sql.compile(`SELECT id, 10 / x AS r FROM _ ORDER BY k ASC NULLS LAST LIMIT 2`)
	testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
	if cerr.kind == .None {
		defer sql.destroy_program(prog)
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			query.clear_error(&h)
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		doc, err := json.build(transmute([]u8)rows, .Json)
		testing.expect(t, err == nil)
		root, st := query.document_value(&h, doc, true)
		testing.expect_value(t, st, query.Status.Ok)
		defer query.release(&h, root)
		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)
		end := sql.eval(prog, &h, root, collect_cb, &col)
		testing.expect_value(t, end, sql.Run_End.Failed)
	}

	// Wide plain integers `< min(i64)` and `> max(u64)` must never lose precision via `f64` rounding
	// in `WHERE =`, `WHERE <`, or `ORDER BY ... LIMIT`.
	wide_rows := `[
		{"id":1,"n":18446744073709551617},
		{"id":2,"n":18446744073709551616},
		{"id":3,"n":-9223372036854775808},
		{"id":4,"n":-9223372036854775809}
	]`
	eval_json_sql(
		t,
		`SELECT id FROM _ WHERE n = -9223372036854775808`,
		wide_rows,
		{`{"id":3}`},
	)
	eval_json_sql(
		t,
		`SELECT id FROM _ WHERE n < -9223372036854775808`,
		wide_rows,
		{`{"id":4}`},
	)
	eval_json_sql(
		t,
		`SELECT id FROM _ WHERE n = 18446744073709551616`,
		wide_rows,
		{`{"id":2}`},
	)
	eval_json_sql(
		t,
		`SELECT id FROM _ ORDER BY n ASC LIMIT 4`,
		wide_rows,
		{`{"id":4}`, `{"id":3}`, `{"id":2}`, `{"id":1}`},
	)
	eval_json_sql(
		t,
		`SELECT id FROM _ ORDER BY n DESC LIMIT 2`,
		wide_rows,
		{`{"id":1}`, `{"id":2}`},
	)
}

@(test)
sql_param_limit_offset_and_strict_from :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Parameterized LIMIT / OFFSET on simple and compound UNION queries.
	{
		prog, cerr := sql.compile(`SELECT id FROM input ORDER BY id LIMIT $lim OFFSET $off`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		if cerr.kind == .None {
			defer sql.destroy_program(prog)
			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer {
				query.clear_error(&h)
				testing.expect_value(t, query.heap_live(&h), u64(0))
				query.heap_destroy(&h)
			}
			doc, err := json.build(transmute([]u8)string(`[{"id":1},{"id":2},{"id":3},{"id":4}]`), .Json)
			testing.expect(t, err == nil)
			root, st := query.document_value(&h, doc, true)
			testing.expect_value(t, st, query.Status.Ok)
			defer query.release(&h, root)

			params := [2]query.Embed_Var{
				{name = "lim", value = query.int_value(2)},
				{name = "off", value = query.int_value(1)},
			}
			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&col)
			end := sql.eval(prog, &h, root, collect_cb, &col, opts = {params = params[:]})
			testing.expect_value(t, end, sql.Run_End.Done)
			testing.expect_value(t, len(col.rows), 2)
			if len(col.rows) == 2 {
				testing.expect_value(t, col.rows[0], `{"id":2}`)
				testing.expect_value(t, col.rows[1], `{"id":3}`)
			}

			// Negative parameter fails cleanly.
			bad_params := [2]query.Embed_Var{
				{name = "lim", value = query.int_value(-1)},
				{name = "off", value = query.int_value(0)},
			}
			col2 := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&col2)
			end2 := sql.eval(prog, &h, root, collect_cb, &col2, opts = {params = bad_params[:]})
			testing.expect_value(t, end2, sql.Run_End.Failed)
		}
	}

	// 2. `strict_from` rejects unknown table names in FROM instead of aliasing main input.
	{
		p_bad, cerr := sql.compile(`SELECT id FROM nope`, {strict_from = true})
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
		sql.destroy_compile_error(&cerr)
		if p_bad != nil { sql.destroy_program(p_bad) }
	}
}
