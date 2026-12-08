package sql_tests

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
	loc := #caller_location,
) {
	prog, cerr := sql.compile(src_sql, {aux_names = aux_names})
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
