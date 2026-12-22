package sql_tests

import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:testkit"

@(private = "file")
expect_parallel_merge :: proc(
	t: ^testing.T,
	prog: ^sql.Program,
	doc1, doc2: string,
	want: []string,
	loc := #caller_location,
) {
	h1, h2: query.Heap
	query.heap_init(&h1, context.allocator)
	query.heap_init(&h2, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h1), u64(0), loc = loc)
		testing.expect_value(t, query.heap_live(&h2), u64(0), loc = loc)
		query.heap_destroy(&h1)
		query.heap_destroy(&h2)
	}
	d1, _ := json.build(transmute([]u8)doc1, .Json, {}, context.allocator)
	d2, _ := json.build(transmute([]u8)doc2, .Json, {}, context.allocator)
	v1, _ := query.document_value(&h1, d1, true); defer query.release(&h1, v1)
	v2, _ := query.document_value(&h2, d2, true); defer query.release(&h2, v2)

	r1, r2: sql.Run
	testing.expect_value(t, sql.run_init(&r1, prog, &h1, nil), query.Run_End.Done, loc = loc)
	testing.expect_value(t, sql.run_init(&r2, prog, &h2, nil), query.Run_End.Done, loc = loc)
	defer sql.run_destroy(&r1)
	defer sql.run_destroy(&r2)
	testing.expect_value(t, sql.run_doc(&r1, v1, is_framed_row = false, emit = nil, data = nil), query.Run_End.Done, loc = loc)
	testing.expect_value(t, sql.run_doc(&r2, v2, is_framed_row = false, emit = nil, data = nil), query.Run_End.Done, loc = loc)
	testing.expect_value(t, sql.run_merge_groups(&r1, &r2), query.Run_End.Done, loc = loc)

	mcol := Collected{h = &h1, alloc = context.allocator}
	defer destroy_collected(&mcol)
	testing.expect_value(t, sql.run_finish(&r1, collect_cb, &mcol), query.Run_End.Done, loc = loc)
	testing.expect_value(t, len(mcol.rows), len(want), loc = loc)
	for i in 0 ..< min(len(mcol.rows), len(want)) {
		testing.expect_value(t, mcol.rows[i], want[i], loc = loc)
	}
}

@(test)
sql_median_aggregate :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_sql_cases(t, []Sql_Case{
		// Odd/even counts, NULLs, empty, DISTINCT, GROUP BY/HAVING/ORDER BY, exact >2^53 i64, extreme floats, mixed float+i64.
		{sql = "SELECT MEDIAN(v) FROM _", doc = `[{"v":10},{"v":2},{"v":30},{"v":5},{"v":1}]`, want = {`{"median":5}`}},
		{sql = "SELECT MEDIAN(v) FROM _", doc = `[{"v":10},{"v":2},{"v":4},{"v":6}]`, want = {`{"median":5}`}},
		{sql = "SELECT MEDIAN(v) FROM _", doc = `[{"v":1},{"v":2},{"v":3},{"v":4}]`, want = {`{"median":2.5}`}},
		{sql = "SELECT MEDIAN(v) FROM _", doc = `[{"v":null},{"v":10},{"v":20},{"v":null},{"v":30}]`, want = {`{"median":20}`}},
		{sql = "SELECT MEDIAN(v) FROM _", doc = `[{"v":null},{"v":null}]`, want = {`{"median":null}`}},
		{sql = "SELECT MEDIAN(v) FROM _", doc = `[]`, want = {`{"median":null}`}},
		{sql = "SELECT MEDIAN(DISTINCT v) AS m FROM _", doc = `[{"v":1},{"v":1},{"v":1},{"v":10},{"v":20}]`, want = {`{"m":10}`}},
		{
			sql = "SELECT g, MEDIAN(v) AS m FROM _ GROUP BY g HAVING MEDIAN(v) >= 5 ORDER BY g",
			doc = `[{"g":"a","v":1},{"g":"a","v":2},{"g":"b","v":5},{"g":"b","v":5},{"g":"b","v":5},{"g":"c","v":10},{"g":"c","v":20}]`,
			want = {`{"g":"b","m":5}`, `{"g":"c","m":15}`},
		},
		{sql = "SELECT MEDIAN(v) AS m FROM _", doc = `[{"v":9007199254740993},{"v":9007199254740995},{"v":9007199254740997}]`, want = {`{"m":9007199254740995}`}},
		{sql = "SELECT MEDIAN(v) AS m FROM _", doc = `[{"v":-9007199254740991},{"v":9007199254740992}]`, want = {`{"m":0.5}`}},
		{sql = "SELECT MEDIAN(v) AS m FROM _", doc = `[{"v":-1e308},{"v":1e308}]`, want = {`{"m":0}`}},
		// S3-52(b): Mixed float + exact i64 > 2^53 must never lossily downcast the exact i64 median to f64.
		{sql = "SELECT MEDIAN(v) AS m FROM _", doc = `[{"v":1.5},{"v":9007199254740993},{"v":9007199254740995}]`, want = {`{"m":9007199254740993}`}},
		{sql = "SELECT MEDIAN(v) AS m FROM _", doc = `[{"v":1.5},{"v":9007199254740993},{"v":9007199254740997},{"v":9007199254740999}]`, want = {`{"m":9007199254740995}`}},
	})

	// Parallel merge eligibility: MEDIAN(v) is parallel-mergeable; MEDIAN(DISTINCT v) is not.
	p1, e1 := sql.compile("SELECT g, MEDIAN(v) FROM _ GROUP BY g")
	testing.expect_value(t, e1.kind, query.Compile_Error_Kind.None)
	defer sql.destroy_program(p1)
	testing.expect(t, sql.is_parallel_algebraic_group(p1))

	p2, e2 := sql.compile("SELECT g, MEDIAN(DISTINCT v) FROM _ GROUP BY g")
	testing.expect_value(t, e2.kind, query.Compile_Error_Kind.None)
	defer sql.destroy_program(p2)
	testing.expect(t, !sql.is_parallel_algebraic_group(p2))

	// Parallel cross-heap merge correctness for MEDIAN (normal and safe-int dst + float/>2^53 src).
	expect_parallel_merge(
		t, p1,
		`[{"g":"x","v":100},{"g":"x","v":1},{"g":"y","v":10}]`,
		`[{"g":"x","v":50},{"g":"y","v":20},{"g":"z","v":7}]`,
		{`{"g":"x","median":50}`, `{"g":"y","median":15}`, `{"g":"z","median":7}`},
	)
	expect_parallel_merge(
		t, p1,
		`[{"g":"k","v":10},{"g":"k","v":20}]`,
		`[{"g":"k","v":1.5},{"g":"k","v":9007199254740993},{"g":"k","v":9007199254740995},{"g":"k","v":9007199254740997},{"g":"k","v":9007199254740999}]`,
		{`{"g":"k","median":9007199254740993}`},
	)
}

@(test)
sql_union_and_union_all :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_sql_cases(t, []Sql_Case{
		// Basic UNION deduplicates and adopts branch-1 column names.
		{sql = "SELECT a AS x FROM _ WHERE a <= 2 UNION SELECT b FROM _ WHERE b >= 2 ORDER BY x", doc = `[{"a":1,"b":2},{"a":2,"b":3},{"a":3,"b":1}]`, want = {`{"x":1}`, `{"x":2}`, `{"x":3}`}},
		// UNION ALL preserves duplicates and streams with early LIMIT/OFFSET.
		{sql = "SELECT a FROM _ UNION ALL SELECT a FROM _ LIMIT 3 OFFSET 1", doc = `[{"a":10},{"a":20}]`, want = {`{"a":20}`, `{"a":10}`, `{"a":20}`}},
		// Mixed UNION and UNION ALL left-to-right semantics.
		{sql = "SELECT 1 AS v UNION SELECT 1 AS v UNION ALL SELECT 1 AS v", doc = `[]`, want = {`{"v":1}`, `{"v":1}`}},
		{sql = "SELECT 1 AS v UNION ALL SELECT 1 AS v UNION SELECT 1 AS v", doc = `[]`, want = {`{"v":1}`}},
		// Compound ORDER BY by ordinal + DESC + LIMIT.
		{
			sql = "SELECT a, b FROM t1 UNION ALL SELECT c, d FROM t2 ORDER BY 1 DESC, 2 ASC LIMIT 2",
			doc = `[]`,
			want = {`{"a":3,"b":"z"}`, `{"a":2,"b":"a"}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1,"b":"x"},{"a":2,"b":"b"}]`, `[{"c":2,"d":"a"},{"c":3,"d":"z"}]`},
		},
		// UNION inside CTE and derived subquery.
		{
			sql = "WITH both AS (SELECT a AS k FROM t1 UNION SELECT a AS k FROM t2) SELECT k FROM both ORDER BY k",
			doc = `[]`,
			want = {`{"k":1}`, `{"k":2}`, `{"k":3}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1},{"a":2}]`, `[{"a":2},{"a":3}]`},
		},
		// Parenthesized branches with per-branch ORDER BY / LIMIT.
		{sql = "(SELECT a FROM _ ORDER BY a ASC LIMIT 1) UNION ALL (SELECT a FROM _ ORDER BY a DESC LIMIT 1)", doc = `[{"a":3},{"a":1},{"a":2}]`, want = {`{"a":1}`, `{"a":3}`}},
		// Parenthesized WITH in lead UNION branch does not lose CTE or leak it.
		{sql = "(WITH c AS (SELECT 1 AS x) SELECT x FROM c) UNION SELECT 2 ORDER BY x", doc = `[]`, want = {`{"x":1}`, `{"x":2}`}},
		// Omitted FROM with column references in UNION reads main rows.
		{sql = "SELECT a UNION SELECT b ORDER BY a", doc = `{"a":1,"b":2}`, want = {`{"a":1}`, `{"a":2}`}},
	})

	// Column count mismatch and duplicate explicit aliases fail cleanly at compile time.
	expect_sql_compile_err(t, {"SELECT 1, 2 UNION SELECT 3", "SELECT 1 AS x, 2 AS x UNION SELECT 3, 4"}, .Semantic)

	// Static aux record-cap propagation.
	Cap_Case :: struct {
		sql:     string,
		name:    string,
		has_cap: bool,
		cap:     u64,
		msg:     string,
	}
	for tc in ([?]Cap_Case{
		{"SELECT a FROM 'u1.ndjson' UNION ALL SELECT a FROM 'u2.ndjson' LIMIT 50 OFFSET 10", "u1.ndjson", true, 60, "u1 cap 60"},
		{"SELECT a FROM 'u1.ndjson' UNION ALL SELECT a FROM 'u2.ndjson' LIMIT 50 OFFSET 10", "u2.ndjson", true, 60, "u2 cap 60"},
		{"SELECT a FROM 'u1.ndjson' UNION ALL SELECT a FROM 'u1.ndjson' WHERE a > 5 LIMIT 10", "u1.ndjson", false, 0, "mixed bounded+filtered reuse must stay unbounded"},
		{"SELECT a FROM 'u1.ndjson' UNION SELECT a FROM 'u2.ndjson' LIMIT 10", "u1.ndjson", false, 0, "UNION dedup must stay unbounded"},
		{"SELECT a FROM 'u1.ndjson' LIMIT 0", "u1.ndjson", true, 0, "LIMIT 0 caps to 0 records"},
		{"(SELECT a FROM 'u1.ndjson' OFFSET 100) UNION ALL (SELECT a FROM 'u2.ndjson' LIMIT 50 OFFSET 100) LIMIT 10", "u1.ndjson", true, 110, "u1 branch OFFSET 100 + outer LIMIT 10 => cap 110"},
		{"(SELECT a FROM 'u1.ndjson' OFFSET 100) UNION ALL (SELECT a FROM 'u2.ndjson' LIMIT 50 OFFSET 100) LIMIT 10", "u2.ndjson", true, 110, "u2 branch OFFSET 100 + min(50,10) => cap 110"},
		{"SELECT a, $u1 FROM 'u1.ndjson' LIMIT 1", "u1.ndjson", false, 0, "$param reference must leave aux unbounded"},
	}) {
		p, e := sql.compile(tc.sql)
		testing.expect_value(t, e.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p)
		n, ok := query.aux_named_for(&p.doc_plan, tc.name)
		if tc.has_cap {
			testing.expect(t, ok && n.has_max_records && n.max_records == tc.cap, tc.msg)
		} else {
			testing.expect(t, ok && !n.has_max_records, tc.msg)
		}
	}
}

@(test)
sql_percent_rank_and_cume_dist :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_sql_cases(t, []Sql_Case{
		// Partitioned PERCENT_RANK and CUME_DIST with ties, distinct values, and a single-row partition.
		{
			sql = `SELECT g, v, ROUND(PERCENT_RANK() OVER (PARTITION BY g ORDER BY v), 4) AS pr, CUME_DIST() OVER (PARTITION BY g ORDER BY v) AS cd FROM _ ORDER BY g, v`,
			doc = `[{"g":"a","v":10},{"g":"a","v":10},{"g":"a","v":20},{"g":"a","v":30},{"g":"b","v":42},{"g":"c","v":1},{"g":"c","v":2},{"g":"c","v":3},{"g":"c","v":4},{"g":"c","v":5}]`,
			want = {
				`{"g":"a","v":10,"pr":0,"cd":0.5}`,
				`{"g":"a","v":10,"pr":0,"cd":0.5}`,
				`{"g":"a","v":20,"pr":0.6667,"cd":0.75}`,
				`{"g":"a","v":30,"pr":1,"cd":1}`,
				`{"g":"b","v":42,"pr":0,"cd":1}`,
				`{"g":"c","v":1,"pr":0,"cd":0.2}`,
				`{"g":"c","v":2,"pr":0.25,"cd":0.4}`,
				`{"g":"c","v":3,"pr":0.5,"cd":0.6}`,
				`{"g":"c","v":4,"pr":0.75,"cd":0.8}`,
				`{"g":"c","v":5,"pr":1,"cd":1}`,
			},
		},
		// Without ORDER BY, all rows in each partition are peers: PERCENT_RANK = 0, CUME_DIST = 1.
		{
			sql = `SELECT v, PERCENT_RANK() OVER (), CUME_DIST() OVER () FROM _ ORDER BY v`,
			doc = `[{"v":1},{"v":2},{"v":3}]`,
			want = {`{"v":1,"percent_rank":0,"cume_dist":1}`, `{"v":2,"percent_rank":0,"cume_dist":1}`, `{"v":3,"percent_rank":0,"cume_dist":1}`},
		},
		// DESC order and NULL peer handling.
		{
			sql = `SELECT v, ROUND(PERCENT_RANK() OVER (ORDER BY v DESC NULLS LAST), 4) AS pr, CUME_DIST() OVER (ORDER BY v DESC NULLS LAST) AS cd FROM _ ORDER BY v DESC NULLS LAST`,
			doc = `[{"v":30},{"v":10},{"v":null},{"v":null}]`,
			want = {`{"v":30,"pr":0,"cd":0.25}`, `{"v":10,"pr":0.3333,"cd":0.5}`, `{"v":null,"pr":0.6667,"cd":1}`, `{"v":null,"pr":0.6667,"cd":1}`},
		},
		// Exact unrounded float values (e.g. 0.25, 0.5, 0.75).
		{
			sql = `SELECT v, PERCENT_RANK() OVER (ORDER BY v) AS pr, CUME_DIST() OVER (ORDER BY v) AS cd FROM _ ORDER BY v`,
			doc = `[{"v":1},{"v":2},{"v":3},{"v":4},{"v":5}]`,
			want = {`{"v":1,"pr":0,"cd":0.2}`, `{"v":2,"pr":0.25,"cd":0.4}`, `{"v":3,"pr":0.5,"cd":0.6}`, `{"v":4,"pr":0.75,"cd":0.8}`, `{"v":5,"pr":1,"cd":1}`},
		},
	})
}

@(test)
sql_intersect_and_except :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_sql_cases(t, []Sql_Case{
		// INTERSECT / INTERSECT DISTINCT / INTERSECT ALL / EXCEPT / EXCEPT DISTINCT / EXCEPT ALL.
		{
			sql = `SELECT a AS x FROM t1 INTERSECT SELECT b FROM t2 ORDER BY x`,
			want = {`{"x":2}`, `{"x":3}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1},{"a":2},{"a":2},{"a":2},{"a":3}]`, `[{"b":2},{"b":2},{"b":3},{"b":4}]`},
		},
		{
			sql = `SELECT a AS x FROM t1 INTERSECT DISTINCT SELECT b FROM t2 ORDER BY x`,
			want = {`{"x":2}`, `{"x":3}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1},{"a":2},{"a":2},{"a":3}]`, `[{"b":2},{"b":2},{"b":3},{"b":4}]`},
		},
		{
			sql = `SELECT a AS x FROM t1 INTERSECT ALL SELECT b FROM t2 ORDER BY x`,
			want = {`{"x":2}`, `{"x":2}`, `{"x":3}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1},{"a":2},{"a":2},{"a":2},{"a":3}]`, `[{"b":2},{"b":2},{"b":3},{"b":3},{"b":4}]`},
		},
		{
			sql = `SELECT a AS x FROM t1 EXCEPT SELECT b FROM t2 ORDER BY x`,
			want = {`{"x":1}`, `{"x":4}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1},{"a":1},{"a":2},{"a":2},{"a":4}]`, `[{"b":2},{"b":3}]`},
		},
		{
			sql = `SELECT a AS x FROM t1 EXCEPT DISTINCT SELECT b FROM t2 ORDER BY x`,
			want = {`{"x":1}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1},{"a":1},{"a":2}]`, `[{"b":2},{"b":3}]`},
		},
		{
			sql = `SELECT a AS x FROM t1 EXCEPT ALL SELECT b FROM t2 ORDER BY x`,
			want = {`{"x":1}`, `{"x":1}`, `{"x":2}`, `{"x":4}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1},{"a":1},{"a":2},{"a":2},{"a":2},{"a":3},{"a":4}]`, `[{"b":2},{"b":2},{"b":3},{"b":3},{"b":5}]`},
		},
		// Standard SQL precedence: INTERSECT binds tighter than UNION and EXCEPT; parens override; left-assoc.
		{
			sql = `SELECT v FROM a UNION SELECT v FROM b INTERSECT SELECT v FROM c ORDER BY v`,
			want = {`{"v":1}`, `{"v":3}`},
			aux_names = {"a", "b", "c"},
			aux_jsons = {`[{"v":1}]`, `[{"v":2},{"v":3}]`, `[{"v":3},{"v":4}]`},
		},
		{
			sql = `(SELECT v FROM a UNION SELECT v FROM b) INTERSECT SELECT v FROM c ORDER BY v`,
			want = {`{"v":3}`},
			aux_names = {"a", "b", "c"},
			aux_jsons = {`[{"v":1}]`, `[{"v":2},{"v":3}]`, `[{"v":3},{"v":4}]`},
		},
		{
			sql = `SELECT v FROM a EXCEPT SELECT v FROM b INTERSECT SELECT v FROM c ORDER BY v`,
			want = {`{"v":1}`},
			aux_names = {"a", "b", "c"},
			aux_jsons = {`[{"v":1},{"v":2}]`, `[{"v":1},{"v":2}]`, `[{"v":2},{"v":3}]`},
		},
		{
			sql = `(SELECT v FROM a EXCEPT SELECT v FROM b) INTERSECT SELECT v FROM c ORDER BY v`,
			want = {},
			aux_names = {"a", "b", "c"},
			aux_jsons = {`[{"v":1},{"v":2}]`, `[{"v":1},{"v":2}]`, `[{"v":2},{"v":3}]`},
		},
		{
			sql = `SELECT v FROM a EXCEPT SELECT v FROM b UNION SELECT v FROM c ORDER BY v`,
			want = {`{"v":1}`, `{"v":2}`},
			aux_names = {"a", "b", "c"},
			aux_jsons = {`[{"v":1},{"v":2}]`, `[{"v":2}]`, `[{"v":2}]`},
		},
		{
			sql = `SELECT v FROM a UNION SELECT v FROM b EXCEPT SELECT v FROM c ORDER BY v`,
			want = {`{"v":2}`},
			aux_names = {"a", "b", "c"},
			aux_jsons = {`[{"v":1}]`, `[{"v":2}]`, `[{"v":1}]`},
		},
		{
			sql = `SELECT v FROM a INTERSECT SELECT v FROM b INTERSECT SELECT v FROM c ORDER BY v`,
			want = {`{"v":2}`},
			aux_names = {"a", "b", "c"},
			aux_jsons = {`[{"v":1},{"v":2},{"v":3}]`, `[{"v":2},{"v":3},{"v":4}]`, `[{"v":0},{"v":2}]`},
		},
		{
			sql = `SELECT v FROM a EXCEPT SELECT v FROM b EXCEPT SELECT v FROM c ORDER BY v`,
			want = {`{"v":3}`},
			aux_names = {"a", "b", "c"},
			aux_jsons = {`[{"v":1},{"v":2},{"v":3}]`, `[{"v":1}]`, `[{"v":2}]`},
		},
		// Compound ORDER BY + LIMIT + OFFSET, unordered LIMIT / OFFSET, LIMIT 0, parenthesized branch ORDER BY/LIMIT.
		{
			sql = `SELECT a FROM t1 INTERSECT SELECT b FROM t2 ORDER BY a DESC LIMIT 2 OFFSET 1`,
			want = {`{"a":3}`, `{"a":2}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1},{"a":2},{"a":3},{"a":4}]`, `[{"b":2},{"b":3},{"b":4},{"b":5}]`},
		},
		{
			sql = `SELECT a FROM t1 EXCEPT SELECT b FROM t2 LIMIT 1 OFFSET 1`,
			want = {`{"a":3}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1},{"a":2},{"a":3},{"a":4}]`, `[{"b":2}]`},
		},
		{
			sql = `SELECT a FROM t1 INTERSECT SELECT b FROM t2 LIMIT 0`,
			want = {},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1},{"a":2}]`, `[{"b":1},{"b":2}]`},
		},
		{
			sql = `(SELECT v FROM a UNION SELECT v FROM b ORDER BY v ASC LIMIT 2) INTERSECT SELECT v FROM c ORDER BY v`,
			want = {`{"v":2}`},
			aux_names = {"a", "b", "c"},
			aux_jsons = {`[{"v":1},{"v":3}]`, `[{"v":2},{"v":4}]`, `[{"v":2},{"v":3}]`},
		},
		// NULL equality in set operations (NULL == NULL, missing field == NULL under permissive, multi-column NULLs).
		{
			sql = `SELECT a, b FROM t1 INTERSECT SELECT c, d FROM t2 ORDER BY a NULLS FIRST, b NULLS FIRST`,
			want = {`{"a":null,"b":1}`, `{"a":1,"b":null}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":null,"b":1},{"a":null,"b":1},{"a":1,"b":null},{"a":2,"b":3}]`, `[{"c":null,"d":1},{"c":1},{"c":9,"d":9}]`},
			permissive = true,
		},
		{
			sql = `SELECT a FROM t1 INTERSECT ALL SELECT b FROM t2 ORDER BY a NULLS FIRST`,
			want = {`{"a":null}`, `{"a":null}`, `{"a":1}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":null},{"a":null},{"a":null},{"a":1}]`, `[{"b":null},{},{"b":1},{"b":1}]`},
			permissive = true,
		},
		{
			sql = `SELECT a FROM t1 EXCEPT SELECT b FROM t2 ORDER BY a NULLS FIRST`,
			want = {`{"a":2}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":null},{"a":null},{"a":1},{"a":2}]`, `[{"b":null},{"b":1}]`},
		},
		{
			sql = `SELECT a FROM t1 EXCEPT ALL SELECT b FROM t2 ORDER BY a NULLS FIRST`,
			want = {`{"a":null}`, `{"a":2}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":null},{"a":null},{"a":1},{"a":2}]`, `[{"b":null},{"b":1},{"b":1}]`},
		},
		// SELECT * positional column remap + runtime column count mismatch + inside CTE.
		{
			sql = `SELECT * FROM t1 INTERSECT SELECT * FROM t2 ORDER BY a`,
			want = {`{"a":2,"b":"y"}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1,"b":"x"},{"a":2,"b":"y"}]`, `[{"p":2,"q":"y"},{"p":3,"q":"z"}]`},
		},
		{
			sql = `SELECT * FROM t1 INTERSECT SELECT * FROM t2`,
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"a":1,"b":2}]`, `[{"x":1}]`},
			want_end = .Failed,
		},
		{
			sql = `WITH common AS (SELECT v FROM t1 INTERSECT SELECT v FROM t2) SELECT v FROM common EXCEPT SELECT 2 ORDER BY v`,
			want = {`{"v":3}`},
			aux_names = {"t1", "t2"},
			aux_jsons = {`[{"v":1},{"v":2},{"v":3}]`, `[{"v":2},{"v":3},{"v":4}]`},
		},
	}, default_doc = `[]`)

	// Compile-time column count mismatch for INTERSECT and EXCEPT.
	expect_sql_compile_err(t, {
		`SELECT 1, 2 INTERSECT SELECT 3`,
		`SELECT 1, 2 EXCEPT SELECT 3`,
		`SELECT 1 UNION SELECT 2 INTERSECT SELECT 3, 4`,
		`SELECT 1, 2 UNION SELECT 3 INTERSECT SELECT 4`,
		`WITH RECURSIVE r(n) AS (SELECT 1 INTERSECT SELECT n FROM r) SELECT * FROM r`,
		`WITH RECURSIVE r(n) AS (SELECT 1 EXCEPT SELECT n FROM r) SELECT * FROM r`,
	}, .Semantic)

	// Static aux record-cap propagation must remain unbounded for INTERSECT / EXCEPT.
	for q in ([?]string{
		`SELECT a FROM 'u1.ndjson' INTERSECT SELECT a FROM 'u2.ndjson' LIMIT 10`,
		`SELECT a FROM 'u1.ndjson' EXCEPT SELECT a FROM 'u2.ndjson' LIMIT 10`,
	}) {
		p, e := sql.compile(q)
		testing.expect_value(t, e.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p)
		n1, ok1 := query.aux_named_for(&p.doc_plan, "u1.ndjson")
		testing.expect(t, ok1 && !n1.has_max_records, q)
	}
}

@(test)
sql_func_error_messages :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		sql:      string,
		want_msg: string,
	}
	cases := [?]Case{
		{`SELECT FOO(1) FROM _`, `unknown SQL function 'FOO'`},
		{`SELECT my_func(a, b) FROM _`, `unknown SQL function 'my_func'`},
		{`SELECT SUBSTR('abc') FROM _`, `SQL function 'SUBSTR' expects 2 or 3 arguments, got 1`},
		{`SELECT SUBSTR('abc', 1, 2, 3) FROM _`, `SQL function 'SUBSTR' expects 2 or 3 arguments, got 4`},
		{`SELECT LOWER() FROM _`, `SQL function 'LOWER' expects 1 argument, got 0`},
		{`SELECT LOWER('a', 'b') FROM _`, `SQL function 'LOWER' expects 1 argument, got 2`},
		{`SELECT REPLACE('a', 'b') FROM _`, `SQL function 'REPLACE' expects 3 arguments, got 2`},
		{`SELECT RANK(1) OVER () FROM _`, `SQL function 'RANK' expects 0 arguments, got 1`},
		{`SELECT PERCENT_RANK(1) OVER () FROM _`, `SQL function 'PERCENT_RANK' expects 0 arguments, got 1`},
		{`SELECT CUME_DIST(1, 2) OVER () FROM _`, `SQL function 'CUME_DIST' expects 0 arguments, got 2`},
		{`SELECT COALESCE() FROM _`, `SQL function 'COALESCE' expects at least 1 argument, got 0`},
		{`SELECT CONCAT_WS(',') FROM _`, `SQL function 'CONCAT_WS' expects at least 2 arguments, got 1`},
		{`SELECT LAG() OVER () FROM _`, `SQL function 'LAG' expects 1 to 3 arguments, got 0`},
		{`SELECT LAG(a, 1, 0, 9) OVER () FROM _`, `SQL function 'LAG' expects 1 to 3 arguments, got 4`},
		{`SELECT LOWER(a) OVER () FROM _`, `SQL function 'LOWER' cannot be used as a window function`},
		{`SELECT PERCENT_RANK() FROM _`, `window function 'PERCENT_RANK' requires an OVER clause`},
		{`SELECT CUME_DIST() FROM _`, `window function 'CUME_DIST' requires an OVER clause`},
	}

	for c in cases {
		p, cerr := sql.compile(c.sql)
		defer query.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, p == nil, c.sql)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.Semantic)
		testing.expect(t, cerr.message_owned, c.sql)
		testing.expect_value(t, cerr.message, c.want_msg)
	}

	// Substring check: unknown-function errors retain "unknown SQL function".
	{
		p, cerr := sql.compile(`SELECT NO_SUCH_FN(x) FROM _`)
		defer query.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, strings.contains(cerr.message, "unknown SQL function"))
		testing.expect(t, strings.contains(cerr.message, "NO_SUCH_FN"))
	}
}

@(test)
sql_exact_decimal_sum_and_cast_decimal :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Exact decimal SUM() eliminates IEEE-754 float drift (`0.1 + 0.2 == 0.3`, not `0.30000000000000004`).
	eval_sql_case(t, {sql = `SELECT SUM(x) AS s FROM _`, doc = `[{"x":0.1},{"x":0.2}]`, want = {`{"s":0.3}`}})
	eval_sql_case(t, {sql = `SELECT SUM(x) AS s FROM _`, doc = `[{"x":19.99},{"x":0.01},{"x":100.00}]`, want = {`{"s":120}`}})
	eval_sql_case(t, {sql = `SELECT SUM(x) AS s FROM _`, doc = `[{"x":0.1},{"x":0.2},{"x":0.3},{"x":0.4}]`, want = {`{"s":1}`}})
	// Mixed int + decimal stays exact.
	eval_sql_case(t, {sql = `SELECT SUM(x) AS s FROM _`, doc = `[{"x":1},{"x":0.1},{"x":0.2}]`, want = {`{"s":1.3}`}})
	// Scientific notation falls back to f64 cleanly.
	eval_sql_case(t, {sql = `SELECT SUM(x) AS s FROM _`, doc = `[{"x":1e2},{"x":0.5}]`, want = {`{"s":100.5}`}})

	// CAST(... AS DECIMAL(p[, s])) / NUMERIC(p[, s]) rounds to scale `s` when provided.
	eval_sql_case(t, {
		sql  = `SELECT CAST(1.234 AS DECIMAL(10, 2)) AS a, CAST('1.235' AS NUMERIC(10, 2)) AS b, CAST(1.6 AS DECIMAL(10)) AS c FROM _`,
		doc  = `[{}]`,
		want = {`{"a":1.23,"b":1.24,"c":2}`},
	})
}
