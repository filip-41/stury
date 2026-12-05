package sql_tests

import "core:strings"
import "core:sync"
import "core:testing"
import "stury:engine"
import "stury:json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:sql"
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
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect_value(t, prog.doc_plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_demand_path(&prog.doc_plan.main, {tape.Name("store"), tape.Name("orders"), tape.All{}, tape.Name("sku")}))
		testing.expect(t, has_demand_path(&prog.doc_plan.main, {tape.Name("store"), tape.Name("orders"), tape.All{}, tape.Name("qty")}))
	}

	// 3. SELECT * requires Whole demand on main.
	{
		prog, cerr := sql.compile(`SELECT * FROM _`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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

		exp := engine.explain(sql.plan_for_framing(prog, true), &dec_ndjson)
		defer delete(exp)
		testing.expect(t, strings.contains(exp, "route: projection_direct"), exp)
		testing.expect(t, strings.contains(exp, "partial [.id, .amount]"), exp)
	}

	// 2. Selective SELECT with WHERE on large NDJSON -> Records_Parallel!
	{
		prog, cerr := sql.compile(`SELECT id, name FROM _ WHERE score > 90`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		cond := &prog.plan.hints.conditional
		testing.expect(t, cond.active)
		testing.expect_value(t, cond.cmp.op, query.Compare_Op.Eq)

		dec := engine.decide(sql.plan_for_framing(prog, true), engine.spec_of_id(.Json), .Lines, {
			runner      = &runner,
			input_bytes = big_size,
		})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)
	}

	// 4. SQL 3-valued NULL safety on Conditional_Whole: `!=` and `>` emit `Simple_Compare` with `sql_nulls = true`.
	{
		prog, cerr := sql.compile(`SELECT * FROM _ WHERE status != 'paid'`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		cond := &prog.plan.hints.conditional
		testing.expect(t, cond.active)
		testing.expect_value(t, cond.cmp.op, query.Compare_Op.Ne)
		testing.expect(t, cond.cmp.sql_nulls)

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
		testing.expect_value(t, end_null, sql.Run_End.Done)
		testing.expect(t, !keep_null)

		d_open, _ := json.build(transmute([]u8)string(`{"status":"open"}`), .Json)
		v_open, _ := query.document_value(&h, d_open, true)
		defer query.release(&h, v_open)
		keep_open, end_open := sql.eval_where(prog, &h, v_open)
		testing.expect_value(t, end_open, sql.Run_End.Done)
		testing.expect(t, keep_open)
	}

	// 4b. Numeric comparisons (`>`) set both `Simple_Compare{sql_nulls = true}` and `Numeric_Pred{sql_nulls = true}`.
	{
		prog, cerr := sql.compile(`SELECT * FROM _ WHERE score > 90`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		cond := &prog.plan.hints.conditional
		testing.expect(t, cond.active)
		testing.expect_value(t, cond.cmp.op, query.Compare_Op.Gt)
		testing.expect(t, cond.cmp.sql_nulls)
		testing.expect(t, cond.num_pred.active)
		testing.expect(t, cond.num_pred.sql_nulls)
	}

	// 5. GROUP BY sets serial_why -> Records_Serial (with partial demand still active!).
	{
		prog, cerr := sql.compile(`SELECT dept, SUM(amount) AS total FROM _ GROUP BY dept`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect(t, len(prog.plan.serial_why) > 0)
		dec := engine.decide(sql.plan_for_framing(prog, true), engine.spec_of_id(.Json), .Lines, {
			runner      = &runner,
			input_bytes = big_size,
		})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Records_Serial)
		testing.expect_value(t, prog.plan.main.mode, query.Demand_Mode.Partial)
	}
}

@(test)
budgets_cancel_compile_errors_and_reusable_run :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Compile errors: syntax, aggregate in WHERE, unknown table qualifier in table.*, excessive depth.
	{
		p1, e1 := sql.compile(`SELECT FROM`)
		defer sql.destroy_program(p1)
		testing.expect_value(t, e1.kind, sql.Error_Kind.Syntax)

		p2, e2 := sql.compile(`SELECT id FROM _ WHERE COUNT(*) > 1`)
		defer sql.destroy_program(p2)
		testing.expect_value(t, e2.kind, sql.Error_Kind.Semantic)

		p3, e3 := sql.compile(`SELECT ghost.* FROM _ a`)
		defer sql.destroy_program(p3)
		testing.expect_value(t, e3.kind, sql.Error_Kind.Semantic)

		p4, e4 := sql.compile(`SELECT (((((1))))) FROM _`, {max_depth = 3})
		defer sql.destroy_program(p4)
		testing.expect_value(t, e4.kind, sql.Error_Kind.Depth)
	}

	// Step budget exhaustion and cooperative cancel flag.
	{
		prog, cerr := sql.compile(`SELECT id + 1 + 2 + 3 AS v FROM _`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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

		end_steps := sql.eval(prog, &h, root, drop_emit, &h, nil, {budget = {steps = 2}})
		testing.expect_value(t, end_steps, sql.Run_End.Exceeded)

		cancel_flag: u32 = 1
		sync.atomic_store(&cancel_flag, 1)
		end_cancel := sql.eval(prog, &h, root, drop_emit, &h, nil, {cancel = &cancel_flag})
		testing.expect_value(t, end_cancel, sql.Run_End.Exceeded)
	}

	// Reusable streaming Run across framed rows with GROUP BY -> run_finish emits exact totals with zero leaks.
	{
		prog, cerr := sql.compile(`SELECT k, SUM(v) AS s FROM _ GROUP BY k ORDER BY k`)
		testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
		defer sql.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}

		run: sql.Run
		init_end := sql.run_init(&run, prog, &h)
		testing.expect_value(t, init_end, sql.Run_End.Done)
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
			testing.expect_value(t, end, sql.Run_End.Done)
		}
		fin := sql.run_finish(&run, collect_cb, &col)
		testing.expect_value(t, fin, sql.Run_End.Done)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"k":"a","s":3}`)
			testing.expect_value(t, col.rows[1], `{"k":"b","s":15}`)
		}
	}
}
