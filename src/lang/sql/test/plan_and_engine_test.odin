package sql_tests

import "core:strings"
import "core:sync"
import "core:testing"
import "stury:engine"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:testkit"

@(private = "file")
has_demand_path :: proc(s: ^query.Source_Demand, want_steps: []tape.Step) -> bool {
	for p in s.paths {
		if tape.steps_equal(p.steps, want_steps) {
			return true
		}
	}
	return false
}

@(private = "file")
dummy_runner_start :: proc(_: rawptr, _: int, _: proc(arg: rawptr), _: rawptr) {}

@(private = "file")
dummy_runner_finish :: proc(_: rawptr) {}

@(test)
plan_demands_main_aux_and_dual_framing :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Narrow SELECT + WHERE + JOIN prunes BOTH main and aux sources!
	{
		prog, cerr := sql.compile(
			`SELECT u.name, o.total FROM _ o JOIN users u ON o.uid = u.id WHERE o.status = 'paid'`,
			{aux_names = {"users"}},
		)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, prog.exec_mode, sql.Exec_Mode.Row_Stream_With_Aux)

		// Record-level plan (for framed NDJSON / CSV).
		testing.expect_value(t, prog.plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_demand_path(&prog.plan.main, {tape.Name("total")}))
		testing.expect(t, has_demand_path(&prog.plan.main, {tape.Name("uid")}))
		testing.expect(t, has_demand_path(&prog.plan.main, {tape.Name("status")}))
		testing.expect_value(t, len(prog.plan.main.paths), 3)

		// Aux demand has leading All{} so both JSON arrays and framed NDJSON aux sources prune cleanly!
		testing.expect_value(t, len(prog.plan.aux), 1)
		if len(prog.plan.aux) == 1 {
			au := &prog.plan.aux[0]
			testing.expect_value(t, au.name, "users")
			testing.expect_value(t, au.demand.mode, query.Demand_Mode.Partial)
			testing.expect(t, has_demand_path(&au.demand, {tape.All{}, tape.Name("id")}))
			testing.expect(t, has_demand_path(&au.demand, {tape.All{}, tape.Name("name")}))
		}

		// Document-level plan (for .Single JSON array) prefixes main paths with All{}.
		testing.expect_value(t, prog.doc_plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_demand_path(&prog.doc_plan.main, {tape.All{}, tape.Name("total")}))
		testing.expect(t, has_demand_path(&prog.doc_plan.main, {tape.All{}, tape.Name("uid")}))
		testing.expect(t, has_demand_path(&prog.doc_plan.main, {tape.All{}, tape.Name("status")}))
	}

	// 2. Nested FROM _.store.orders prefixes doc_plan with .store.orders[].col.
	{
		prog, cerr := sql.compile(`SELECT sku, qty FROM _.store.orders WHERE qty > 1`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, prog.doc_plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_demand_path(&prog.doc_plan.main, {tape.Name("store"), tape.Name("orders"), tape.All{}, tape.Name("sku")}))
		testing.expect(t, has_demand_path(&prog.doc_plan.main, {tape.Name("store"), tape.Name("orders"), tape.All{}, tape.Name("qty")}))
	}

	// 3. SELECT * requires Whole demand on main.
	{
		prog, cerr := sql.compile(`SELECT * FROM _`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, prog.plan.main.mode, query.Demand_Mode.Whole)
	}
}

@(test)
engine_route_decisions_and_explain :: proc(t: ^testing.T) {
	testkit.deadline(t)

	runner := tape.Runner{threads = 4, start = dummy_runner_start, finish = dummy_runner_finish}
	big_size := engine.RECORDS_PARALLEL_FROM + 1024 * 1024

	// 1. Narrow column projection -> Hint 2 Projection_Template -> Projection_Direct on NDJSON & CSV!
	{
		prog, cerr := sql.compile(`SELECT id, amount FROM _`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, prog.plan.hints.projection.shape, query.Projection_Shape.Object)
		testing.expect_value(t, len(prog.plan.hints.projection.fields), 2)

		dec_ndjson := engine.decide(sql.plan_for_framing(prog, true), engine.spec_of_id(.Json), .Lines, {
			runner      = &runner,
			input_bytes = big_size,
		})
		testing.expect_value(t, dec_ndjson.kind, engine.Route_Kind.Projection_Direct)

		dec_csv := engine.decide(sql.plan_for_framing(prog, true), engine.spec_of_id(.Csv), .Lines, {
			runner      = &runner,
			input_bytes = big_size,
		})
		testing.expect_value(t, dec_csv.kind, engine.Route_Kind.Projection_Direct)

		eb := strings.builder_make_len_cap(0, 256)
		defer strings.builder_destroy(&eb)
		engine.explain_to(&eb, sql.plan_for_framing(prog, true), &dec_ndjson)
		exp := strings.to_string(eb)
		testing.expect(t, strings.contains(exp, "route: projection_direct"), exp)
		testing.expect(t, strings.contains(exp, "partial [.id, .amount]"), exp)
	}

	// 2. Selective SELECT with WHERE on large NDJSON -> Records_Parallel!
	{
		prog, cerr := sql.compile(`SELECT id, name FROM _ WHERE score > 90`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		dec := engine.decide(sql.plan_for_framing(prog, true), engine.spec_of_id(.Json), .Lines, {
			runner      = &runner,
			input_bytes = big_size,
		})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Records_Parallel)

		// On a large single JSON array -> Hint 1 Per_Element_Split -> Spine_Parallel!
		dec_doc := engine.decide(sql.plan_for_framing(prog, false), engine.spec_of_id(.Json), .Single, {
			runner      = &runner,
			input_bytes = engine.SPINE_PARALLEL_FROM + 1024 * 1024,
		})
		testing.expect_value(t, dec_doc.kind, engine.Route_Kind.Spine_Parallel)
	}

	// 3. SELECT * WHERE status = 'paid' -> Hint 3 Conditional_Whole with Simple_Compare!
	{
		prog, cerr := sql.compile(`SELECT * FROM _ WHERE status = 'paid'`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		cond := &prog.plan.hints.conditional
		testing.expect(t, cond.active)
		cmp, cmp_ok := query.conditional_single_cmp(cond)
		testing.expect(t, cmp_ok)
		if cmp_ok {
			testing.expect_value(t, cmp.op, query.Compare_Op.Eq)
		}

		dec := engine.decide(sql.plan_for_framing(prog, true), engine.spec_of_id(.Json), .Lines, {
			runner      = &runner,
			input_bytes = big_size,
		})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)
	}

	// 4. SQL 3-valued NULL safety on Conditional_Whole: `!=` and `>` emit `Simple_Compare` with `sql_nulls = true`.
	{
		prog, cerr := sql.compile(`SELECT * FROM _ WHERE status != 'paid'`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		cond := &prog.plan.hints.conditional
		testing.expect(t, cond.active)
		cmp, cmp_ok := query.conditional_single_cmp(cond)
		testing.expect(t, cmp_ok)
		if cmp_ok {
			testing.expect_value(t, cmp.op, query.Compare_Op.Ne)
			testing.expect(t, cmp.sql_nulls)
		}

		// Verify eval_where returns false for NULL status and true for 'open'.
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		d_null, _ := json.build(transmute([]u8)string(`{"status":null}`), .Json)
		v_null, _ := query.document_value(&h, d_null, true)
		defer query.release(&h, v_null)
		keep_null, end_null := sql.eval_where(prog, &h, v_null)
		testing.expect_value(t, end_null, query.Run_End.Done)
		testing.expect(t, !keep_null)

		d_open, _ := json.build(transmute([]u8)string(`{"status":"open"}`), .Json)
		v_open, _ := query.document_value(&h, d_open, true)
		defer query.release(&h, v_open)
		keep_open, end_open := sql.eval_where(prog, &h, v_open)
		testing.expect_value(t, end_open, query.Run_End.Done)
		testing.expect(t, keep_open)
	}

	// 4b. Numeric comparisons (`>`) set `Simple_Compare{sql_nulls = true}`.
	{
		prog, cerr := sql.compile(`SELECT * FROM _ WHERE score > 90`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		cond := &prog.plan.hints.conditional
		testing.expect(t, cond.active)
		cmp, cmp_ok := query.conditional_single_cmp(cond)
		testing.expect(t, cmp_ok)
		if cmp_ok {
			testing.expect_value(t, cmp.op, query.Compare_Op.Gt)
			testing.expect(t, cmp.sql_nulls)
		}
	}

	// 5. Algebraic GROUP BY and pure streaming LIMIT clear serial_why -> Records_Parallel (with partial demand!),
	//    while non-algebraic aggregates (COUNT DISTINCT, ARRAY_AGG, STRING_AGG) stay Records_Serial.
	{
		prog, cerr := sql.compile(`SELECT dept, COUNT(*) AS n, SUM(amount) AS total, AVG(amount) AS avg_a, MIN(amount) AS lo, MAX(amount) AS hi FROM _ GROUP BY dept HAVING COUNT(*) > 1 ORDER BY dept`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect(t, sql.is_parallel_algebraic_group(prog))
		testing.expect_value(t, len(prog.plan.serial_why), 0)
		dec := engine.decide(sql.plan_for_framing(prog, true), engine.spec_of_id(.Json), .Lines, {
			runner      = &runner,
			input_bytes = big_size,
		})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Records_Parallel)
		testing.expect_value(t, prog.plan.main.mode, query.Demand_Mode.Partial)

		// Pure streaming WHERE ... LIMIT K OFFSET M -> Records_Parallel with partial demand.
		prog_lim, lerr := sql.compile(`SELECT dept, amount FROM _ WHERE amount > 10 LIMIT 25 OFFSET 10`)
		testing.expect_value(t, lerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog_lim)
		testing.expect(t, sql.is_parallel_stream_limit(prog_lim))
		testing.expect_value(t, len(prog_lim.plan.serial_why), 0)
		dec_lim := engine.decide(sql.plan_for_framing(prog_lim, true), engine.spec_of_id(.Json), .Lines, {
			runner      = &runner,
			input_bytes = big_size,
		})
		testing.expect_value(t, dec_lim.kind, engine.Route_Kind.Records_Parallel)
		testing.expect_value(t, prog_lim.plan.main.mode, query.Demand_Mode.Partial)

		// Non-algebraic aggregates stay Records_Serial.
		for q in ([3]string{
			`SELECT dept, COUNT(DISTINCT id) AS n FROM _ GROUP BY dept`,
			`SELECT dept, ARRAY_AGG(amount) AS vals FROM _ GROUP BY dept`,
			`SELECT dept, STRING_AGG(name, ',') AS names FROM _ GROUP BY dept`,
		}) {
			p_ser, serr := sql.compile(q)
			testing.expect_value(t, serr.kind, query.Compile_Error_Kind.None)
			defer sql.destroy_program(p_ser)
			testing.expect(t, !sql.is_parallel_algebraic_group(p_ser), q)
			testing.expect(t, len(p_ser.plan.serial_why) > 0, q)
			dec_ser := engine.decide(sql.plan_for_framing(p_ser, true), engine.spec_of_id(.Json), .Lines, {
				runner      = &runner,
				input_bytes = big_size,
			})
			testing.expect_value(t, dec_ser.kind, engine.Route_Kind.Records_Serial)
			testing.expect_value(t, p_ser.plan.main.mode, query.Demand_Mode.Partial)
		}
	}
}

@(test)
budgets_cancel_compile_errors_and_reusable_run :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Compile errors: syntax, aggregate in WHERE, unknown table qualifier in table.*, excessive depth.
	{
		p1, e1 := sql.compile(`SELECT FROM`)
		defer sql.destroy_program(p1)
		testing.expect_value(t, e1.kind, query.Compile_Error_Kind.Syntax)

		p2, e2 := sql.compile(`SELECT id FROM _ WHERE COUNT(*) > 1`)
		defer sql.destroy_program(p2)
		testing.expect_value(t, e2.kind, query.Compile_Error_Kind.Semantic)

		p3, e3 := sql.compile(`SELECT ghost.* FROM _ a`)
		defer sql.destroy_program(p3)
		testing.expect_value(t, e3.kind, query.Compile_Error_Kind.Semantic)

		p4, e4 := sql.compile(`SELECT (((((1))))) FROM _`, {max_depth = 3})
		defer sql.destroy_program(p4)
		testing.expect_value(t, e4.kind, query.Compile_Error_Kind.Depth)
	}

	// Step budget exhaustion and cooperative cancel flag.
	{
		prog, cerr := sql.compile(`SELECT id + 1 + 2 + 3 AS v FROM _`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}

		doc, _ := json.build(transmute([]u8)string(`[{"id":1},{"id":2},{"id":3}]`), .Json)
		root, _ := query.document_value(&h, doc, true)
		defer query.release(&h, root)

		drop_emit :: proc(data: rawptr, v: query.Value) -> bool {
			query.release((^query.Heap)(data), v)
			return true
		}

		end_steps := eval_sql(prog, &h, root, drop_emit, &h, nil, {budget = {steps = 2}})
		testing.expect_value(t, end_steps, query.Run_End.Exceeded)

		cancel_flag: u32 = 1
		sync.atomic_store(&cancel_flag, 1)
		end_cancel := eval_sql(prog, &h, root, drop_emit, &h, nil, {cancel = &cancel_flag})
		testing.expect_value(t, end_cancel, query.Run_End.Exceeded)
	}

	// Reusable streaming Run across framed rows with GROUP BY -> run_finish emits exact totals with zero leaks.
	{
		prog, cerr := sql.compile(`SELECT k, SUM(v) AS s FROM _ GROUP BY k ORDER BY k`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}

		run: sql.Run
		init_end := sql.run_init(&run, prog, &h)
		testing.expect_value(t, init_end, query.Run_End.Done)
		defer sql.run_destroy(&run)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)

		lines := [?]string{`{"k":"b","v":10}`, `{"k":"a","v":3}`, `{"k":"b","v":5}`}
		for line in lines {
			doc, derr := json.build(transmute([]u8)line, .Json)
			testing.expect(t, derr == nil)
			row, _ := query.document_value(&h, doc, true)
			end := sql.run_doc(&run, row, true, collect_cb, &col)
			query.release(&h, row)
			testing.expect_value(t, end, query.Run_End.Done)
		}
		fin := sql.run_finish(&run, collect_cb, &col)
		testing.expect_value(t, fin, query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"k":"a","s":3}`)
			testing.expect_value(t, col.rows[1], `{"k":"b","s":15}`)
		}
	}
}

@(test)
group_table_merge_cross_heap_order_and_overflow_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Cross-heap algebraic merge preserves insertion order, NULL skipping, MIN/MAX, and AVG exact parity with serial.
	{
		prog, cerr := sql.compile(`SELECT k, COUNT(*) AS n, COUNT(v) AS nv, SUM(v) AS s, AVG(v) AS avg_v, MIN(v) AS mn, MAX(v) AS mx FROM _ GROUP BY k`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		chunk0 := [?]string{`{"k":"b","v":10}`, `{"k":"a","v":null}`, `{"k":"b","v":20}`}
		chunk1 := [?]string{`{"k":"c","v":5}`, `{"k":"a","v":4}`, `{"k":"b","v":30}`}
		chunk2 := [?]string{`{"k":"a","v":8}`, `{"k":"c","v":null}`}

		// Serial reference run.
		h_ser: query.Heap
		query.heap_init(&h_ser, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h_ser), u64(0))
			query.heap_destroy(&h_ser)
		}
		r_ser: sql.Run
		testing.expect_value(t, sql.run_init(&r_ser, prog, &h_ser), query.Run_End.Done)
		defer sql.run_destroy(&r_ser)
		col_ser := Collected{h = &h_ser, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col_ser)

		feed_lines :: proc(t: ^testing.T, r: ^sql.Run, h: ^query.Heap, lines: []string, col: ^Collected) {
			for line in lines {
				doc, derr := json.build(transmute([]u8)line, .Json)
				testing.expect(t, derr == nil)
				row, _ := query.document_value(h, doc, true)
				end := sql.run_doc(r, row, true, collect_cb, col)
				query.release(h, row)
				testing.expect_value(t, end, query.Run_End.Done)
			}
		}
		feed_lines(t, &r_ser, &h_ser, chunk0[:], &col_ser)
		feed_lines(t, &r_ser, &h_ser, chunk1[:], &col_ser)
		feed_lines(t, &r_ser, &h_ser, chunk2[:], &col_ser)
		testing.expect_value(t, sql.run_finish(&r_ser, collect_cb, &col_ser), query.Run_End.Done)

		// Three separate worker heaps merged in order into destination heap `h_dst`.
		h_dst: query.Heap
		query.heap_init(&h_dst, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h_dst), u64(0))
			query.heap_destroy(&h_dst)
		}
		r_dst: sql.Run
		testing.expect_value(t, sql.run_init(&r_dst, prog, &h_dst), query.Run_End.Done)
		defer sql.run_destroy(&r_dst)
		col_par := Collected{h = &h_dst, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col_par)

		chunks := [3][]string{chunk0[:], chunk1[:], chunk2[:]}
		for ch in chunks {
			hw: query.Heap
			query.heap_init(&hw, context.allocator)
			rw: sql.Run
			testing.expect_value(t, sql.run_init(&rw, prog, &hw), query.Run_End.Done)
			feed_lines(t, &rw, &hw, ch, &col_par)
			testing.expect_value(t, sql.run_merge_groups(&r_dst, &rw), query.Run_End.Done)
			sql.run_destroy(&rw)
			testing.expect_value(t, query.heap_live(&hw), u64(0))
			query.heap_destroy(&hw)
		}
		testing.expect_value(t, sql.run_finish(&r_dst, collect_cb, &col_par), query.Run_End.Done)

		testing.expect_value(t, len(col_par.rows), len(col_ser.rows))
		for i in 0 ..< min(len(col_par.rows), len(col_ser.rows)) {
			testing.expect_value(t, col_par.rows[i], col_ser.rows[i])
		}
	}

	// 2. Integer-overflow promotion to f64 in `group_table_merge` matches serial SUM exactly.
	{
		prog, cerr := sql.compile(`SELECT SUM(v) AS s FROM _`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		big_lines := [2]string{`{"v":9000000000000000000}`, `{"v":9000000000000000000}`}

		h_ser: query.Heap
		query.heap_init(&h_ser, context.allocator)
		defer { testing.expect_value(t, query.heap_live(&h_ser), u64(0)); query.heap_destroy(&h_ser) }
		r_ser: sql.Run
		testing.expect_value(t, sql.run_init(&r_ser, prog, &h_ser), query.Run_End.Done)
		defer sql.run_destroy(&r_ser)
		col_ser := Collected{h = &h_ser, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col_ser)
		for line in big_lines {
			d, _ := json.build(transmute([]u8)line, .Json)
			v, _ := query.document_value(&h_ser, d, true)
			testing.expect_value(t, sql.run_doc(&r_ser, v, true, collect_cb, &col_ser), query.Run_End.Done)
			query.release(&h_ser, v)
		}
		testing.expect_value(t, sql.run_finish(&r_ser, collect_cb, &col_ser), query.Run_End.Done)

		h_dst: query.Heap
		query.heap_init(&h_dst, context.allocator)
		defer { testing.expect_value(t, query.heap_live(&h_dst), u64(0)); query.heap_destroy(&h_dst) }
		r_dst: sql.Run
		testing.expect_value(t, sql.run_init(&r_dst, prog, &h_dst), query.Run_End.Done)
		defer sql.run_destroy(&r_dst)
		col_par := Collected{h = &h_dst, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col_par)
		for line in big_lines {
			hw: query.Heap
			query.heap_init(&hw, context.allocator)
			rw: sql.Run
			testing.expect_value(t, sql.run_init(&rw, prog, &hw), query.Run_End.Done)
			d, _ := json.build(transmute([]u8)line, .Json)
			v, _ := query.document_value(&hw, d, true)
			testing.expect_value(t, sql.run_doc(&rw, v, true, collect_cb, &col_par), query.Run_End.Done)
			query.release(&hw, v)
			testing.expect_value(t, sql.run_merge_groups(&r_dst, &rw), query.Run_End.Done)
			sql.run_destroy(&rw)
			testing.expect_value(t, query.heap_live(&hw), u64(0))
			query.heap_destroy(&hw)
		}
		testing.expect_value(t, sql.run_finish(&r_dst, collect_cb, &col_par), query.Run_End.Done)

		testing.expect_value(t, len(col_par.rows), 1)
		testing.expect_value(t, col_par.rows[0], col_ser.rows[0])
	}
}

@(test)
sql_fold_hints_and_stream_limit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Ungrouped SELECT COUNT(*) -> Fold_Hint{.Count, .Records, has_tail = true}; routes to .Fold on NDJSON, CSV, Parquet.
	for q in ([2]string{`SELECT COUNT(*) FROM _`, `SELECT COUNT(*) AS n FROM _`}) {
		prog, cerr := sql.compile(q)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		fh := &prog.plan.hints.fold
		testing.expect_value(t, fh.kind, query.Fold_Kind.Count)
		testing.expect_value(t, fh.source, query.Fold_Source.Records)
		testing.expect(t, fh.has_tail)
		testing.expect_value(t, prog.doc_plan.hints.fold.kind, query.Fold_Kind.None)

		for sp_fr in ([3]struct { sp: engine.Spec, fr: engine.Framing }{
			{engine.spec_of_id(.Json), .Lines},
			{engine.spec_of_id(.Csv), .Lines},
			{engine.spec_of_id(.Parquet), .Elements},
		}) {
			dec := engine.decide(&prog.plan, sp_fr.sp, sp_fr.fr, {avail_callbacks = {.Specified, .Emit_Total}})
			testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)
			testing.expect_value(t, dec.primary_why, engine.Route_Why.Fold_Hit)
		}
	}

	// 2. Ungrouped SELECT COUNT(*) ... WHERE <pred> -> Fold_Hint{.Count_If, .Records, has_tail = true};
	//    routes to .Fold on NDJSON/CSV, but declines .Fold on Parquet to keep columnar RowGroup pruning (`column_agg`).
	{
		prog, cerr := sql.compile(`SELECT COUNT(*) AS n FROM _ WHERE status = 'ok'`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		fh := &prog.plan.hints.fold
		testing.expect_value(t, fh.kind, query.Fold_Kind.Count_If)
		testing.expect_value(t, fh.source, query.Fold_Source.Records)
		testing.expect(t, fh.has_tail)
		testing.expect_value(t, fh.pred.pred_demand.mode, query.Demand_Mode.Partial)
		cmp, cmp_ok := query.conditional_single_cmp(fh.pred)
		testing.expect(t, cmp_ok)
		if cmp_ok {
			testing.expect_value(t, cmp.op, query.Compare_Op.Eq)
		}
		testing.expect(t, prog.plan.hints.column_agg.active)

		d_nd := engine.decide(&prog.plan, engine.spec_of_id(.Json), .Lines, {avail_callbacks = {.Specified, .Emit_Total}})
		testing.expect_value(t, d_nd.kind, engine.Route_Kind.Fold)

		d_csv := engine.decide(&prog.plan, engine.spec_of_id(.Csv), .Lines, {avail_callbacks = {.Specified, .Emit_Total}})
		testing.expect_value(t, d_csv.kind, engine.Route_Kind.Fold)

		// Parquet keeps `column_agg` + RowGroup pruning via Records_Serial/Records_Parallel instead of Fold.
		d_pq := engine.decide(&prog.plan, engine.spec_of_id(.Parquet), .Elements, {avail_callbacks = {.Specified, .Emit_Total}})
		testing.expect(t, d_pq.kind != .Fold, "Parquet COUNT(*) WHERE must decline Fold to preserve RowGroup pruning")
	}

	// 3. Disqualified queries must NOT lower to Fold_Hint.
	for q in ([5]string{
		`SELECT COUNT(DISTINCT id) FROM _`,
		`SELECT k, COUNT(*) FROM _ GROUP BY k`,
		`SELECT COUNT(*) FROM _ HAVING COUNT(*) > 0`,
		`SELECT COUNT(*) + COUNT(x) FROM _`,
		`SELECT SUM(x) FROM _`,
	}) {
		prog, cerr := sql.compile(q)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)
		testing.expectf(t, prog.plan.hints.fold.kind == .None, "%s: expected fold.kind=None got %v", q, prog.plan.hints.fold.kind)
	}

	// 4. `is_stream_limit` distinguishes pure streaming LIMIT/OFFSET from buffering pipelines.
	{
		p_lim, e1 := sql.compile(`SELECT * FROM _ LIMIT 5 OFFSET 2`)
		testing.expect_value(t, e1.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p_lim)
		testing.expect(t, sql.is_stream_limit(p_lim))

		p_zero, e2 := sql.compile(`SELECT * FROM _ LIMIT 0`)
		testing.expect_value(t, e2.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p_zero)
		testing.expect(t, sql.is_stream_limit(p_zero))

		p_ord, e3 := sql.compile(`SELECT * FROM _ ORDER BY id LIMIT 5`)
		testing.expect_value(t, e3.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(p_ord)
		testing.expect(t, !sql.is_stream_limit(p_ord))
	}

	// 5. `SELECT COUNT(*)` without FROM must NOT emit `.Fold` or metadata count_star, and returns 1 on a 3-row framed input.
	{
		prog, cerr := sql.compile(`SELECT COUNT(*)`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, prog.plan.hints.fold.kind, query.Fold_Kind.None)
		testing.expect(t, !sql.is_metadata_count_star(prog))
		dec := engine.decide(&prog.plan, engine.spec_of_id(.Json), .Lines, {avail_callbacks = {.Specified, .Emit_Total}})
		testing.expect(t, dec.kind != .Fold)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, prog, &h), query.Run_End.Done)
		defer sql.run_destroy(&run)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)

		lines := [3]string{`{"id":1}`, `{"id":2}`, `{"id":3}`}
		for line in lines {
			doc, derr := json.build(transmute([]u8)line, .Json)
			testing.expect(t, derr == nil)
			row, _ := query.document_value(&h, doc, true)
			end := sql.run_doc(&run, row, true, collect_cb, &col)
			query.release(&h, row)
			testing.expect_value(t, end, query.Run_End.Done)
		}
		testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), query.Run_End.Done)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `{"count":1}`)
		}
	}
}
