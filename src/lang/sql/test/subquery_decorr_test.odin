package sql_tests

import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lang/sql"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
eval_sql_with_tracking :: proc(
	t: ^testing.T,
	query_str: string,
	doc_str: string,
	want: []string,
	aux_names: []string = nil,
	aux_jsons: []string = nil,
	budget := tape.Budget{},
	want_end := query.Run_End.Done,
	want_err_msg := "",
	want_saw_str_num: Maybe(bool) = nil,
	loc := #caller_location,
) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expect_value(t, len(track.allocation_map), 0, loc = loc)
		testing.expect_value(t, len(track.bad_free_array), 0, loc = loc)
		mem.tracking_allocator_destroy(&track)
	}
	talloc := mem.tracking_allocator(&track)

	copts := sql.Compile_Options{aux_names = aux_names}
	prog, cerr := sql.compile(query_str, copts, talloc)
	defer query.destroy_compile_error(&cerr)
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None, loc = loc)
	if cerr.kind != .None {
		return
	}
	defer sql.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, talloc, budget.memory, int(budget.depth))
	defer {
		if want_end != .Done {
			query.clear_error(&h)
		}
		testing.expect_value(t, query.heap_live(&h), u64(0), loc = loc)
		query.heap_destroy(&h)
	}

	aux_tables := make([]sql.Aux_Table, len(aux_names), talloc)
	defer {
		for at in aux_tables {
			if at.name != "" { query.release(&h, at.value) }
		}
		delete(aux_tables, talloc)
	}
	for aname, i in aux_names {
		adoc, aerr := json.build(transmute([]u8)aux_jsons[i], .Json, {}, talloc)
		testing.expect(t, aerr == nil, loc = loc)
		if aerr != nil { return }
		aval, ast := query.document_value(&h, adoc, true)
		testing.expect_value(t, ast, query.Status.Ok, loc = loc)
		aux_tables[i] = {name = aname, value = aval}
	}

	root_doc, derr := json.build(transmute([]u8)doc_str, .Json, {}, talloc)
	testing.expect(t, derr == nil, loc = loc)
	if derr != nil { return }
	root, rst := query.document_value(&h, root_doc, true)
	testing.expect_value(t, rst, query.Status.Ok, loc = loc)
	defer query.release(&h, root)

	col := Collected{h = &h, rows = make([dynamic]string, talloc), alloc = talloc}
	defer destroy_collected(&col)

	run: sql.Run
	opts := sql.Eval_Options{budget = budget}
	end := sql.run_init(&run, prog, &h, aux_tables, opts)
	defer sql.run_destroy(&run)
	if end == .Done {
		end = sql.run_doc(&run, root, is_framed_row = false, emit = collect_cb, data = &col)
		if end == .Done || (end == .Stopped && run.limit_reached) {
			end = sql.run_finish(&run, collect_cb, &col)
		}
	}
	testing.expectf(t, end == want_end, "unexpected end %v (want %v, err=%q)", end, want_end, sql.run_error_message(&run), loc = loc)
	if want_err_msg != "" {
		testing.expect_value(t, sql.run_error_message(&run), want_err_msg, loc = loc)
	}
	if saw_want, has_saw := want_saw_str_num.?; has_saw {
		testing.expect_value(t, sql.run_saw_str_num_cmp(&run), saw_want, loc = loc)
	}
	if want_end != .Done {
		return
	}
	testing.expect_value(t, len(col.rows), len(want), loc = loc)
	for i in 0 ..< min(len(col.rows), len(want)) {
		testing.expect_value(t, col.rows[i], want[i], loc = loc)
	}
}

@(test)
sql_uncorrelated_subquery_caching :: proc(t: ^testing.T) {
	testkit.deadline(t)

	outer_doc := `[{"id":1,"x":10},{"id":2,"x":20},{"id":3,"x":null},{"id":4,"x":"10"}]`
	vals_doc := `[{"v":10},{"v":30},{"v":null}]`

	// Uncorrelated IN / NOT IN with NULLs, str/num comparison tracking, scalar, and EXISTS.
	eval_sql_with_tracking(
		t,
		`SELECT o.id, o.x IN (SELECT v FROM vals) AS in_v, o.x NOT IN (SELECT v FROM vals) AS not_in_v, (SELECT COUNT(*) FROM vals) AS n, EXISTS (SELECT 1 FROM vals WHERE v = 30) AS has_30 FROM _ o ORDER BY o.id`,
		outer_doc,
		{
			`{"id":1,"in_v":true,"not_in_v":false,"n":3,"has_30":true}`,
			`{"id":2,"in_v":null,"not_in_v":null,"n":3,"has_30":true}`,
			`{"id":3,"in_v":null,"not_in_v":null,"n":3,"has_30":true}`,
			`{"id":4,"in_v":null,"not_in_v":null,"n":3,"has_30":true}`,
		},
		aux_names = {"vals"},
		aux_jsons = {vals_doc},
		want_saw_str_num = true,
	)

	// Uncorrelated IN with empty inner set returns false / true even when lhs IS NULL.
	eval_sql_with_tracking(
		t,
		`SELECT o.id, o.x IN (SELECT v FROM vals WHERE v > 999) AS in_e, o.x NOT IN (SELECT v FROM vals WHERE v > 999) AS not_in_e FROM _ o ORDER BY o.id`,
		outer_doc,
		{
			`{"id":1,"in_e":false,"not_in_e":true}`,
			`{"id":2,"in_e":false,"not_in_e":true}`,
			`{"id":3,"in_e":false,"not_in_e":true}`,
			`{"id":4,"in_e":false,"not_in_e":true}`,
		},
		aux_names = {"vals"},
		aux_jsons = {vals_doc},
	)

	// Uncorrelated IN str_num flag when row 0 matches number (no str/num) and row 1 is string.
	eval_sql_with_tracking(
		t,
		`SELECT id, v IN (SELECT n FROM nums) AS hit FROM _ ORDER BY id`,
		`[{"id":1,"v":1},{"id":2,"v":"1"}]`,
		{`{"id":1,"hit":true}`, `{"id":2,"hit":false}`},
		aux_names = {"nums"},
		aux_jsons = {`[{"n":1},{"n":2}]`},
		want_saw_str_num = true,
	)

	// Uncorrelated scalar returning >1 row error & empty inner returning NULL.
	eval_sql_with_tracking(
		t,
		`SELECT (SELECT v FROM vals) AS s FROM _`,
		`[{"id":1}]`,
		nil,
		aux_names = {"vals"},
		aux_jsons = {`[{"v":1},{"v":2}]`},
		want_end = .Failed,
		want_err_msg = "scalar subquery returned more than one row",
	)
	eval_sql_with_tracking(
		t,
		`SELECT id, (SELECT v FROM vals WHERE v > 999) AS s FROM _ ORDER BY id`,
		`[{"id":1},{"id":2}]`,
		{`{"id":1,"s":null}`, `{"id":2,"s":null}`},
		aux_names = {"vals"},
		aux_jsons = {vals_doc},
	)

	// Speculative unqualified column actually resolving against outer row must fall back cleanly.
	eval_sql_with_tracking(
		t,
		`SELECT o.id FROM _ o WHERE EXISTS (SELECT 1 FROM vals WHERE v = 10 AND ocol = o.id) ORDER BY o.id`,
		`[{"id":1,"ocol":1},{"id":2,"ocol":99}]`,
		{`{"id":1}`},
		aux_names = {"vals"},
		aux_jsons = {`[{"v":10}]`},
	)

	// Inner NULL row must NOT mask outer-scope unqualified column resolution in EXISTS or IN.
	eval_sql_with_tracking(
		t,
		`SELECT o.id, o.x IN (SELECT ocol FROM vals) AS hit FROM _ o WHERE EXISTS (SELECT 1 FROM vals WHERE ocol = 2) ORDER BY o.id`,
		`[{"id":1,"x":2,"ocol":1},{"id":2,"x":2,"ocol":2},{"id":3,"x":99,"ocol":2}]`,
		{`{"id":2,"hit":true}`, `{"id":3,"hit":false}`},
		aux_names = {"vals"},
		aux_jsons = {`[null]`},
	)
}

@(test)
sql_recursive_cte_and_nested_scopes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Subquery inside recursive CTE reading the recursive delta must NOT be cached across iterations,
	// while post-CTE query reading the finalized recursive CTE remains exact.
	eval_sql_with_tracking(
		t,
		`WITH RECURSIVE r(n) AS (
			SELECT 1
			UNION ALL
			SELECT n + 1 FROM r WHERE n < 4 AND NOT EXISTS (SELECT 1 FROM r r2 WHERE r2.n = 99)
		)
		SELECT o.id, o.id IN (SELECT n FROM r) AS in_r FROM _ o ORDER BY o.id`,
		`[{"id":1},{"id":4},{"id":5}]`,
		{`{"id":1,"in_r":true}`, `{"id":4,"in_r":true}`, `{"id":5,"in_r":false}`},
	)

	// Recursive CTE whose recursive branch runs a subquery checking the current delta `r`.
	eval_sql_with_tracking(
		t,
		`WITH RECURSIVE r(n) AS (
			SELECT 1
			UNION ALL
			SELECT n + 1 FROM r WHERE (SELECT MAX(n) FROM r) < 4
		)
		SELECT n FROM r ORDER BY n`,
		`[{"x":1}]`,
		{`{"n":1}`, `{"n":2}`, `{"n":3}`, `{"n":4}`},
	)

	// Correlated outer subquery containing a local CTE (must work cleanly across all outer rows).
	eval_sql_with_tracking(
		t,
		`SELECT u.id, EXISTS (
			WITH matched AS (SELECT o.uid FROM orders o)
			SELECT 1 FROM matched WHERE matched.uid = u.id AND matched.uid > 1
		) AS ok FROM _ u ORDER BY u.id`,
		`[{"id":1},{"id":2},{"id":3}]`,
		{`{"id":1,"ok":false}`, `{"id":2,"ok":true}`, `{"id":3,"ok":false}`},
		aux_names = {"orders"},
		aux_jsons = {`[{"uid":1},{"uid":2}]`},
	)

	// Uncorrelated subquery nested inside a correlated subquery.
	eval_sql_with_tracking(
		t,
		`SELECT a.id FROM _ a WHERE EXISTS (
			SELECT 1 FROM b WHERE b.aid = a.id AND b.tag IN (SELECT c.tag FROM c WHERE c.active = true)
		) ORDER BY a.id`,
		`[{"id":1},{"id":2},{"id":3}]`,
		{`{"id":1}`, `{"id":3}`},
		aux_names = {"b", "c"},
		aux_jsons = {
			`[{"aid":1,"tag":"x"},{"aid":2,"tag":"y"},{"aid":3,"tag":"x"}]`,
			`[{"tag":"x","active":true},{"tag":"y","active":false}]`,
		},
	)

	// Top-level non-recursive CTE whose correlated subquery defines a local CTE at cte_idx 0
	// must not alias top-level CTE slots or mis-cache nested references to the local CTE.
	eval_sql_with_tracking(
		t,
		`WITH outer_c AS (
			SELECT u.id FROM _ u WHERE EXISTS (
				WITH local_c AS (SELECT o.uid FROM orders o WHERE o.uid > 1)
				SELECT 1 FROM orders o2 WHERE o2.uid = u.id AND EXISTS (SELECT 1 FROM local_c lc WHERE lc.uid = o2.uid)
			)
		), outer_d AS (
			SELECT 99 AS id
		)
		SELECT id FROM outer_c ORDER BY id`,
		`[{"id":1},{"id":2},{"id":3}]`,
		{`{"id":2}`},
		aux_names = {"orders"},
		aux_jsons = {`[{"uid":1},{"uid":2}]`},
	)
}

@(test)
sql_decorrelated_kleene_null_and_agg :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Correlated lhs [NOT] IN (...) strict Kleene 3-valued NULL semantics:
	// - empty inner group (u.id=4 or u.id=null) -> false for IN, true for NOT IN, EVEN WHEN lhs IS NULL!
	// - non-empty group with lhs IS NULL (u.id=1, lhs=null) -> NULL!
	// - non-empty group with no match + inner NULL (u.id=2, lhs=99) -> NULL!
	// - non-empty group with match + inner NULL (u.id=2, lhs=10) -> true for IN, false for NOT IN!
	// - non-empty group with no match + no inner NULL (u.id=3, lhs=99) -> false for IN, true for NOT IN!
	outer_in := `[
		{"row":1,"id":1,"lhs":null},
		{"row":2,"id":2,"lhs":99},
		{"row":3,"id":2,"lhs":10},
		{"row":4,"id":3,"lhs":99},
		{"row":5,"id":4,"lhs":null},
		{"row":6,"id":null,"lhs":null}
	]`
	inner_in := `[
		{"uid":1,"v":10},
		{"uid":2,"v":10},
		{"uid":2,"v":null},
		{"uid":3,"v":20},
		{"uid":null,"v":99}
	]`
	eval_sql_with_tracking(
		t,
		`SELECT u.row, u.lhs IN (SELECT i.v FROM inner_t i WHERE i.uid = u.id) AS in_res, u.lhs NOT IN (SELECT i.v FROM inner_t i WHERE i.uid = u.id) AS not_in_res FROM _ u ORDER BY u.row`,
		outer_in,
		{
			`{"row":1,"in_res":null,"not_in_res":null}`,
			`{"row":2,"in_res":null,"not_in_res":null}`,
			`{"row":3,"in_res":true,"not_in_res":false}`,
			`{"row":4,"in_res":false,"not_in_res":true}`,
			`{"row":5,"in_res":false,"not_in_res":true}`,
			`{"row":6,"in_res":false,"not_in_res":true}`,
		},
		aux_names = {"inner_t"},
		aux_jsons = {inner_in},
	)

	// Correlated aggregate scalar with COUNT(*)=0, SUM/AVG/MIN/MAX=NULL, HAVING, and HAVING COUNT(*)=0.
	users_doc := `[{"id":1,"grp":"a"},{"id":2,"grp":"b"},{"id":3,"grp":"c"},{"id":null,"grp":"d"}]`
	orders_doc := `[
		{"uid":1,"grp":"a","amt":10,"ok":true},
		{"uid":1,"grp":"a","amt":20,"ok":true},
		{"uid":2,"grp":"b","amt":5,"ok":false},
		{"uid":3,"grp":"c","amt":null,"ok":true},
		{"uid":null,"grp":"d","amt":99,"ok":true}
	]`
	eval_sql_with_tracking(
		t,
		`SELECT u.id,
			(SELECT COUNT(*) FROM orders o WHERE o.uid = u.id AND o.ok = true) AS cnt,
			(SELECT COUNT(o.amt) FROM orders o WHERE o.uid = u.id AND o.ok = true) AS cnt_amt,
			(SELECT SUM(o.amt) FROM orders o WHERE o.uid = u.id AND o.ok = true) AS tot,
			(SELECT AVG(o.amt) FROM orders o WHERE o.uid = u.id AND o.ok = true) AS avg_amt,
			(SELECT MIN(o.amt) FROM orders o WHERE o.uid = u.id AND o.ok = true) AS min_amt,
			(SELECT MAX(o.amt) FROM orders o WHERE o.uid = u.id AND o.ok = true) AS max_amt,
			(SELECT SUM(o.amt) FROM orders o WHERE o.uid = u.id HAVING COUNT(*) > 1) AS hav_gt1,
			(SELECT COUNT(*) FROM orders o WHERE o.uid = u.id HAVING COUNT(*) = 0) AS hav_eq0
		FROM _ u ORDER BY u.id NULLS LAST`,
		users_doc,
		{
			`{"id":1,"cnt":2,"cnt_amt":2,"tot":30,"avg_amt":15,"min_amt":10,"max_amt":20,"hav_gt1":30,"hav_eq0":null}`,
			`{"id":2,"cnt":0,"cnt_amt":0,"tot":null,"avg_amt":null,"min_amt":null,"max_amt":null,"hav_gt1":null,"hav_eq0":null}`,
			`{"id":3,"cnt":1,"cnt_amt":0,"tot":null,"avg_amt":null,"min_amt":null,"max_amt":null,"hav_gt1":null,"hav_eq0":null}`,
			`{"id":null,"cnt":0,"cnt_amt":0,"tot":null,"avg_amt":null,"min_amt":null,"max_amt":null,"hav_gt1":null,"hav_eq0":0}`,
		},
		aux_names = {"orders"},
		aux_jsons = {orders_doc},
	)

	// Multi-column correlation + residual WHERE filter + expression on outer key.
	eval_sql_with_tracking(
		t,
		`SELECT u.id, (SELECT SUM(o.amt) FROM orders o WHERE o.uid = u.id AND o.grp = u.grp AND o.ok = true) AS s FROM _ u ORDER BY u.id NULLS LAST`,
		users_doc,
		{`{"id":1,"s":30}`, `{"id":2,"s":null}`, `{"id":3,"s":null}`, `{"id":null,"s":null}`},
		aux_names = {"orders"},
		aux_jsons = {orders_doc},
	)
}

@(test)
sql_decorrelated_scalar_errors_distinct_and_empty :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Scalar subquery >1 row raises error only when a matching outer row probes that key.
	eval_sql_with_tracking(
		t,
		`SELECT u.id, (SELECT o.amt FROM orders o WHERE o.uid = u.id) AS amt FROM _ u ORDER BY u.id`,
		`[{"id":1},{"id":2}]`,
		nil,
		aux_names = {"orders"},
		aux_jsons = {`[{"uid":1,"amt":10},{"uid":2,"amt":20},{"uid":2,"amt":30}]`},
		want_end = .Failed,
		want_err_msg = "scalar subquery returned more than one row",
	)
	eval_sql_with_tracking(
		t,
		`SELECT u.id, (SELECT o.amt FROM orders o WHERE o.uid = u.id) AS amt FROM _ u ORDER BY u.id`,
		`[{"id":1},{"id":3}]`,
		{`{"id":1,"amt":10}`, `{"id":3,"amt":null}`},
		aux_names = {"orders"},
		aux_jsons = {`[{"uid":1,"amt":10},{"uid":2,"amt":20},{"uid":2,"amt":30}]`},
	)

	// SELECT DISTINCT inside correlated scalar collapses identical values per key.
	eval_sql_with_tracking(
		t,
		`SELECT u.id, (SELECT DISTINCT o.tag FROM orders o WHERE o.uid = u.id) AS tag FROM _ u ORDER BY u.id`,
		`[{"id":1},{"id":2}]`,
		{`{"id":1,"tag":"vip"}`, `{"id":2,"tag":null}`},
		aux_names = {"orders"},
		aux_jsons = {`[{"uid":1,"tag":"vip"},{"uid":1,"tag":"vip"}]`},
	)

	// Empty outer and empty inner tables.
	eval_sql_with_tracking(t, `SELECT u.id FROM _ u WHERE EXISTS (SELECT 1 FROM orders o WHERE o.uid = u.id)`, `[]`, {}, aux_names = {"orders"}, aux_jsons = {`[{"uid":1}]`})
	eval_sql_with_tracking(
		t,
		`SELECT u.id, (SELECT COUNT(*) FROM orders o WHERE o.uid = u.id) AS c, u.id IN (SELECT o.uid FROM orders o WHERE o.uid = u.id) AS f, u.id NOT IN (SELECT o.uid FROM orders o WHERE o.uid = u.id) AS nf FROM _ u ORDER BY u.id`,
		`[{"id":1}]`,
		{`{"id":1,"c":0,"f":false,"nf":true}`},
		aux_names = {"orders"},
		aux_jsons = {`[]`},
	)

	// Correlated str/num comparison flag (single-key and multi-key EXISTS).
	eval_sql_with_tracking(
		t,
		`SELECT u.id FROM _ u WHERE EXISTS (SELECT 1 FROM orders o WHERE o.uid = u.id)`,
		`[{"id":"1"}]`,
		{},
		aux_names = {"orders"},
		aux_jsons = {`[{"uid":1}]`},
		want_saw_str_num = true,
	)
	eval_sql_with_tracking(
		t,
		`SELECT u.id FROM _ u WHERE EXISTS (SELECT 1 FROM orders o WHERE o.uid = u.id AND o.tag = u.tag) ORDER BY u.id`,
		`[{"id":1,"tag":"ok"}]`,
		{`{"id":1}`},
		aux_names = {"orders"},
		aux_jsons = {`[{"uid":1,"tag":99},{"uid":1,"tag":"ok"}]`},
		want_saw_str_num = true,
	)

	// Non-decorrelatable fallback (OR with outer ref, LIMIT inside correlated subquery).
	eval_sql_with_tracking(
		t,
		`SELECT u.id, (SELECT COUNT(*) FROM orders o WHERE o.uid = u.id OR (o.uid IS NULL AND u.id IS NULL)) AS c FROM _ u ORDER BY u.id NULLS LAST`,
		`[{"id":1},{"id":null}]`,
		{`{"id":1,"c":1}`, `{"id":null,"c":1}`},
		aux_names = {"orders"},
		aux_jsons = {`[{"uid":1},{"uid":null}]`},
	)
}

@(test)
sql_decorrelation_linear_scaling_and_skewed_in :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1500 outer x 1500 inner rows with a tight step budget (200k steps << 2.25M naive pairs).
	n :: 1500
	outer_sb := strings.builder_make(context.allocator)
	inner_sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&outer_sb)
	defer strings.builder_destroy(&inner_sb)

	strings.write_byte(&outer_sb, '[')
	strings.write_byte(&inner_sb, '[')
	for i in 0 ..< n {
		if i > 0 {
			strings.write_byte(&outer_sb, ',')
			strings.write_byte(&inner_sb, ',')
		}
		strings.write_string(&outer_sb, `{"id":`)
		strings.write_int(&outer_sb, i)
		strings.write_string(&outer_sb, `,"v":`)
		strings.write_int(&outer_sb, i * 2)
		strings.write_byte(&outer_sb, '}')
		// Put >32 rows on multiple keys (0..9) to exercise multiple `big_groups` entries without resealing.
		k := i % 10 if i < 400 else i
		strings.write_string(&inner_sb, `{"uid":`)
		strings.write_int(&inner_sb, k)
		strings.write_string(&inner_sb, `,"v":`)
		strings.write_int(&inner_sb, i * 2)
		strings.write_byte(&inner_sb, '}')
	}
	strings.write_byte(&outer_sb, ']')
	strings.write_byte(&inner_sb, ']')

	eval_sql_with_tracking(
		t,
		`SELECT u.id,
			EXISTS (SELECT 1 FROM items i WHERE i.uid = u.id) AS ex,
			u.v IN (SELECT i.v FROM items i WHERE i.uid = u.id) AS hit,
			(u.v + 1) IN (SELECT i.v FROM items i WHERE i.uid = u.id) AS miss,
			(SELECT COUNT(*) FROM items i WHERE i.uid = u.id) AS cnt
		FROM _ u WHERE u.id IN (0, 5, 10, 500) ORDER BY u.id`,
		strings.to_string(outer_sb),
		{
			`{"id":0,"ex":true,"hit":true,"miss":false,"cnt":40}`,
			`{"id":5,"ex":true,"hit":true,"miss":false,"cnt":40}`,
			`{"id":10,"ex":false,"hit":false,"miss":false,"cnt":0}`,
			`{"id":500,"ex":true,"hit":true,"miss":false,"cnt":1}`,
		},
		aux_names = {"items"},
		aux_jsons = {strings.to_string(inner_sb)},
		budget = {steps = 200_000},
	)
}

@(test)
sql_run_reset_groups_clears_subquery_cache :: proc(t: ^testing.T) {
	testkit.deadline(t)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
	}
	talloc := mem.tracking_allocator(&track)

	prog, cerr := sql.compile(`SELECT a.id, (SELECT COUNT(*) FROM aux x) AS tot, EXISTS (SELECT 1 FROM aux y WHERE y.id = a.id + 1) AS has_next FROM aux a ORDER BY a.id`, {aux_names = {"aux"}}, talloc)
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
	defer query.destroy_compile_error(&cerr)
	defer sql.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, talloc)
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0))
		query.heap_destroy(&h)
	}

	aux_tables := [1]sql.Aux_Table{{name = "aux", value = query.ABSENT}}
	run: sql.Run
	testing.expect_value(t, sql.run_init(&run, prog, &h, aux_tables[:]), query.Run_End.Done)
	defer sql.run_destroy(&run)

	run_once :: proc(t: ^testing.T, run: ^sql.Run, aux_slot: ^sql.Aux_Table, h: ^query.Heap, talloc: mem.Allocator, doc_str: string, want: []string) {
		doc, derr := json.build(transmute([]u8)doc_str, .Json, {}, talloc)
		testing.expect(t, derr == nil)
		root, rst := query.document_value(h, doc, true)
		testing.expect_value(t, rst, query.Status.Ok)
		aux_slot.value = root
		defer {
			query.release(h, root)
			aux_slot.value = query.ABSENT
		}

		col := Collected{h = h, rows = make([dynamic]string, talloc), alloc = talloc}
		defer destroy_collected(&col)
		testing.expect_value(t, sql.run_doc(run, query.NULL, is_framed_row = false, emit = collect_cb, data = &col), query.Run_End.Done)
		testing.expect_value(t, sql.run_finish(run, collect_cb, &col), query.Run_End.Done)
		testing.expect_value(t, len(col.rows), len(want))
		for i in 0 ..< min(len(col.rows), len(want)) {
			testing.expect_value(t, col.rows[i], want[i])
		}
	}

	run_once(t, &run, &aux_tables[0], &h, talloc, `[{"id":1},{"id":2}]`, {`{"id":1,"tot":2,"has_next":true}`, `{"id":2,"tot":2,"has_next":false}`})
	sql.run_reset_groups(&run)
	run_once(t, &run, &aux_tables[0], &h, talloc, `[{"id":10},{"id":20},{"id":21}]`, {`{"id":10,"tot":3,"has_next":false}`, `{"id":20,"tot":3,"has_next":true}`, `{"id":21,"tot":3,"has_next":false}`})
}

@(test)
sql_parallel_topk_merge_large :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// > 64 rows per chunk to exercise heap-allocated `idxs` + `base_sort.by_with_data` in `topk_merge_into`.
	prog, cerr := sql.compile("SELECT id, grp FROM _ ORDER BY grp, id LIMIT 100")
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
	defer query.destroy_compile_error(&cerr)
	defer sql.destroy_program(prog)
	testing.expect(t, sql.is_parallel_topk(prog))

	sb1 := strings.builder_make(context.allocator)
	sb2 := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb1)
	defer strings.builder_destroy(&sb2)
	strings.write_byte(&sb1, '[')
	strings.write_byte(&sb2, '[')
	for i in 0 ..< 80 {
		if i > 0 {
			strings.write_byte(&sb1, ',')
			strings.write_byte(&sb2, ',')
		}
		strings.write_string(&sb1, `{"id":`)
		strings.write_int(&sb1, 1000 + (79 - i))
		strings.write_string(&sb1, `,"grp":`)
		strings.write_int(&sb1, i % 3)
		strings.write_byte(&sb1, '}')
		strings.write_string(&sb2, `{"id":`)
		strings.write_int(&sb2, 2000 + (79 - i))
		strings.write_string(&sb2, `,"grp":`)
		strings.write_int(&sb2, i % 3)
		strings.write_byte(&sb2, '}')
	}
	strings.write_byte(&sb1, ']')
	strings.write_byte(&sb2, ']')

	h1, h2: query.Heap
	query.heap_init(&h1, context.allocator)
	query.heap_init(&h2, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h1), u64(0))
		testing.expect_value(t, query.heap_live(&h2), u64(0))
		query.heap_destroy(&h1)
		query.heap_destroy(&h2)
	}

	d1, _ := json.build(transmute([]u8)strings.to_string(sb1), .Json, {}, context.allocator)
	d2, _ := json.build(transmute([]u8)strings.to_string(sb2), .Json, {}, context.allocator)
	v1, _ := query.document_value(&h1, d1, true); defer query.release(&h1, v1)
	v2, _ := query.document_value(&h2, d2, true); defer query.release(&h2, v2)

	r1, r2: sql.Run
	testing.expect_value(t, sql.run_init(&r1, prog, &h1, nil), query.Run_End.Done)
	testing.expect_value(t, sql.run_init(&r2, prog, &h2, nil), query.Run_End.Done)
	defer sql.run_destroy(&r1)
	defer sql.run_destroy(&r2)

	testing.expect_value(t, sql.run_doc(&r1, v1, is_framed_row = false, emit = nil, data = nil), query.Run_End.Done)
	testing.expect_value(t, sql.run_doc(&r2, v2, is_framed_row = false, emit = nil, data = nil), query.Run_End.Done)
	testing.expect_value(t, sql.run_merge_topk(&r1, &r2), query.Run_End.Done)

	mcol := Collected{h = &h1, alloc = context.allocator}
	defer destroy_collected(&mcol)
	testing.expect_value(t, sql.run_finish(&r1, collect_cb, &mcol), query.Run_End.Done)
	testing.expect_value(t, len(mcol.rows), 100)
	testing.expect_value(t, mcol.rows[0], `{"id":1001,"grp":0}`)
}
