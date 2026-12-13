package sql_tests

import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:testkit"

@(private = "file")
eval_depth_case :: proc(
	t: ^testing.T,
	src_sql: string,
	json_doc: string,
	want: []string,
	aux_names: []string = nil,
	aux_jsons: []string = nil,
	loc := #caller_location,
) {
	prog, cerr := sql.compile(src_sql, {aux_names = aux_names})
	testing.expect_value(t, cerr.kind, sql.Error_Kind.None, loc = loc)
	if cerr.kind != .None {
		sql.destroy_compile_error(&cerr)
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

	col := Collected{h = &h, alloc = context.allocator}
	col.rows.allocator = context.allocator
	defer destroy_collected(&col)

	end := sql.eval(prog, &h, root, collect_cb, &col, aux_tables)
	testing.expect_value(t, end, sql.Run_End.Done, loc = loc)
	testing.expect_value(t, len(col.rows), len(want), loc = loc)
	for i in 0 ..< min(len(col.rows), len(want)) {
		testing.expect_value(t, col.rows[i], want[i], loc = loc)
	}
}

@(private = "file")
eval_depth_expect_end :: proc(
	t: ^testing.T,
	src_sql: string,
	json_doc: string,
	want_end: sql.Run_End,
	opts := sql.Eval_Options{},
	loc := #caller_location,
) {
	prog, cerr := sql.compile(src_sql)
	testing.expect_value(t, cerr.kind, sql.Error_Kind.None, loc = loc)
	if cerr.kind != .None {
		sql.destroy_compile_error(&cerr)
		return
	}
	defer sql.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0), loc = loc)
		query.heap_destroy(&h)
	}

	doc, err := json.build(transmute([]u8)json_doc, .Json)
	testing.expect(t, err == nil, loc = loc)
	root, st := query.document_value(&h, doc, true)
	testing.expect_value(t, st, query.Status.Ok, loc = loc)
	defer query.release(&h, root)

	col := Collected{h = &h, alloc = context.allocator}
	col.rows.allocator = context.allocator
	defer destroy_collected(&col)

	end := sql.eval(prog, &h, root, collect_cb, &col, nil, opts)
	testing.expect_value(t, end, want_end, loc = loc)
}

@(test)
sql_depth_window_functions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	emp_doc := `[
		{"id":1,"dept":"eng","val":100},
		{"id":2,"dept":"eng","val":100},
		{"id":3,"dept":"eng","val":80},
		{"id":4,"dept":"sales","val":90},
		{"id":5,"dept":"sales","val":70}
	]`

	// 1. Ranking functions: ROW_NUMBER, RANK, DENSE_RANK, NTILE with PARTITION BY & ORDER BY.
	eval_depth_case(
		t,
		`SELECT id, dept,
		        ROW_NUMBER() OVER (PARTITION BY dept ORDER BY val DESC, id ASC) AS rn,
		        RANK() OVER (PARTITION BY dept ORDER BY val DESC) AS rnk,
		        DENSE_RANK() OVER (PARTITION BY dept ORDER BY val DESC) AS drnk,
		        NTILE(2) OVER (PARTITION BY dept ORDER BY val DESC, id ASC) AS bucket
		 FROM _ ORDER BY id`,
		emp_doc,
		{
			`{"id":1,"dept":"eng","rn":1,"rnk":1,"drnk":1,"bucket":1}`,
			`{"id":2,"dept":"eng","rn":2,"rnk":1,"drnk":1,"bucket":1}`,
			`{"id":3,"dept":"eng","rn":3,"rnk":3,"drnk":2,"bucket":2}`,
			`{"id":4,"dept":"sales","rn":1,"rnk":1,"drnk":1,"bucket":1}`,
			`{"id":5,"dept":"sales","rn":2,"rnk":2,"drnk":2,"bucket":2}`,
		},
	)

	// 2. Offset & Value functions: LAG, LEAD (with offset & default), FIRST_VALUE, LAST_VALUE, NTH_VALUE.
	eval_depth_case(
		t,
		`SELECT id,
		        LAG(val) OVER (PARTITION BY dept ORDER BY id) AS prev_v,
		        LAG(val, 2, -1) OVER (PARTITION BY dept ORDER BY id) AS prev2_v,
		        LEAD(val, 1, 0) OVER (PARTITION BY dept ORDER BY id) AS next_v,
		        FIRST_VALUE(val) OVER (PARTITION BY dept ORDER BY id) AS fv,
		        LAST_VALUE(val) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS lv,
		        NTH_VALUE(val, 2) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS nv2
		 FROM _ ORDER BY id`,
		emp_doc,
		{
			`{"id":1,"prev_v":null,"prev2_v":-1,"next_v":100,"fv":100,"lv":80,"nv2":100}`,
			`{"id":2,"prev_v":100,"prev2_v":-1,"next_v":80,"fv":100,"lv":80,"nv2":100}`,
			`{"id":3,"prev_v":100,"prev2_v":100,"next_v":0,"fv":100,"lv":80,"nv2":100}`,
			`{"id":4,"prev_v":null,"prev2_v":-1,"next_v":70,"fv":90,"lv":70,"nv2":70}`,
			`{"id":5,"prev_v":90,"prev2_v":-1,"next_v":0,"fv":90,"lv":70,"nv2":70}`,
		},
	)

	// 3. Aggregate-over-window: default RANGE with ORDER BY (peers grouped), whole partition (no ORDER BY),
	//    explicit ROWS running total, sliding ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING, and expressions.
	eval_depth_case(
		t,
		`SELECT id,
		        SUM(val) OVER () AS grand_tot,
		        SUM(val) OVER (PARTITION BY dept) AS dept_tot,
		        SUM(val) OVER (PARTITION BY dept ORDER BY val DESC) AS range_run,
		        SUM(val) OVER (PARTITION BY dept ORDER BY val DESC, id ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS rows_run,
		        COUNT(*) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS win_cnt,
		        MIN(val) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) AS rem_min,
		        MAX(val) OVER (PARTITION BY dept) AS dept_max
		 FROM _ ORDER BY id`,
		emp_doc,
		{
			`{"id":1,"grand_tot":440,"dept_tot":280,"range_run":200,"rows_run":100,"win_cnt":2,"rem_min":80,"dept_max":100}`,
			`{"id":2,"grand_tot":440,"dept_tot":280,"range_run":200,"rows_run":200,"win_cnt":3,"rem_min":80,"dept_max":100}`,
			`{"id":3,"grand_tot":440,"dept_tot":280,"range_run":280,"rows_run":280,"win_cnt":2,"rem_min":80,"dept_max":100}`,
			`{"id":4,"grand_tot":440,"dept_tot":160,"range_run":90,"rows_run":90,"win_cnt":2,"rem_min":70,"dept_max":90}`,
			`{"id":5,"grand_tot":440,"dept_tot":160,"range_run":160,"rows_run":160,"win_cnt":2,"rem_min":70,"dept_max":90}`,
		},
	)

	// 4. Window functions inside expressions + named WINDOW clause + numeric RANGE offset frame.
	eval_depth_case(
		t,
		`SELECT id,
		        val - LAG(val, 1, val) OVER w AS delta,
		        ROUND(100.0 * val / SUM(val) OVER (), 2) AS pct,
		        SUM(val) OVER (ORDER BY val RANGE BETWEEN 10 PRECEDING AND 10 FOLLOWING) AS near_sum
		 FROM _
		 WINDOW w AS (PARTITION BY dept ORDER BY id)
		 ORDER BY id`,
		`[{"id":1,"dept":"a","val":10},{"id":2,"dept":"a","val":20},{"id":3,"dept":"a","val":70}]`,
		{
			`{"id":1,"delta":0,"pct":10,"near_sum":30}`,
			`{"id":2,"delta":10,"pct":20,"near_sum":30}`,
			`{"id":3,"delta":50,"pct":70,"near_sum":70}`,
		},
	)

	// 5. Window functions alongside GROUP BY, HAVING, ORDER BY, LIMIT, OFFSET, DISTINCT.
	eval_depth_case(
		t,
		`SELECT dept, SUM(val) AS tot,
		        RANK() OVER (ORDER BY SUM(val) DESC) AS rnk,
		        ROUND(100.0 * SUM(val) / SUM(SUM(val)) OVER (), 1) AS share
		 FROM _
		 GROUP BY dept
		 HAVING SUM(val) > 50
		 ORDER BY rnk
		 LIMIT 2`,
		`[
			{"dept":"a","val":100},{"dept":"a","val":100},
			{"dept":"b","val":300},
			{"dept":"c","val":40}
		]`,
		{
			`{"dept":"b","tot":300,"rnk":1,"share":60}`,
			`{"dept":"a","tot":200,"rnk":2,"share":40}`,
		},
	)

	// 6. DISTINCT + ORDER BY + LIMIT + OFFSET with windows.
	eval_depth_case(
		t,
		`SELECT DISTINCT dept, COUNT(*) OVER (PARTITION BY dept) AS cnt
		 FROM _ ORDER BY cnt DESC, dept ASC LIMIT 1 OFFSET 1`,
		emp_doc,
		{`{"dept":"sales","cnt":2}`},
	)

	// 7. Compile-time and runtime guardrails for window functions.
	for bad in ([?]string{
		`SELECT id FROM _ WHERE ROW_NUMBER() OVER () = 1`,
		`SELECT ROW_NUMBER() FROM _`,
		`SELECT SUM(ROW_NUMBER() OVER ()) FROM _`,
		`SELECT SUM(SUM(val) OVER ()) OVER () FROM _`,
		`SELECT SUM(val) OVER (ROWS BETWEEN UNBOUNDED FOLLOWING AND CURRENT ROW) FROM _`,
		`SELECT SUM(val) OVER (ROWS BETWEEN CURRENT ROW AND UNBOUNDED PRECEDING) FROM _`,
		`SELECT SUM(val) OVER (ROWS BETWEEN CURRENT ROW AND 1 PRECEDING) FROM _`,
		`SELECT SUM(val) OVER missing_w FROM _`,
		`SELECT SUM(val) OVER w FROM _ WINDOW w AS (w)`,
	}) {
		p, cerr := sql.compile(bad)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, cerr.kind != .None, bad)
	}

	eval_depth_expect_end(t, `SELECT NTILE(0) OVER () FROM _`, `[{"id":1}]`, .Failed)
	eval_depth_expect_end(t, `SELECT LAG(id, -1) OVER () FROM _`, `[{"id":1}]`, .Failed)
	eval_depth_expect_end(t, `SELECT NTH_VALUE(id, 0) OVER () FROM _`, `[{"id":1}]`, .Failed)
}

@(test)
sql_depth_recursive_cte :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Classic numeric sequence with explicit column aliases.
	eval_depth_case(
		t,
		`WITH RECURSIVE cnt(n) AS (
			SELECT 1
			UNION ALL
			SELECT n + 1 FROM cnt WHERE n < 5
		)
		SELECT n FROM cnt ORDER BY n`,
		`[]`,
		{`{"n":1}`, `{"n":2}`, `{"n":3}`, `{"n":4}`, `{"n":5}`},
	)

	// 2. Hierarchical tree traversal over input table + mixed non-recursive and recursive CTEs.
	org_doc := `[
		{"id":1,"name":"CEO","mgr":null},
		{"id":2,"name":"VP","mgr":1},
		{"id":3,"name":"Eng1","mgr":2},
		{"id":4,"name":"Eng2","mgr":2}
	]`
	eval_depth_case(
		t,
		`WITH RECURSIVE
		 staff AS (SELECT id, name, mgr FROM _),
		 tree(id, name, lvl, path) AS (
			SELECT id, name, 0, name FROM staff WHERE mgr IS NULL
			UNION ALL
			SELECT s.id, s.name, t.lvl + 1, t.path || '/' || s.name
			FROM staff s JOIN tree t ON s.mgr = t.id
		 )
		 SELECT id, lvl, path FROM tree ORDER BY id`,
		org_doc,
		{
			`{"id":1,"lvl":0,"path":"CEO"}`,
			`{"id":2,"lvl":1,"path":"CEO/VP"}`,
			`{"id":3,"lvl":2,"path":"CEO/VP/Eng1"}`,
			`{"id":4,"lvl":2,"path":"CEO/VP/Eng2"}`,
		},
	)

	// 3. Cycle-safe recursive CTE using UNION (deduplicating) over cyclic graph.
	edges_doc := `[{"u":1,"v":2},{"u":2,"v":3},{"u":3,"v":1},{"u":2,"v":4}]`
	eval_depth_case(
		t,
		`WITH RECURSIVE reach(node) AS (
			SELECT 1
			UNION
			SELECT e.v FROM _ e JOIN reach r ON e.u = r.node
		)
		SELECT node FROM reach ORDER BY node`,
		edges_doc,
		{`{"node":1}`, `{"node":2}`, `{"node":3}`, `{"node":4}`},
	)

	// 4. Safety guardrail: runaway infinite recursion hits max depth cleanly (.Exceeded).
	eval_depth_expect_end(
		t,
		`WITH RECURSIVE inf(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM inf) SELECT * FROM inf`,
		`[]`,
		.Exceeded,
	)

	// 5. Safety guardrail: step budget stops recursion early (.Exceeded).
	eval_depth_expect_end(
		t,
		`WITH RECURSIVE cnt(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM cnt WHERE n < 500) SELECT * FROM cnt`,
		`[]`,
		.Exceeded,
		{budget = tape.Budget{steps = 60}},
	)

	// 6. Compile-time errors: self-reference in anchor term, mismatched column alias count.
	for bad in ([?]string{
		`WITH RECURSIVE r(n) AS (SELECT n FROM r UNION ALL SELECT n + 1 FROM r) SELECT * FROM r`,
		`WITH RECURSIVE r(a, b) AS (SELECT 1 UNION ALL SELECT a + 1 FROM r WHERE a < 3) SELECT * FROM r`,
	}) {
		p, cerr := sql.compile(bad)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, cerr.kind == .Semantic, bad)
	}
}

@(test)
sql_depth_subqueries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	users_doc := `[{"id":1,"name":"alice","dept":"eng","sal":120},{"id":2,"name":"bob","dept":"eng","sal":80},{"id":3,"name":"carol","dept":"sales","sal":100}]`
	orders_doc := `[{"oid":10,"uid":1,"amt":50},{"oid":11,"uid":1,"amt":75},{"oid":12,"uid":3,"amt":20}]`

	// 1. Uncorrelated scalar subqueries in SELECT and WHERE (+ 0-row scalar -> NULL).
	eval_depth_case(
		t,
		`SELECT name,
		        sal - (SELECT MIN(sal) FROM _) AS above_min,
		        (SELECT sal FROM _ WHERE id = 999) AS missing_sal
		 FROM _
		 WHERE sal >= (SELECT AVG(sal) FROM _)
		 ORDER BY id`,
		users_doc,
		{
			`{"name":"alice","above_min":40,"missing_sal":null}`,
			`{"name":"carol","above_min":20,"missing_sal":null}`,
		},
	)

	// 2. Scalar subquery returning >1 row fails cleanly at runtime.
	eval_depth_expect_end(
		t,
		`SELECT (SELECT id FROM _) AS x FROM _`,
		users_doc,
		.Failed,
	)

	// 3. Correlated scalar subquery & correlated [NOT] EXISTS with aux table.
	eval_depth_case(
		t,
		`SELECT u.name,
		        (SELECT COUNT(*) FROM orders o WHERE o.uid = u.id) AS order_cnt,
		        (SELECT SUM(o.amt) FROM orders o WHERE o.uid = u.id) AS order_sum
		 FROM _ u
		 WHERE EXISTS (SELECT 1 FROM orders o WHERE o.uid = u.id)
		 ORDER BY u.id`,
		users_doc,
		{
			`{"name":"alice","order_cnt":2,"order_sum":125}`,
			`{"name":"carol","order_cnt":1,"order_sum":20}`,
		},
		aux_names = {"orders"},
		aux_jsons = {orders_doc},
	)

	eval_depth_case(
		t,
		`SELECT u.name FROM _ u WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.uid = u.id)`,
		users_doc,
		{`{"name":"bob"}`},
		aux_names = {"orders"},
		aux_jsons = {orders_doc},
	)

	// 4. [NOT] IN (SELECT ...) including SQL three-valued NULL semantics.
	eval_depth_case(
		t,
		`SELECT u.name FROM _ u WHERE u.id IN (SELECT o.uid FROM orders o) ORDER BY u.id`,
		users_doc,
		{`{"name":"alice"}`, `{"name":"carol"}`},
		aux_names = {"orders"},
		aux_jsons = {orders_doc},
	)

	eval_depth_case(
		t,
		`SELECT u.name FROM _ u WHERE u.id NOT IN (SELECT o.uid FROM orders o) ORDER BY u.id`,
		users_doc,
		{`{"name":"bob"}`},
		aux_names = {"orders"},
		aux_jsons = {orders_doc},
	)

	// Three-valued NULL semantics for IN / NOT IN subqueries:
	//   - 1 IN (1, NULL) -> true; 2 IN (1, NULL) -> null
	//   - 1 NOT IN (1, NULL) -> false; 2 NOT IN (1, NULL) -> null
	//   - NULL IN (1, NULL) -> null; NULL NOT IN (1, NULL) -> null
	//   - NULL IN (empty) -> false; NULL NOT IN (empty) -> true
	eval_depth_case(
		t,
		`SELECT x,
		        x IN (SELECT v FROM vals) AS in_v,
		        x NOT IN (SELECT v FROM vals) AS not_in_v,
		        x IN (SELECT v FROM vals WHERE v > 999) AS in_empty,
		        x NOT IN (SELECT v FROM vals WHERE v > 999) AS not_in_empty
		 FROM _ ORDER BY id`,
		`[{"id":1,"x":1},{"id":2,"x":2},{"id":3,"x":null}]`,
		{
			`{"x":1,"in_v":true,"not_in_v":false,"in_empty":false,"not_in_empty":true}`,
			`{"x":2,"in_v":null,"not_in_v":null,"in_empty":false,"not_in_empty":true}`,
			`{"x":null,"in_v":null,"not_in_v":null,"in_empty":false,"not_in_empty":true}`,
		},
		aux_names = {"vals"},
		aux_jsons = {`[{"v":1},{"v":null}]`},
	)

	// 5. Correlated subquery inside HAVING with GROUP BY + outer CTE visibility inside subquery.
	eval_depth_case(
		t,
		`WITH thresh AS (SELECT 95 AS min_avg)
		 SELECT dept, AVG(sal) AS avg_sal
		 FROM _
		 GROUP BY dept
		 HAVING AVG(sal) > (SELECT min_avg FROM thresh)
		 ORDER BY dept`,
		users_doc,
		{
			`{"dept":"eng","avg_sal":100}`,
			`{"dept":"sales","avg_sal":100}`,
		},
	)

	// 6. Compile-time multi-column scalar/IN subquery error.
	for bad in ([?]string{
		`SELECT (SELECT id, name FROM _) FROM _`,
		`SELECT id FROM _ WHERE id IN (SELECT id, name FROM _)`,
	}) {
		p, cerr := sql.compile(bad)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, cerr.kind == .Semantic, bad)
	}
}

@(test)
sql_depth_pivot_and_unpivot :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sales_doc := `[
		{"dept":"eng","q":"Q1","rev":100},
		{"dept":"eng","q":"Q1","rev":50},
		{"dept":"eng","q":"Q2","rev":200},
		{"dept":"sales","q":"Q1","rev":80},
		{"dept":"sales","q":"Q3","rev":120}
	]`

	// 1. Standard SQL `FROM tbl PIVOT (agg FOR col IN (...))` with aliases.
	eval_depth_case(
		t,
		`SELECT * FROM _ PIVOT (SUM(rev) FOR q IN ('Q1' AS q1, 'Q2' AS q2, 'Q3' AS q3)) ORDER BY dept`,
		sales_doc,
		{
			`{"dept":"eng","q1":150,"q2":200,"q3":null}`,
			`{"dept":"sales","q1":80,"q2":null,"q3":120}`,
		},
	)

	// 2. Standard PIVOT with multiple aggregates and selective projection.
	eval_depth_case(
		t,
		`SELECT dept, Q1_tot, Q1_cnt FROM _ PIVOT (SUM(rev) AS tot, COUNT(*) AS cnt FOR q IN ('Q1', 'Q2')) ORDER BY dept`,
		sales_doc,
		{
			`{"dept":"eng","Q1_tot":150,"Q1_cnt":2}`,
			`{"dept":"sales","Q1_tot":80,"Q1_cnt":1}`,
		},
	)

	// 3. DuckDB-style PIVOT with automatic distinct pivot column discovery (omitted IN) and GROUP BY.
	eval_depth_case(
		t,
		`PIVOT _ ON q USING SUM(rev) GROUP BY dept ORDER BY dept`,
		sales_doc,
		{
			`{"dept":"eng","Q1":150,"Q2":200,"Q3":null}`,
			`{"dept":"sales","Q1":80,"Q2":null,"Q3":120}`,
		},
	)

	// 4. DuckDB-style PIVOT with explicit IN + omitted GROUP BY (auto-groups by remaining columns) + CTE input.
	eval_depth_case(
		t,
		`WITH s AS (SELECT dept, q, rev FROM _)
		 PIVOT s ON q IN ('Q1', 'Q2') USING SUM(rev) ORDER BY dept`,
		sales_doc,
		{
			`{"dept":"eng","Q1":150,"Q2":200}`,
			`{"dept":"sales","Q1":80,"Q2":null}`,
		},
	)

	// 5. Standard UNPIVOT (default EXCLUDE NULLS and explicit INCLUDE NULLS) + DuckDB-style UNPIVOT.
	wide_doc := `[
		{"dept":"eng","q1":150,"q2":200},
		{"dept":"sales","q1":80,"q2":null}
	]`
	eval_depth_case(
		t,
		`SELECT * FROM _ UNPIVOT (rev FOR quarter IN (q1, q2)) ORDER BY dept, quarter`,
		wide_doc,
		{
			`{"dept":"eng","quarter":"q1","rev":150}`,
			`{"dept":"eng","quarter":"q2","rev":200}`,
			`{"dept":"sales","quarter":"q1","rev":80}`,
		},
	)

	eval_depth_case(
		t,
		`SELECT * FROM _ UNPIVOT INCLUDE NULLS (rev FOR quarter IN (q1 AS first_q, q2 AS second_q)) ORDER BY dept, quarter`,
		wide_doc,
		{
			`{"dept":"eng","quarter":"first_q","rev":150}`,
			`{"dept":"eng","quarter":"second_q","rev":200}`,
			`{"dept":"sales","quarter":"first_q","rev":80}`,
			`{"dept":"sales","quarter":"second_q","rev":null}`,
		},
	)

	eval_depth_case(
		t,
		`UNPIVOT _ ON q1, q2 INTO NAME quarter VALUE rev ORDER BY dept, quarter`,
		wide_doc,
		{
			`{"dept":"eng","quarter":"q1","rev":150}`,
			`{"dept":"eng","quarter":"q2","rev":200}`,
			`{"dept":"sales","quarter":"q1","rev":80}`,
		},
	)

	// Unknown UNPIVOT columns must fail instead of silently dropping the column.
	eval_depth_expect_end(t, `UNPIVOT _ ON q1, nope`, wide_doc, .Failed)
	eval_depth_expect_end(t, `SELECT * FROM _ UNPIVOT (rev FOR quarter IN (q1, nope))`, wide_doc, .Failed)

	// The error names the column and states why it is unknown.
	{
		prog, cerr := sql.compile(`UNPIVOT _ ON q1, nope`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		if cerr.kind == .None {
			defer sql.destroy_program(prog)
			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer {
				testing.expect_value(t, query.heap_live(&h), u64(0))
				query.heap_destroy(&h)
			}
			doc, err := json.build(transmute([]u8)wide_doc, .Json)
			testing.expect(t, err == nil)
			root, st := query.document_value(&h, doc, true)
			testing.expect_value(t, st, query.Status.Ok)
			defer query.release(&h, root)
			run: sql.Run
			testing.expect_value(t, sql.run_init(&run, prog, &h), sql.Run_End.Done)
			defer sql.run_destroy(&run)
			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&col)
			testing.expect_value(t, sql.run_doc(&run, root, false, collect_cb, &col), sql.Run_End.Done)
			testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), sql.Run_End.Failed)
			testing.expect_value(t, sql.run_error_message(&run), "unknown UNPIVOT column: nope (no input row has this column; pass --null-missing-columns with --sql to treat missing columns as NULL)")
		} else {
			sql.destroy_compile_error(&cerr)
		}
	}
}

@(test)
sql_depth_describe_and_summarize :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sample_doc := `[
		{"id":1,"name":"alice","score":10,"active":true,"note":null},
		{"id":2,"name":"bob","score":20,"active":false,"note":null},
		{"id":3,"name":"alice","score":30.5,"active":true,"note":null},
		{"id":4,"name":null,"score":40,"active":null,"note":null}
	]`

	// 1. Bare DESCRIBE (defaults to `_`) and DESC alias.
	want_desc := []string{
		`{"column_name":"id","column_type":"integer","null_count":0,"non_null_count":4}`,
		`{"column_name":"name","column_type":"text","null_count":1,"non_null_count":3}`,
		`{"column_name":"score","column_type":"float","null_count":0,"non_null_count":4}`,
		`{"column_name":"active","column_type":"boolean","null_count":1,"non_null_count":3}`,
		`{"column_name":"note","column_type":"null","null_count":4,"non_null_count":0}`,
	}
	eval_depth_case(t, `DESCRIBE`, sample_doc, want_desc)
	eval_depth_case(t, `DESCRIBE _`, sample_doc, want_desc)
	eval_depth_case(t, `DESC _`, sample_doc, want_desc)

	// 2. DESCRIBE SELECT ... and querying DESCRIBE as a derived table.
	eval_depth_case(
		t,
		`DESCRIBE SELECT id, name FROM _ WHERE id <= 2`,
		sample_doc,
		{
			`{"column_name":"id","column_type":"integer","null_count":0,"non_null_count":2}`,
			`{"column_name":"name","column_type":"text","null_count":0,"non_null_count":2}`,
		},
	)
	eval_depth_case(
		t,
		`SELECT column_name, column_type FROM (DESCRIBE _) WHERE null_count > 0 ORDER BY column_name`,
		sample_doc,
		{
			`{"column_name":"active","column_type":"boolean"}`,
			`{"column_name":"name","column_type":"text"}`,
			`{"column_name":"note","column_type":"null"}`,
		},
	)

	// 3. Bare SUMMARIZE (defaults to `_`) and SUMMARIZE SELECT ...
	eval_depth_case(
		t,
		`SUMMARIZE`,
		sample_doc,
		{
			`{"column_name":"id","column_type":"integer","count":4,"null_count":0,"approx_unique":4,"min":1,"max":4,"avg":2.5,"median":2.5}`,
			`{"column_name":"name","column_type":"text","count":4,"null_count":1,"approx_unique":2,"min":"alice","max":"bob","avg":null,"median":null}`,
			`{"column_name":"score","column_type":"float","count":4,"null_count":0,"approx_unique":4,"min":10,"max":40,"avg":25.125,"median":25.25}`,
			`{"column_name":"active","column_type":"boolean","count":4,"null_count":1,"approx_unique":2,"min":false,"max":true,"avg":null,"median":null}`,
			`{"column_name":"note","column_type":"null","count":4,"null_count":4,"approx_unique":0,"min":null,"max":null,"avg":null,"median":null}`,
		},
	)

	eval_depth_case(
		t,
		`SUMMARIZE SELECT id, score FROM _ WHERE id <= 3`,
		sample_doc,
		{
			`{"column_name":"id","column_type":"integer","count":3,"null_count":0,"approx_unique":3,"min":1,"max":3,"avg":2,"median":2}`,
			`{"column_name":"score","column_type":"float","count":3,"null_count":0,"approx_unique":3,"min":10,"max":30.5,"avg":20.166666666666668,"median":20}`,
		},
	)
}

@(test)
sql_depth_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Window edge cases: empty input, SELECT * + window, named window extension, out-of-bounds FOLLOWING frame, DESC RANGE offset, NULLs in COUNT(col) vs COUNT(*).
	eval_depth_case(t, `SELECT ROW_NUMBER() OVER () AS rn FROM _`, `[]`, {})
	eval_depth_case(
		t,
		`SELECT *, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM _ ORDER BY id`,
		`[{"id":2,"x":"b"},{"id":1,"x":"a"}]`,
		{`{"id":1,"x":"a","rn":1}`, `{"id":2,"x":"b","rn":2}`},
	)
	eval_depth_case(
		t,
		`SELECT id,
		        SUM(val) OVER (w ORDER BY id ROWS BETWEEN 2 FOLLOWING AND 3 FOLLOWING) AS fut_sum,
		        COUNT(val) OVER (w) AS non_null_cnt,
		        COUNT(*) OVER (w) AS all_cnt,
		        AVG(val) OVER (w) AS avg_v
		 FROM _
		 WINDOW w AS (PARTITION BY g)
		 ORDER BY id`,
		`[{"id":1,"g":1,"val":10},{"id":2,"g":1,"val":null},{"id":3,"g":1,"val":30}]`,
		{
			`{"id":1,"fut_sum":30,"non_null_cnt":2,"all_cnt":3,"avg_v":20}`,
			`{"id":2,"fut_sum":null,"non_null_cnt":2,"all_cnt":3,"avg_v":20}`,
			`{"id":3,"fut_sum":null,"non_null_cnt":2,"all_cnt":3,"avg_v":20}`,
		},
	)
	eval_depth_case(
		t,
		`SELECT id, SUM(val) OVER (ORDER BY val DESC RANGE BETWEEN 5 PRECEDING AND 5 FOLLOWING) AS s FROM _ ORDER BY id`,
		`[{"id":1,"val":30},{"id":2,"val":26},{"id":3,"val":10}]`,
		{`{"id":1,"s":56}`, `{"id":2,"s":56}`, `{"id":3,"s":10}`},
	)

	// 2. Recursive CTE without explicit column aliases (inherits anchor alias) + inside derived subquery.
	eval_depth_case(
		t,
		`SELECT * FROM (
			WITH RECURSIVE cnt AS (
				SELECT 1 AS n
				UNION ALL
				SELECT n + 1 FROM cnt WHERE n < 4
			)
			SELECT n FROM cnt
		) AS t ORDER BY n`,
		`[]`,
		{`{"n":1}`, `{"n":2}`, `{"n":3}`, `{"n":4}`},
	)

	// 3. Doubly nested correlated subquery + correlated IN subquery.
	eval_depth_case(
		t,
		`SELECT a.id FROM _ a
		 WHERE EXISTS (
			SELECT 1 FROM b WHERE b.aid = a.id AND b.tag IN (SELECT c.tag FROM c WHERE c.owner = a.id)
		 )
		 ORDER BY a.id`,
		`[{"id":1},{"id":2},{"id":3}]`,
		{`{"id":1}`, `{"id":3}`},
		aux_names = {"b", "c"},
		aux_jsons = {
			`[{"aid":1,"tag":"x"},{"aid":2,"tag":"y"},{"aid":3,"tag":"z"}]`,
			`[{"owner":1,"tag":"x"},{"owner":2,"tag":"other"},{"owner":3,"tag":"z"}]`,
		},
	)

	// 4. PIVOT default COUNT(*) (no USING), empty input, DESCRIBE/SUMMARIZE on mixed types & scalar array & empty SELECT.
	eval_depth_case(
		t,
		`PIVOT _ ON status GROUP BY dept ORDER BY dept`,
		`[{"dept":"a","status":"ok"},{"dept":"a","status":"ok"},{"dept":"b","status":"err"}]`,
		{
			`{"dept":"a","err":0,"ok":2}`,
			`{"dept":"b","err":1,"ok":0}`,
		},
	)
	eval_depth_case(t, `PIVOT _ ON q USING SUM(v)`, `[]`, {})
	eval_depth_case(
		t,
		`SUMMARIZE _ ORDER BY column_name`,
		`[{"mix":1},{"mix":"two"}]`,
		{`{"column_name":"mix","column_type":"mixed","count":2,"null_count":0,"approx_unique":2,"min":1,"max":"two","avg":null,"median":null}`},
	)
	eval_depth_case(
		t,
		`SUMMARIZE _`,
		`[10, 20, 30]`,
		{`{"column_name":"value","column_type":"integer","count":3,"null_count":0,"approx_unique":3,"min":10,"max":30,"avg":20,"median":20}`},
	)
	eval_depth_case(
		t,
		`DESCRIBE SELECT a, b FROM _`,
		`[]`,
		{
			`{"column_name":"a","column_type":"null","null_count":0,"non_null_count":0}`,
			`{"column_name":"b","column_type":"null","null_count":0,"non_null_count":0}`,
		},
	)
}

@(test)
sql_depth_edge_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// NTH_VALUE i64 overflow and ROWS frame i64 addition wraparound must not panic or wrap.
	eval_depth_case(
		t,
		`SELECT id,
		        NTH_VALUE(val, 9223372036854775807) OVER (ORDER BY id ROWS BETWEEN 2 PRECEDING AND UNBOUNDED FOLLOWING) AS nth_big,
		        SUM(val) OVER (ORDER BY id ROWS BETWEEN 9223372036854775807 FOLLOWING AND UNBOUNDED FOLLOWING) AS far_fut
		 FROM _ ORDER BY id`,
		`[{"id":1,"val":10},{"id":2,"val":20},{"id":3,"val":30},{"id":4,"val":40}]`,
		{
			`{"id":1,"nth_big":null,"far_fut":null}`,
			`{"id":2,"nth_big":null,"far_fut":null}`,
			`{"id":3,"nth_big":null,"far_fut":null}`,
			`{"id":4,"nth_big":null,"far_fut":null}`,
		},
	)

	// Unbounded postfix UNPIVOT/PIVOT chains are bounded by max_depth.
	{
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "SELECT * FROM _")
		for _ in 0 ..< 40 {
			strings.write_string(&sb, " UNPIVOT (v FOR k IN (a))")
		}
		prog, cerr := sql.compile(strings.to_string(sb), {max_depth = 16})
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Depth)
		if prog != nil { sql.destroy_program(prog) }
		sql.destroy_compile_error(&cerr)
	}

	// SELECT DISTINCT without ORDER BY on non-grouped window queries.
	eval_depth_case(
		t,
		`SELECT DISTINCT SUM(v) OVER (PARTITION BY dept) AS total FROM _`,
		`[{"dept":"a","v":10},{"dept":"a","v":20},{"dept":"b","v":5}]`,
		{`{"total":30}`, `{"total":5}`},
	)

	// RANGE offset frame NULL handling (NULLS LAST / NULLS FIRST), NULL offset errors, and LIMIT 0.
	eval_depth_case(
		t,
		`SELECT id,
		        COUNT(*) OVER (ORDER BY v ASC NULLS LAST RANGE BETWEEN 10 FOLLOWING AND UNBOUNDED FOLLOWING) AS hi_nulls,
		        COUNT(*) OVER (ORDER BY v ASC NULLS FIRST RANGE BETWEEN UNBOUNDED PRECEDING AND 10 PRECEDING) AS lo_nulls
		 FROM _ ORDER BY id`,
		`[{"id":1,"v":5},{"id":2,"v":10},{"id":3,"v":null}]`,
		{
			`{"id":1,"hi_nulls":1,"lo_nulls":1}`,
			`{"id":2,"hi_nulls":1,"lo_nulls":1}`,
			`{"id":3,"hi_nulls":1,"lo_nulls":1}`,
		},
	)
	eval_depth_expect_end(t, `SELECT SUM(v) OVER (ORDER BY id ROWS BETWEEN NULL PRECEDING AND CURRENT ROW) FROM _`, `[{"id":1,"v":10}]`, .Failed)
	eval_depth_expect_end(t, `SELECT SUM(v) OVER (ORDER BY v RANGE BETWEEN NULL PRECEDING AND CURRENT ROW) FROM _`, `[{"v":10}]`, .Failed)
	eval_depth_case(t, `SELECT id, ROW_NUMBER() OVER () AS rn FROM _ LIMIT 0`, `[{"id":1},{"id":2}]`, {})

	// UNPIVOT case sensitivity & DuckDB UNPIVOT statement INCLUDE NULLS / EXCLUDE NULLS.
	eval_depth_case(
		t,
		`UNPIVOT _ ON q1 ORDER BY id`,
		`[{"id":1,"Q1":100,"q1":5}]`,
		{`{"id":1,"Q1":100,"name":"q1","value":5}`},
	)
	eval_depth_case(
		t,
		`UNPIVOT _ ON a, b INCLUDE NULLS ORDER BY id, name`,
		`[{"id":1,"a":10,"b":null}]`,
		{
			`{"id":1,"name":"a","value":10}`,
			`{"id":1,"name":"b","value":null}`,
		},
	)
	eval_depth_case(
		t,
		`UNPIVOT _ ON a, b INTO NAME k VALUE v INCLUDE NULLS ORDER BY id, k`,
		`[{"id":1,"a":null,"b":2}]`,
		{
			`{"id":1,"k":"a","v":null}`,
			`{"id":1,"k":"b","v":2}`,
		},
	)

	// DESCRIBE duplicate keys in one row must not produce negative null_count.
	{
		prog, cerr := sql.compile(`DESCRIBE _`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		doc, derr := json.build(transmute([]u8)string(`[{"a":1,"a":2}]`), .Json, {dups = .All})
		testing.expect(t, derr == nil)
		root, st := query.document_value(&h, doc, true)
		testing.expect_value(t, st, query.Status.Ok)
		defer query.release(&h, root)

		col := Collected{h = &h, alloc = context.allocator}
		col.rows.allocator = context.allocator
		defer destroy_collected(&col)
		end := sql.eval(prog, &h, root, collect_cb, &col)
		testing.expect_value(t, end, sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `{"column_name":"a","column_type":"integer","null_count":0,"non_null_count":1}`)
		}
	}

	// Local WITH inside WITH RECURSIVE CTE + runtime column-count check + mixed UNION / UNION ALL.
	eval_depth_case(
		t,
		`WITH RECURSIVE r(n) AS (
			WITH seed(x) AS (SELECT 1)
			SELECT x FROM seed
			UNION ALL
			SELECT r.n + s.x FROM r JOIN seed s ON true WHERE r.n < 3
		)
		SELECT n FROM r ORDER BY n`,
		`[]`,
		{`{"n":1}`, `{"n":2}`, `{"n":3}`},
	)
	eval_depth_expect_end(
		t,
		`WITH RECURSIVE r AS (
			SELECT * FROM _
			UNION ALL
			SELECT a FROM r WHERE a < 2
		)
		SELECT * FROM r`,
		`[{"a":1,"b":2}]`,
		.Failed,
	)
	eval_depth_case(
		t,
		`WITH RECURSIVE r(n) AS (
			SELECT 1
			UNION
			SELECT n + 1 FROM r WHERE n < 3
			UNION ALL
			SELECT n + 1 FROM r WHERE n = 1
		)
		SELECT n FROM r ORDER BY n`,
		`[]`,
		{`{"n":1}`, `{"n":2}`, `{"n":2}`, `{"n":3}`},
	)

	// CTE visibility inside FROM PIVOT / FROM UNNEST subqueries, and PIVOT IN reading main `_`.
	eval_depth_case(
		t,
		`WITH c AS (SELECT 'q1' AS k)
		 PIVOT _ ON q IN ((SELECT k FROM c)) USING SUM(v) GROUP BY dept ORDER BY dept`,
		`[{"dept":"a","q":"q1","v":7},{"dept":"a","q":"q2","v":9}]`,
		{`{"dept":"a","q1":7}`},
	)
	eval_depth_case(
		t,
		`PIVOT aux ON q IN ((SELECT k FROM _)) USING SUM(v) GROUP BY dept ORDER BY dept`,
		`[{"k":"q1"}]`,
		{`{"dept":"a","q1":12}`},
		aux_names = {"aux"},
		aux_jsons = {`[{"dept":"a","q":"q1","v":12},{"dept":"a","q":"q2","v":99}]`},
	)

	// UNNEST inside PIVOT / DESCRIBE.
	eval_depth_case(
		t,
		`PIVOT UNNEST(items) ON k USING SUM(v) GROUP BY g ORDER BY g`,
		`[{"items":[{"g":"x","k":"a","v":3},{"g":"x","k":"b","v":4}]}]`,
		{`{"g":"x","a":3,"b":4}`},
	)
	eval_depth_case(
		t,
		`DESCRIBE UNNEST(items) ORDER BY column_name`,
		`[{"items":[{"k":"a","v":3}]}]`,
		{
			`{"column_name":"k","column_type":"text","null_count":0,"non_null_count":1}`,
			`{"column_name":"v","column_type":"integer","null_count":0,"non_null_count":1}`,
		},
	)

	// Column names summarize/describe/pivot/unpivot inside parens and IN (...).
	eval_depth_case(
		t,
		`SELECT (summarize) AS s, (describe) AS d FROM _ WHERE x IN (pivot, unpivot)`,
		`[{"summarize":1,"describe":2,"pivot":5,"unpivot":6,"x":5},{"summarize":3,"describe":4,"pivot":5,"unpivot":6,"x":9}]`,
		{`{"s":1,"d":2}`},
	)

	// Semantic rejections — GROUP BY / HAVING window aliases, cyclic 2-cycle WINDOW, unused invalid WINDOW,
	//     unquoted column in PIVOT IN, and ungrouped outer column in correlated subquery.
	bad_semantic := []string{
		`SELECT ROW_NUMBER() OVER (ORDER BY id) AS rn, COUNT(*) FROM _ GROUP BY 1`,
		`SELECT ROW_NUMBER() OVER (ORDER BY id) AS rn, COUNT(*) FROM _ GROUP BY rn`,
		`SELECT dept, ROW_NUMBER() OVER (ORDER BY dept) AS rn FROM _ GROUP BY dept HAVING rn > 0`,
		`SELECT id FROM _ WINDOW w AS (ROWS BETWEEN UNBOUNDED FOLLOWING AND CURRENT ROW)`,
		`PIVOT _ ON k IN (north, south) USING SUM(v)`,
		`SELECT dept, (SELECT COUNT(*) FROM aux WHERE aux.id = _.ungrouped) FROM _ GROUP BY dept`,
	}
	for bq in bad_semantic {
		prog, cerr := sql.compile(bq, {aux_names = {"aux"}})
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
		if prog != nil { sql.destroy_program(prog) }
		sql.destroy_compile_error(&cerr)
	}
	{
		prog, cerr := sql.compile(`SELECT ROW_NUMBER() OVER w1 FROM _ WINDOW w1 AS (w2), w2 AS (w1)`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
		testing.expect(t, strings.contains(cerr.message, "cyclic"))
		if prog != nil { sql.destroy_program(prog) }
		sql.destroy_compile_error(&cerr)
	}
	// Correlated subquery referencing a grouped outer column remains valid.
	eval_depth_case(
		t,
		`SELECT dept, (SELECT COUNT(*) FROM aux WHERE aux.dept = _.dept) AS n FROM _ GROUP BY dept ORDER BY dept`,
		`[{"dept":"a","v":1},{"dept":"a","v":2},{"dept":"b","v":3}]`,
		{`{"dept":"a","n":2}`, `{"dept":"b","n":1}`},
		aux_names = {"aux"},
		aux_jsons = {`[{"dept":"a"},{"dept":"a"},{"dept":"b"}]`},
	)

	// S3-52(d): No-FROM scalar subquery over input emits 1 row on multi-row input.
	eval_depth_case(
		t,
		`SELECT (SELECT MAX(a) FROM input) AS m`,
		`[{"a":1},{"a":5},{"a":3}]`,
		{`{"m":5}`},
	)
	eval_depth_case(
		t,
		`SELECT (SELECT COUNT(*) FROM input) AS c`,
		`[{"a":1},{"a":5},{"a":3}]`,
		{`{"c":3}`},
	)

	// S3-52(f): Recursive CTE honors `budget.depth` (both raising above default 1024 and tightening below).
	{
		p_rec, cerr := sql.compile(`WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 1200) SELECT COUNT(*) AS cnt FROM c`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p_rec)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		d, derr := json.build(transmute([]u8)string(`[]`), .Json)
		testing.expect(t, derr == nil)
		root, rst := query.document_value(&h, d, true)
		testing.expect_value(t, rst, query.Status.Ok)
		defer query.release(&h, root)

		col := Collected{h = &h, alloc = context.allocator}
		col.rows.allocator = context.allocator
		defer destroy_collected(&col)
		end := sql.eval(p_rec, &h, root, collect_cb, &col, nil, {budget = {depth = 1500}})
		testing.expect_value(t, end, sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `{"cnt":1200}`)
		}
	}
	eval_depth_expect_end(
		t,
		`WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 10) SELECT COUNT(*) AS cnt FROM c`,
		`[]`,
		.Exceeded,
		opts = {budget = {depth = 5}},
	)
}
