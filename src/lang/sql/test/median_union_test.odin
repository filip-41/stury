package sql_tests

import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:testkit"

@(private = "file")
run_sql_check :: proc(
	t: ^testing.T,
	src_sql: string,
	json_doc: string,
	want: []string,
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
			if at.name != "" { query.release(&h, at.value) }
		}
		delete(aux_tables)
	}
	for aj, i in aux_jsons {
		adoc, aerr := json.build(transmute([]u8)aj, .Json, {}, context.allocator)
		testing.expect(t, aerr == nil, "aux parse failed", loc = loc)
		if aerr != nil { return }
		av, ast := query.document_value(&h, adoc, true)
		testing.expect_value(t, ast, query.Status.Ok, loc = loc)
		aux_tables[i] = {name = aux_names[i], value = av}
	}

	doc, derr := json.build(transmute([]u8)json_doc, .Json, {}, context.allocator)
	testing.expect(t, derr == nil, "doc parse failed", loc = loc)
	if derr != nil { return }
	dv, dst := query.document_value(&h, doc, true)
	testing.expect_value(t, dst, query.Status.Ok, loc = loc)
	defer query.release(&h, dv)

	col := Collected{h = &h, alloc = context.allocator}
	defer destroy_collected(&col)

	run: sql.Run
	testing.expect_value(t, sql.run_init(&run, prog, &h, aux_tables), sql.Run_End.Done, loc = loc)
	defer sql.run_destroy(&run)
	testing.expect_value(t, sql.run_doc(&run, dv, is_framed_row = false, emit = collect_cb, data = &col), sql.Run_End.Done, loc = loc)
	testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), sql.Run_End.Done, loc = loc)

	testing.expect_value(t, len(col.rows), len(want), loc = loc)
	for i in 0 ..< min(len(col.rows), len(want)) {
		testing.expect_value(t, col.rows[i], want[i], loc = loc)
	}
}

@(test)
sql_median_aggregate :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Odd count, unsorted, exact integer.
	run_sql_check(t, "SELECT MEDIAN(v) FROM _", `[{"v":10},{"v":2},{"v":30},{"v":5},{"v":1}]`, {`{"median":5}`})

	// Even count: exact integer midpoint vs fractional midpoint.
	run_sql_check(t, "SELECT MEDIAN(v) FROM _", `[{"v":10},{"v":2},{"v":4},{"v":6}]`, {`{"median":5}`})
	run_sql_check(t, "SELECT MEDIAN(v) FROM _", `[{"v":1},{"v":2},{"v":3},{"v":4}]`, {`{"median":2.5}`})

	// NULLs ignored, empty / all-NULL yields NULL.
	run_sql_check(t, "SELECT MEDIAN(v) FROM _", `[{"v":null},{"v":10},{"v":20},{"v":null},{"v":30}]`, {`{"median":20}`})
	run_sql_check(t, "SELECT MEDIAN(v) FROM _", `[{"v":null},{"v":null}]`, {`{"median":null}`})
	run_sql_check(t, "SELECT MEDIAN(v) FROM _", `[]`, {`{"median":null}`})

	// MEDIAN(DISTINCT v).
	run_sql_check(t, "SELECT MEDIAN(DISTINCT v) AS m FROM _", `[{"v":1},{"v":1},{"v":1},{"v":10},{"v":20}]`, {`{"m":10}`})

	// GROUP BY + HAVING + ORDER BY with MEDIAN and all-duplicate groups.
	run_sql_check(
		t,
		"SELECT g, MEDIAN(v) AS m FROM _ GROUP BY g HAVING MEDIAN(v) >= 5 ORDER BY g",
		`[{"g":"a","v":1},{"g":"a","v":2},{"g":"b","v":5},{"g":"b","v":5},{"g":"b","v":5},{"g":"c","v":10},{"g":"c","v":20}]`,
		{`{"g":"b","m":5}`, `{"g":"c","m":15}`},
	)

	// Exact large integers > 2^53 (spills to exact path without losing precision).
	run_sql_check(
		t,
		"SELECT MEDIAN(v) AS m FROM _",
		`[{"v":9007199254740993},{"v":9007199254740995},{"v":9007199254740997}]`,
		{`{"m":9007199254740995}`},
	)
	// Opposite-sign safe i64s whose difference > 2^53 (must yield exact 0.5, not 1).
	run_sql_check(
		t,
		"SELECT MEDIAN(v) AS m FROM _",
		`[{"v":-9007199254740991},{"v":9007199254740992}]`,
		{`{"m":0.5}`},
	)
	// Extreme finite floats: [-1e308, 1e308] midpoint is 0, not +Inf.
	run_sql_check(
		t,
		"SELECT MEDIAN(v) AS m FROM _",
		`[{"v":-1e308},{"v":1e308}]`,
		{`{"m":0}`},
	)

	// Parallel merge eligibility: MEDIAN(v) is parallel-mergeable; MEDIAN(DISTINCT v) is not.
	p1, e1 := sql.compile("SELECT g, MEDIAN(v) FROM _ GROUP BY g")
	testing.expect_value(t, e1.kind, sql.Error_Kind.None)
	defer sql.destroy_program(p1)
	testing.expect(t, sql.is_parallel_algebraic_group(p1))

	p2, e2 := sql.compile("SELECT g, MEDIAN(DISTINCT v) FROM _ GROUP BY g")
	testing.expect_value(t, e2.kind, sql.Error_Kind.None)
	defer sql.destroy_program(p2)
	testing.expect(t, !sql.is_parallel_algebraic_group(p2))

	// Parallel cross-heap merge correctness for MEDIAN.
	h1, h2: query.Heap
	query.heap_init(&h1, context.allocator)
	query.heap_init(&h2, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h1), u64(0))
		testing.expect_value(t, query.heap_live(&h2), u64(0))
		query.heap_destroy(&h1)
		query.heap_destroy(&h2)
	}
	d1, _ := json.build(transmute([]u8)string(`[{"g":"x","v":100},{"g":"x","v":1},{"g":"y","v":10}]`), .Json, {}, context.allocator)
	d2, _ := json.build(transmute([]u8)string(`[{"g":"x","v":50},{"g":"y","v":20},{"g":"z","v":7}]`), .Json, {}, context.allocator)
	v1, _ := query.document_value(&h1, d1, true); defer query.release(&h1, v1)
	v2, _ := query.document_value(&h2, d2, true); defer query.release(&h2, v2)

	r1, r2: sql.Run
	testing.expect_value(t, sql.run_init(&r1, p1, &h1, nil), sql.Run_End.Done)
	testing.expect_value(t, sql.run_init(&r2, p1, &h2, nil), sql.Run_End.Done)
	defer sql.run_destroy(&r1)
	defer sql.run_destroy(&r2)
	testing.expect_value(t, sql.run_doc(&r1, v1, is_framed_row = false, emit = nil, data = nil), sql.Run_End.Done)
	testing.expect_value(t, sql.run_doc(&r2, v2, is_framed_row = false, emit = nil, data = nil), sql.Run_End.Done)
	testing.expect_value(t, sql.run_merge_groups(&r1, &r2), sql.Run_End.Done)

	mcol := Collected{h = &h1, alloc = context.allocator}
	defer destroy_collected(&mcol)
	testing.expect_value(t, sql.run_finish(&r1, collect_cb, &mcol), sql.Run_End.Done)
	testing.expect_value(t, len(mcol.rows), 3)
	testing.expect_value(t, mcol.rows[0], `{"g":"x","median":50}`)
	testing.expect_value(t, mcol.rows[1], `{"g":"y","median":15}`)
	testing.expect_value(t, mcol.rows[2], `{"g":"z","median":7}`)

	// S3-52(b): Mixed float + exact i64 > 2^53 must never lossily downcast the exact i64 median to f64.
	run_sql_check(
		t,
		"SELECT MEDIAN(v) AS m FROM _",
		`[{"v":1.5},{"v":9007199254740993},{"v":9007199254740995}]`,
		{`{"m":9007199254740993}`},
	)
	run_sql_check(
		t,
		"SELECT MEDIAN(v) AS m FROM _",
		`[{"v":1.5},{"v":9007199254740993},{"v":9007199254740997},{"v":9007199254740999}]`,
		{`{"m":9007199254740995}`},
	)

	// Parallel merge where dst has safe ints (`not_int = false`) and src has float + >2^53 int (`not_int = true, use_exact = true`).
	{
		h3, h4: query.Heap
		query.heap_init(&h3, context.allocator)
		query.heap_init(&h4, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h3), u64(0))
			testing.expect_value(t, query.heap_live(&h4), u64(0))
			query.heap_destroy(&h3)
			query.heap_destroy(&h4)
		}
		d3, _ := json.build(transmute([]u8)string(`[{"g":"k","v":10},{"g":"k","v":20}]`), .Json, {}, context.allocator)
		d4, _ := json.build(transmute([]u8)string(`[{"g":"k","v":1.5},{"g":"k","v":9007199254740993},{"g":"k","v":9007199254740995},{"g":"k","v":9007199254740997},{"g":"k","v":9007199254740999}]`), .Json, {}, context.allocator)
		v3, _ := query.document_value(&h3, d3, true); defer query.release(&h3, v3)
		v4, _ := query.document_value(&h4, d4, true); defer query.release(&h4, v4)

		r3, r4: sql.Run
		testing.expect_value(t, sql.run_init(&r3, p1, &h3, nil), sql.Run_End.Done)
		testing.expect_value(t, sql.run_init(&r4, p1, &h4, nil), sql.Run_End.Done)
		defer sql.run_destroy(&r3)
		defer sql.run_destroy(&r4)
		testing.expect_value(t, sql.run_doc(&r3, v3, is_framed_row = false, emit = nil, data = nil), sql.Run_End.Done)
		testing.expect_value(t, sql.run_doc(&r4, v4, is_framed_row = false, emit = nil, data = nil), sql.Run_End.Done)
		testing.expect_value(t, sql.run_merge_groups(&r3, &r4), sql.Run_End.Done)

		mcol2 := Collected{h = &h3, alloc = context.allocator}
		defer destroy_collected(&mcol2)
		testing.expect_value(t, sql.run_finish(&r3, collect_cb, &mcol2), sql.Run_End.Done)
		testing.expect_value(t, len(mcol2.rows), 1)
		if len(mcol2.rows) == 1 {
			testing.expect_value(t, mcol2.rows[0], `{"g":"k","median":9007199254740993}`)
		}
	}
}

@(test)
sql_union_and_union_all :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Basic UNION deduplicates and adopts branch-1 column names.
	run_sql_check(
		t,
		"SELECT a AS x FROM _ WHERE a <= 2 UNION SELECT b FROM _ WHERE b >= 2 ORDER BY x",
		`[{"a":1,"b":2},{"a":2,"b":3},{"a":3,"b":1}]`,
		{`{"x":1}`, `{"x":2}`, `{"x":3}`},
	)

	// UNION ALL preserves duplicates and streams with early LIMIT/OFFSET.
	run_sql_check(
		t,
		"SELECT a FROM _ UNION ALL SELECT a FROM _ LIMIT 3 OFFSET 1",
		`[{"a":10},{"a":20}]`,
		{`{"a":20}`, `{"a":10}`, `{"a":20}`},
	)

	// Mixed UNION and UNION ALL left-to-right semantics:
	// (A UNION B) deduplicates {1,2}, then UNION ALL C appends {1} without deduping C.
	run_sql_check(
		t,
		"SELECT 1 AS v UNION SELECT 1 AS v UNION ALL SELECT 1 AS v",
		`[]`,
		{`{"v":1}`, `{"v":1}`},
	)
	// (A UNION ALL B) UNION C deduplicates everything -> single row {1}.
	run_sql_check(
		t,
		"SELECT 1 AS v UNION ALL SELECT 1 AS v UNION SELECT 1 AS v",
		`[]`,
		{`{"v":1}`},
	)

	// Compound ORDER BY by ordinal + DESC + LIMIT.
	run_sql_check(
		t,
		"SELECT a, b FROM t1 UNION ALL SELECT c, d FROM t2 ORDER BY 1 DESC, 2 ASC LIMIT 2",
		`[]`,
		{`{"a":3,"b":"z"}`, `{"a":2,"b":"a"}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {`[{"a":1,"b":"x"},{"a":2,"b":"b"}]`, `[{"c":2,"d":"a"},{"c":3,"d":"z"}]`},
	)

	// UNION inside CTE and derived subquery.
	run_sql_check(
		t,
		"WITH both AS (SELECT a AS k FROM t1 UNION SELECT a AS k FROM t2) SELECT k FROM both ORDER BY k",
		`[]`,
		{`{"k":1}`, `{"k":2}`, `{"k":3}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {`[{"a":1},{"a":2}]`, `[{"a":2},{"a":3}]`},
	)

	// Parenthesized branches with per-branch ORDER BY / LIMIT.
	run_sql_check(
		t,
		"(SELECT a FROM _ ORDER BY a ASC LIMIT 1) UNION ALL (SELECT a FROM _ ORDER BY a DESC LIMIT 1)",
		`[{"a":3},{"a":1},{"a":2}]`,
		{`{"a":1}`, `{"a":3}`},
	)

	// Parenthesized WITH in lead UNION branch does not lose CTE or leak it.
	run_sql_check(
		t,
		"(WITH c AS (SELECT 1 AS x) SELECT x FROM c) UNION SELECT 2 ORDER BY x",
		`[]`,
		{`{"x":1}`, `{"x":2}`},
	)

	// Omitted FROM with column references in UNION reads main rows.
	run_sql_check(
		t,
		"SELECT a UNION SELECT b ORDER BY a",
		`{"a":1,"b":2}`,
		{`{"a":1}`, `{"a":2}`},
	)

	// Column count mismatch and duplicate explicit aliases fail cleanly at compile time.
	_, cerr := sql.compile("SELECT 1, 2 UNION SELECT 3")
	testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
	_, cerr2 := sql.compile("SELECT 1 AS x, 2 AS x UNION SELECT 3, 4")
	testing.expect_value(t, cerr2.kind, sql.Error_Kind.Semantic)

	// Static aux record-cap propagation: bounded UNION ALL LIMIT propagates max_records;
	// WHERE, UNION dedup, ORDER BY, or mixed bounded+unbounded reuse must stay unbounded.
	{
		p1, e1 := sql.compile("SELECT a FROM 'u1.ndjson' UNION ALL SELECT a FROM 'u2.ndjson' LIMIT 50 OFFSET 10")
		testing.expect_value(t, e1.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p1)
		n1, ok1 := query.aux_named_for(&p1.doc_plan, "u1.ndjson")
		n2, ok2 := query.aux_named_for(&p1.doc_plan, "u2.ndjson")
		testing.expect(t, ok1 && n1.has_max_records && n1.max_records == 60, "u1 cap 60")
		testing.expect(t, ok2 && n2.has_max_records && n2.max_records == 60, "u2 cap 60")
	}
	{
		p2, e2 := sql.compile("SELECT a FROM 'u1.ndjson' UNION ALL SELECT a FROM 'u1.ndjson' WHERE a > 5 LIMIT 10")
		testing.expect_value(t, e2.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p2)
		n1, ok1 := query.aux_named_for(&p2.doc_plan, "u1.ndjson")
		testing.expect(t, ok1 && !n1.has_max_records, "mixed bounded+filtered reuse must stay unbounded")
	}
	{
		p3, e3 := sql.compile("SELECT a FROM 'u1.ndjson' UNION SELECT a FROM 'u2.ndjson' LIMIT 10")
		testing.expect_value(t, e3.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p3)
		n1, ok1 := query.aux_named_for(&p3.doc_plan, "u1.ndjson")
		testing.expect(t, ok1 && !n1.has_max_records, "UNION dedup must stay unbounded")
	}
	{
		p4, e4 := sql.compile("SELECT a FROM 'u1.ndjson' LIMIT 0")
		testing.expect_value(t, e4.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p4)
		n1, ok1 := query.aux_named_for(&p4.doc_plan, "u1.ndjson")
		testing.expect(t, ok1 && n1.has_max_records && n1.max_records == 0, "LIMIT 0 caps to 0 records")
	}
	{
		// Per-branch OFFSET must add to min(outer_cap, branch_limit).
		p5, e5 := sql.compile("(SELECT a FROM 'u1.ndjson' OFFSET 100) UNION ALL (SELECT a FROM 'u2.ndjson' LIMIT 50 OFFSET 100) LIMIT 10")
		testing.expect_value(t, e5.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p5)
		n1, ok1 := query.aux_named_for(&p5.doc_plan, "u1.ndjson")
		n2, ok2 := query.aux_named_for(&p5.doc_plan, "u2.ndjson")
		testing.expect(t, ok1 && n1.has_max_records && n1.max_records == 110, "u1 branch OFFSET 100 + outer LIMIT 10 => cap 110")
		testing.expect(t, ok2 && n2.has_max_records && n2.max_records == 110, "u2 branch OFFSET 100 + min(50,10) => cap 110")
	}
	{
		// `$param` reference may alias an aux source, so disable static capping.
		p6, e6 := sql.compile("SELECT a, $u1 FROM 'u1.ndjson' LIMIT 1")
		testing.expect_value(t, e6.kind, sql.Error_Kind.None)
		defer sql.destroy_program(p6)
		n1, ok1 := query.aux_named_for(&p6.doc_plan, "u1.ndjson")
		testing.expect(t, ok1 && !n1.has_max_records, "$param reference must leave aux unbounded")
	}
}

@(test)
sql_percent_rank_and_cume_dist :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Partitioned PERCENT_RANK and CUME_DIST with ties, distinct values, and a single-row partition.
	run_sql_check(
		t,
		`SELECT g, v,
		        ROUND(PERCENT_RANK() OVER (PARTITION BY g ORDER BY v), 4) AS pr,
		        CUME_DIST() OVER (PARTITION BY g ORDER BY v) AS cd
		 FROM _ ORDER BY g, v`,
		`[
			{"g":"a","v":10},
			{"g":"a","v":10},
			{"g":"a","v":20},
			{"g":"a","v":30},
			{"g":"b","v":42},
			{"g":"c","v":1},
			{"g":"c","v":2},
			{"g":"c","v":3},
			{"g":"c","v":4},
			{"g":"c","v":5}
		]`,
		{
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
	)

	// Without ORDER BY, all rows in each partition are peers: PERCENT_RANK = 0, CUME_DIST = 1.
	run_sql_check(
		t,
		`SELECT v, PERCENT_RANK() OVER (), CUME_DIST() OVER () FROM _ ORDER BY v`,
		`[{"v":1},{"v":2},{"v":3}]`,
		{
			`{"v":1,"percent_rank":0,"cume_dist":1}`,
			`{"v":2,"percent_rank":0,"cume_dist":1}`,
			`{"v":3,"percent_rank":0,"cume_dist":1}`,
		},
	)

	// DESC order and NULL peer handling.
	run_sql_check(
		t,
		`SELECT v,
		        ROUND(PERCENT_RANK() OVER (ORDER BY v DESC NULLS LAST), 4) AS pr,
		        CUME_DIST() OVER (ORDER BY v DESC NULLS LAST) AS cd
		 FROM _ ORDER BY v DESC NULLS LAST`,
		`[{"v":30},{"v":10},{"v":null},{"v":null}]`,
		{
			`{"v":30,"pr":0,"cd":0.25}`,
			`{"v":10,"pr":0.3333,"cd":0.5}`,
			`{"v":null,"pr":0.6667,"cd":1}`,
			`{"v":null,"pr":0.6667,"cd":1}`,
		},
	)

	// Exact unrounded float values (e.g. 0.25, 0.5, 0.75).
	run_sql_check(
		t,
		`SELECT v, PERCENT_RANK() OVER (ORDER BY v) AS pr, CUME_DIST() OVER (ORDER BY v) AS cd
		 FROM _ ORDER BY v`,
		`[{"v":1},{"v":2},{"v":3},{"v":4},{"v":5}]`,
		{
			`{"v":1,"pr":0,"cd":0.2}`,
			`{"v":2,"pr":0.25,"cd":0.4}`,
			`{"v":3,"pr":0.5,"cd":0.6}`,
			`{"v":4,"pr":0.75,"cd":0.8}`,
			`{"v":5,"pr":1,"cd":1}`,
		},
	)
}

@(test)
sql_intersect_and_except :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// INTERSECT (default DISTINCT) and INTERSECT DISTINCT: deduplicates and adopts lead column names.
	run_sql_check(
		t,
		`SELECT a AS x FROM t1 INTERSECT SELECT b FROM t2 ORDER BY x`,
		`[]`,
		{`{"x":2}`, `{"x":3}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":1},{"a":2},{"a":2},{"a":2},{"a":3}]`,
			`[{"b":2},{"b":2},{"b":3},{"b":4}]`,
		},
	)
	run_sql_check(
		t,
		`SELECT a AS x FROM t1 INTERSECT DISTINCT SELECT b FROM t2 ORDER BY x`,
		`[]`,
		{`{"x":2}`, `{"x":3}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":1},{"a":2},{"a":2},{"a":3}]`,
			`[{"b":2},{"b":2},{"b":3},{"b":4}]`,
		},
	)

	// INTERSECT ALL: multiset intersection min(count_left, count_right).
	run_sql_check(
		t,
		`SELECT a AS x FROM t1 INTERSECT ALL SELECT b FROM t2 ORDER BY x`,
		`[]`,
		{`{"x":2}`, `{"x":2}`, `{"x":3}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":1},{"a":2},{"a":2},{"a":2},{"a":3}]`,
			`[{"b":2},{"b":2},{"b":3},{"b":3},{"b":4}]`,
		},
	)

	// EXCEPT (default DISTINCT) and EXCEPT DISTINCT.
	run_sql_check(
		t,
		`SELECT a AS x FROM t1 EXCEPT SELECT b FROM t2 ORDER BY x`,
		`[]`,
		{`{"x":1}`, `{"x":4}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":1},{"a":1},{"a":2},{"a":2},{"a":4}]`,
			`[{"b":2},{"b":3}]`,
		},
	)
	run_sql_check(
		t,
		`SELECT a AS x FROM t1 EXCEPT DISTINCT SELECT b FROM t2 ORDER BY x`,
		`[]`,
		{`{"x":1}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":1},{"a":1},{"a":2}]`,
			`[{"b":2},{"b":3}]`,
		},
	)

	// EXCEPT ALL: multiset difference max(0, count_left - count_right).
	run_sql_check(
		t,
		`SELECT a AS x FROM t1 EXCEPT ALL SELECT b FROM t2 ORDER BY x`,
		`[]`,
		{`{"x":1}`, `{"x":1}`, `{"x":2}`, `{"x":4}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":1},{"a":1},{"a":2},{"a":2},{"a":2},{"a":3},{"a":4}]`,
			`[{"b":2},{"b":2},{"b":3},{"b":3},{"b":5}]`,
		},
	)

	// Standard SQL precedence: INTERSECT binds tighter than UNION and EXCEPT.
	// A UNION B INTERSECT C == A UNION (B INTERSECT C) = {1} UNION ({2,3} INTERSECT {3,4}) = {1, 3}.
	run_sql_check(
		t,
		`SELECT v FROM a UNION SELECT v FROM b INTERSECT SELECT v FROM c ORDER BY v`,
		`[]`,
		{`{"v":1}`, `{"v":3}`},
		aux_names = {"a", "b", "c"},
		aux_jsons = {`[{"v":1}]`, `[{"v":2},{"v":3}]`, `[{"v":3},{"v":4}]`},
	)
	// Parentheses override precedence: (A UNION B) INTERSECT C = {1,2,3} INTERSECT {3,4} = {3}.
	run_sql_check(
		t,
		`(SELECT v FROM a UNION SELECT v FROM b) INTERSECT SELECT v FROM c ORDER BY v`,
		`[]`,
		{`{"v":3}`},
		aux_names = {"a", "b", "c"},
		aux_jsons = {`[{"v":1}]`, `[{"v":2},{"v":3}]`, `[{"v":3},{"v":4}]`},
	)
	// A EXCEPT B INTERSECT C == A EXCEPT (B INTERSECT C) = {1,2} EXCEPT ({1,2} INTERSECT {2,3}) = {1}.
	run_sql_check(
		t,
		`SELECT v FROM a EXCEPT SELECT v FROM b INTERSECT SELECT v FROM c ORDER BY v`,
		`[]`,
		{`{"v":1}`},
		aux_names = {"a", "b", "c"},
		aux_jsons = {`[{"v":1},{"v":2}]`, `[{"v":1},{"v":2}]`, `[{"v":2},{"v":3}]`},
	)
	// Parentheses override: (A EXCEPT B) INTERSECT C = {} INTERSECT {2,3} = {}.
	run_sql_check(
		t,
		`(SELECT v FROM a EXCEPT SELECT v FROM b) INTERSECT SELECT v FROM c ORDER BY v`,
		`[]`,
		{},
		aux_names = {"a", "b", "c"},
		aux_jsons = {`[{"v":1},{"v":2}]`, `[{"v":1},{"v":2}]`, `[{"v":2},{"v":3}]`},
	)
	// Left-associativity of UNION and EXCEPT at the same precedence level:
	// (A EXCEPT B) UNION C = ({1,2} EXCEPT {2}) UNION {2} = {1, 2}.
	run_sql_check(
		t,
		`SELECT v FROM a EXCEPT SELECT v FROM b UNION SELECT v FROM c ORDER BY v`,
		`[]`,
		{`{"v":1}`, `{"v":2}`},
		aux_names = {"a", "b", "c"},
		aux_jsons = {`[{"v":1},{"v":2}]`, `[{"v":2}]`, `[{"v":2}]`},
	)
	// (A UNION B) EXCEPT C = ({1} UNION {2}) EXCEPT {1} = {2}.
	run_sql_check(
		t,
		`SELECT v FROM a UNION SELECT v FROM b EXCEPT SELECT v FROM c ORDER BY v`,
		`[]`,
		{`{"v":2}`},
		aux_names = {"a", "b", "c"},
		aux_jsons = {`[{"v":1}]`, `[{"v":2}]`, `[{"v":1}]`},
	)
	// Chained INTERSECT and EXCEPT: ((A INTERSECT B) INTERSECT C) and ((A EXCEPT B) EXCEPT C).
	run_sql_check(
		t,
		`SELECT v FROM a INTERSECT SELECT v FROM b INTERSECT SELECT v FROM c ORDER BY v`,
		`[]`,
		{`{"v":2}`},
		aux_names = {"a", "b", "c"},
		aux_jsons = {`[{"v":1},{"v":2},{"v":3}]`, `[{"v":2},{"v":3},{"v":4}]`, `[{"v":0},{"v":2}]`},
	)
	run_sql_check(
		t,
		`SELECT v FROM a EXCEPT SELECT v FROM b EXCEPT SELECT v FROM c ORDER BY v`,
		`[]`,
		{`{"v":3}`},
		aux_names = {"a", "b", "c"},
		aux_jsons = {`[{"v":1},{"v":2},{"v":3}]`, `[{"v":1}]`, `[{"v":2}]`},
	)

	// Compound ORDER BY + LIMIT + OFFSET on INTERSECT / EXCEPT, plus unordered LIMIT / OFFSET and LIMIT 0.
	run_sql_check(
		t,
		`SELECT a FROM t1 INTERSECT SELECT b FROM t2 ORDER BY a DESC LIMIT 2 OFFSET 1`,
		`[]`,
		{`{"a":3}`, `{"a":2}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {`[{"a":1},{"a":2},{"a":3},{"a":4}]`, `[{"b":2},{"b":3},{"b":4},{"b":5}]`},
	)
	run_sql_check(
		t,
		`SELECT a FROM t1 EXCEPT SELECT b FROM t2 LIMIT 1 OFFSET 1`,
		`[]`,
		{`{"a":3}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {`[{"a":1},{"a":2},{"a":3},{"a":4}]`, `[{"b":2}]`},
	)
	run_sql_check(
		t,
		`SELECT a FROM t1 INTERSECT SELECT b FROM t2 LIMIT 0`,
		`[]`,
		{},
		aux_names = {"t1", "t2"},
		aux_jsons = {`[{"a":1},{"a":2}]`, `[{"b":1},{"b":2}]`},
	)

	// Parenthesized branch ORDER BY/LIMIT applies before outer INTERSECT.
	run_sql_check(
		t,
		`(SELECT v FROM a UNION SELECT v FROM b ORDER BY v ASC LIMIT 2) INTERSECT SELECT v FROM c ORDER BY v`,
		`[]`,
		{`{"v":2}`},
		aux_names = {"a", "b", "c"},
		aux_jsons = {`[{"v":1},{"v":3}]`, `[{"v":2},{"v":4}]`, `[{"v":2},{"v":3}]`},
	)

	// NULL equality in set operations (NULL == NULL, missing field == NULL under permissive, multi-column NULLs).
	run_sql_check(
		t,
		`SELECT a, b FROM t1 INTERSECT SELECT c, d FROM t2 ORDER BY a NULLS FIRST, b NULLS FIRST`,
		`[]`,
		{`{"a":null,"b":1}`, `{"a":1,"b":null}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":null,"b":1},{"a":null,"b":1},{"a":1,"b":null},{"a":2,"b":3}]`,
			`[{"c":null,"d":1},{"c":1},{"c":9,"d":9}]`,
		},
		permissive = true,
	)
	run_sql_check(
		t,
		`SELECT a FROM t1 INTERSECT ALL SELECT b FROM t2 ORDER BY a NULLS FIRST`,
		`[]`,
		{`{"a":null}`, `{"a":null}`, `{"a":1}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":null},{"a":null},{"a":null},{"a":1}]`,
			`[{"b":null},{},{"b":1},{"b":1}]`,
		},
		permissive = true,
	)
	run_sql_check(
		t,
		`SELECT a FROM t1 EXCEPT SELECT b FROM t2 ORDER BY a NULLS FIRST`,
		`[]`,
		{`{"a":2}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":null},{"a":null},{"a":1},{"a":2}]`,
			`[{"b":null},{"b":1}]`,
		},
	)
	run_sql_check(
		t,
		`SELECT a FROM t1 EXCEPT ALL SELECT b FROM t2 ORDER BY a NULLS FIRST`,
		`[]`,
		{`{"a":null}`, `{"a":2}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":null},{"a":null},{"a":1},{"a":2}]`,
			`[{"b":null},{"b":1},{"b":1}]`,
		},
	)

	// SELECT * remaps differing column names positionally across INTERSECT/EXCEPT.
	run_sql_check(
		t,
		`SELECT * FROM t1 INTERSECT SELECT * FROM t2 ORDER BY a`,
		`[]`,
		{`{"a":2,"b":"y"}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {
			`[{"a":1,"b":"x"},{"a":2,"b":"y"}]`,
			`[{"p":2,"q":"y"},{"p":3,"q":"z"}]`,
		},
	)

	// Inside CTE and derived subquery.
	run_sql_check(
		t,
		`WITH common AS (SELECT v FROM t1 INTERSECT SELECT v FROM t2)
		 SELECT v FROM common EXCEPT SELECT 2 ORDER BY v`,
		`[]`,
		{`{"v":3}`},
		aux_names = {"t1", "t2"},
		aux_jsons = {`[{"v":1},{"v":2},{"v":3}]`, `[{"v":2},{"v":3},{"v":4}]`},
	)

	// Compile-time column count mismatch for INTERSECT and EXCEPT.
	for bad in ([?]string{
		`SELECT 1, 2 INTERSECT SELECT 3`,
		`SELECT 1, 2 EXCEPT SELECT 3`,
		`SELECT 1 UNION SELECT 2 INTERSECT SELECT 3, 4`,
		`SELECT 1, 2 UNION SELECT 3 INTERSECT SELECT 4`,
		`WITH RECURSIVE r(n) AS (SELECT 1 INTERSECT SELECT n FROM r) SELECT * FROM r`,
		`WITH RECURSIVE r(n) AS (SELECT 1 EXCEPT SELECT n FROM r) SELECT * FROM r`,
	}) {
		p, cerr := sql.compile(bad)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
	}

	// Runtime column count mismatch with SELECT * fails cleanly.
	{
		prog, cerr := sql.compile(`SELECT * FROM t1 INTERSECT SELECT * FROM t2`, {aux_names = {"t1", "t2"}})
		defer sql.destroy_compile_error(&cerr)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		d1, _ := json.build(transmute([]u8)string(`[{"a":1,"b":2}]`), .Json, {}, context.allocator)
		d2, _ := json.build(transmute([]u8)string(`[{"x":1}]`), .Json, {}, context.allocator)
		v1, _ := query.document_value(&h, d1, true)
		v2, _ := query.document_value(&h, d2, true)
		defer query.release(&h, v1)
		defer query.release(&h, v2)
		aux := []sql.Aux_Table{{name = "t1", value = v1}, {name = "t2", value = v2}}

		col := Collected{h = &h, alloc = context.allocator}
		defer destroy_collected(&col)
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, prog, &h, aux), sql.Run_End.Done)
		defer sql.run_destroy(&run)
		testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), sql.Run_End.Failed)
	}

	// Static aux record-cap propagation must remain unbounded for INTERSECT / EXCEPT.
	for q in ([?]string{
		`SELECT a FROM 'u1.ndjson' INTERSECT SELECT a FROM 'u2.ndjson' LIMIT 10`,
		`SELECT a FROM 'u1.ndjson' EXCEPT SELECT a FROM 'u2.ndjson' LIMIT 10`,
	}) {
		p, e := sql.compile(q)
		testing.expect_value(t, e.kind, sql.Error_Kind.None)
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
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, p == nil, c.sql)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.Semantic)
		testing.expect(t, cerr.message_owned, c.sql)
		testing.expect_value(t, cerr.message, c.want_msg)
	}

	// Substring check: unknown-function errors retain "unknown SQL function".
	{
		p, cerr := sql.compile(`SELECT NO_SUCH_FN(x) FROM _`)
		defer sql.destroy_compile_error(&cerr)
		defer sql.destroy_program(p)
		testing.expect(t, strings.contains(cerr.message, "unknown SQL function"))
		testing.expect(t, strings.contains(cerr.message, "NO_SUCH_FN"))
	}
}
