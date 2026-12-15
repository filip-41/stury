package engine_tests

import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/arrow"
import "stury:engine"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:formats/parquet"
import "stury:testkit"

@(test)
arrow_parquet_column_pruned_records_scan :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Column-pruned `records_scan` on both Parquet and Arrow marks pruned rows `CONTAINER_PARTIAL`
	// while keeping demanded columns exact and reporting missing demanded columns cleanly.
	wide_json := transmute([]u8)string(
		`[{"c0":1,"c1":"a","c2":"Prague","c3":10,"c4":"drop1"},{"c0":2,"c1":"b","c2":"Oslo","c3":20,"c4":"drop2"}]`,
	)
	wpq, _, we1 := engine.format(wide_json, json.Spec.Json, parquet.Spec.Parquet)
	testing.expect_value(t, we1, nil); defer delete(wpq)
	waf, _, we2 := engine.format(wide_json, json.Spec.Json, arrow.Spec.File)
	testing.expect_value(t, we2, nil); defer delete(waf)

	row_dem, rderr := tape.demand_of({{tape.Name("c2")}, {tape.Name("nonexistent")}})
	testing.expect_value(t, rderr, nil); defer tape.destroy(&row_dem)

	for pair in ([2]struct{data: []u8, spec: engine.Spec}{{wpq, parquet.Spec.Parquet}, {waf, arrow.Spec.File}}) {
		recs, oerr := engine.records_open(pair.data, pair.spec, .Elements)
		testing.expect_value(t, oerr, nil)
		defer tape.destroy_records(recs)
		out_r: [4]tape.Record
		out_d: [4]tape.Document
		n := tape.records_scan(recs, &row_dem, out_r[:], out_d[:])
		testing.expect_value(t, n, 2)
		for i in 0 ..< n {
			testing.expect(t, out_d[i].nodes[0].spelling & tape.CONTAINER_PARTIAL != 0)
			v, p, ok := tape.answer({doc = &out_d[i]}, 0, 0)
			testing.expect(t, ok && p == .Found)
			txt, _ := tape.node_text(&out_d[i], v, nil)
			testing.expect_value(t, txt, "Prague" if i == 0 else "Oslo")
			_, mp, mok := tape.answer({doc = &out_d[i]}, 1, 0)
			testing.expect(t, mok && mp == .Missing)
			// Demanded absent column resolves as `.Missing` via `tape.member`, not `.Not_Loaded`.
			_, mpres := tape.member({doc = &out_d[i]}, tape.ROOT, "nonexistent")
			testing.expect_value(t, mpres, tape.Presence.Missing)
			// Unloaded column resolves as `.Not_Loaded`.
			_, up := tape.member({doc = &out_d[i]}, tape.ROOT, "c4")
			testing.expect_value(t, up, tape.Presence.Not_Loaded)
			// `tape.length` on pruned 1-kept-col row returns `.Not_Loaded`, never `1`.
			_, lp, lerr := tape.length({doc = &out_d[i]}, tape.ROOT, context.allocator)
			testing.expect_value(t, lerr, nil)
			testing.expect_value(t, lp, tape.Presence.Not_Loaded)
		}
	}

	// Pruned 0-kept-col demand (only an absent column): `tape.member` -> `.Missing`, `tape.length` -> `.Not_Loaded`.
	miss_dem, mderr := tape.demand_of({{tape.Name("nonexistent")}})
	testing.expect_value(t, mderr, nil); defer tape.destroy(&miss_dem)
	for pair in ([2]struct{data: []u8, spec: engine.Spec}{{wpq, parquet.Spec.Parquet}, {waf, arrow.Spec.File}}) {
		recs, oerr := engine.records_open(pair.data, pair.spec, .Elements)
		testing.expect_value(t, oerr, nil)
		defer tape.destroy_records(recs)
		out_r: [4]tape.Record
		out_d: [4]tape.Document
		n := tape.records_scan(recs, &miss_dem, out_r[:], out_d[:])
		testing.expect_value(t, n, 2)
		for i in 0 ..< n {
			testing.expect(t, out_d[i].nodes[0].spelling & tape.CONTAINER_PARTIAL != 0)
			_, mp := tape.member({doc = &out_d[i]}, tape.ROOT, "nonexistent")
			testing.expect_value(t, mp, tape.Presence.Missing)
			_, up := tape.member({doc = &out_d[i]}, tape.ROOT, "c2")
			testing.expect_value(t, up, tape.Presence.Not_Loaded)
			_, lp, lerr := tape.length({doc = &out_d[i]}, tape.ROOT, context.allocator)
			testing.expect_value(t, lerr, nil)
			testing.expect_value(t, lp, tape.Presence.Not_Loaded)
		}
	}
}

@(test)
parquet_exec_scan_parallel_row_groups_and_serial_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a 100-row flat table encoded into 5 RowGroups (20 rows each) with LZ4_RAW + dictionary encoding.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	cities := [4]string{"Prague", "Oslo", "Zurich", "Vienna"}
	for i in 0 ..< 100 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, "{{\"id\":%d,\"city\":\"%s\",\"score\":%d,\"flag\":%s,\"unused\":\"drop_%04d\"}}",
			i, cities[i % len(cities)], (i * 17) % 1000, "true" if i % 2 == 0 else "false", i)
	}
	strings.write_byte(&sb, ']')

	jdoc, jerr := json.build(transmute([]u8)strings.to_string(sb), .Json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	pq_bytes, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 20, codec = .Lz4_Raw, use_dictionary = true})
	testing.expect_value(t, werr, nil)
	defer delete(pq_bytes)

	// Partial demand on two columns -> `engine.decide` picks `.Scan`.
	steps_city := [2]tape.Step{tape.All{}, tape.Name("city")}
	steps_score := [2]tape.Step{tape.All{}, tape.Name("score")}
	paths := [2]query.Demand_Path{
		{steps = steps_city[:], grain = .Whole},
		{steps = steps_score[:], grain = .Whole},
	}
	plan := query.Plan{
		main      = query.finalize_source_demand(paths[:], false, context.allocator),
		allocator = context.allocator,
	}
	defer query.destroy_plan(&plan)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)

	Counting_Runner :: struct {
		inner:  ^tape.Runner,
		starts: int,
	}
	make_counting :: proc(cr: ^Counting_Runner, inner: ^tape.Runner) -> tape.Runner {
		cr.inner = inner
		cr.starts = 0
		return {
			data    = cr,
			threads = inner.threads,
			start   = proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr) {
				c := (^Counting_Runner)(data)
				c.starts += 1
				c.inner.start(c.inner.data, n, task, arg)
			},
			finish  = proc(data: rawptr) {
				c := (^Counting_Runner)(data)
				c.inner.finish(c.inner.data)
			},
		}
	}

	eval_scanned :: proc(_: rawptr, doc: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		buf := strings.builder_make()
		defer strings.builder_destroy(&buf)
		r := tape.Reader{doc = doc}
		for row_i in 0 ..< 100 {
			cn, cp, cok := tape.answer(r, 0, row_i)
			sn, sp, sok := tape.answer(r, 1, row_i)
			if !cok || cp != .Found || !sok || sp != .Found {
				return .Failed
			}
			ct, _ := tape.node_text(doc, cn, nil)
			num, _ := tape.node_number(doc, sn)
			fmt.sbprintf(&buf, "%s:%d\n", ct, i64(num.bits))
		}
		if !engine.emit_bytes(emit, transmute([]u8)strings.to_string(buf)) {
			return .Stopped
		}
		return .None
	}

	dec_ser := engine.decide(&plan, parquet.Spec.Parquet, .Single, {})
	testing.expect_value(t, dec_ser.kind, engine.Route_Kind.Scan)

	ser_out := strings.builder_make()
	defer strings.builder_destroy(&ser_out)
	ser_res := engine.execute(&plan, &dec_ser, pq_bytes, {
		eval = eval_scanned,
		emit = {fn = sb_emit, data = &ser_out},
	})
	testing.expect_value(t, ser_res.err, engine.Exec_Error.None)
	testing.expect(t, strings.builder_len(ser_out) > 0)

	// Parallel scan via `engine.execute` with real `host.Pool` + `Counting_Runner`.
	cr: Counting_Runner
	crunner := make_counting(&cr, &pool.runner)
	dec_par := engine.decide(&plan, parquet.Spec.Parquet, .Single, {runner = &crunner})
	testing.expect_value(t, dec_par.kind, engine.Route_Kind.Scan)

	par_out := strings.builder_make()
	defer strings.builder_destroy(&par_out)
	par_res := engine.execute(&plan, &dec_par, pq_bytes, {
		eval   = eval_scanned,
		emit   = {fn = sb_emit, data = &par_out},
		runner = &crunner,
	})
	testing.expect_value(t, par_res.err, engine.Exec_Error.None)
	testing.expect(t, cr.starts > 0, "engine.execute(.Scan) did not invoke parallel Parquet RowGroup runner")
	testing.expect_value(t, strings.to_string(par_out), strings.to_string(ser_out))

	// Non-zero step budget preserves serial fallback (`starts == 0`) with identical output.
	cr_step: Counting_Runner
	crunner_step := make_counting(&cr_step, &pool.runner)
	step_out := strings.builder_make()
	defer strings.builder_destroy(&step_out)
	step_res := engine.execute(&plan, &dec_par, pq_bytes, {
		eval   = eval_scanned,
		emit   = {fn = sb_emit, data = &step_out},
		runner = &crunner_step,
		read   = {budget = {steps = 1_000_000}},
	})
	testing.expect_value(t, step_res.err, engine.Exec_Error.None)
	testing.expect_value(t, cr_step.starts, 0)
	testing.expect_value(t, strings.to_string(step_out), strings.to_string(ser_out))
}

// Columnar predicate pushdown must not run when `plan.serial_why` carries side-effecting reasons
// (`messages`, `halts`, `inputs`, `position`), while pure `column_preds` continue to pre-filter rows.
@(test)
columnar_pred_pushdown_serial_why_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := transmute([]u8)string(`[{"a":2,"b":10},{"a":3,"b":20}]`)
	pq_b, _, pq_err := engine.format(src, json.Spec.Json, parquet.Spec.Parquet)
	testing.expect_value(t, pq_err, nil); defer delete(pq_b)
	af_b, _, af_err := engine.format(src, json.Spec.Json, arrow.Spec.File)
	testing.expect_value(t, af_err, nil); defer delete(af_b)

	Eval_Count :: struct { seen: int }
	eval_cnt :: proc(ctx: rawptr, _: ^tape.Document, _: engine.Record_Meta, _: engine.Emitter) -> engine.Exec_Error {
		(^Eval_Count)(ctx).seen += 1
		return .None
	}

	pred := [1]query.Column_Pred{{column = "a", op = .Eq, literal = query.int_value(1)}}
	for pair in ([2]struct{data: []u8, spec: engine.Spec}{{pq_b, parquet.Spec.Parquet}, {af_b, arrow.Spec.File}}) {
		// 1. Pure plan with `.a == 1` pre-filters both non-matching rows (`seen == 0`).
		pure_plan := query.Plan{
			main  = query.whole_demand(false, .Identity),
			hints = {column_preds = pred[:]},
		}
		dec_p := engine.decide(&pure_plan, pair.spec, .Elements, {})
		cnt_p := Eval_Count{}
		res_p := engine.execute(&pure_plan, &dec_p, pair.data, {eval = eval_cnt, eval_ctx = &cnt_p})
		testing.expect_value(t, res_p.err, engine.Exec_Error.None)
		testing.expect_value(t, cnt_p.seen, 0)

		// 2. Plan with `serial_why = {"messages"}` (e.g. `debug`) must NOT pre-filter rows (`seen == 2`).
		why := [1]string{"messages"}
		msg_plan := query.Plan{
			main       = query.whole_demand(false, .Identity),
			serial_why = why[:],
			hints      = {column_preds = pred[:]},
		}
		dec_m := engine.decide(&msg_plan, pair.spec, .Elements, {})
		cnt_m := Eval_Count{}
		res_m := engine.execute(&msg_plan, &dec_m, pair.data, {eval = eval_cnt, eval_ctx = &cnt_m})
		testing.expect_value(t, res_m.err, engine.Exec_Error.None)
		testing.expect_value(t, cnt_m.seen, 2)

		// 3. SQL pipeline serial_why (e.g. `"sql order by"`) still permits predicate pushdown (`seen == 0`).
		sql_why := [1]string{"sql order by"}
		sql_plan := query.Plan{
			main       = query.whole_demand(false, .Identity),
			serial_why = sql_why[:],
			hints      = {column_preds = pred[:]},
		}
		dec_s := engine.decide(&sql_plan, pair.spec, .Elements, {})
		cnt_s := Eval_Count{}
		res_s := engine.execute(&sql_plan, &dec_s, pair.data, {eval = eval_cnt, eval_ctx = &cnt_s})
		testing.expect_value(t, res_s.err, engine.Exec_Error.None)
		testing.expect_value(t, cnt_s.seen, 0)
	}
}

@(test)
parquet_format_rewrite_preserves_kv_metadata :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	mem.tracking_allocator_init(&ta, context.allocator)
	defer {
		testing.expect_value(t, len(ta.allocation_map), 0)
		testing.expect_value(t, len(ta.bad_free_array), 0)
		mem.tracking_allocator_destroy(&ta)
	}
	a := mem.tracking_allocator(&ta)

	jdoc, jerr := json.build(transmute([]u8)string(`[{"b":2,"a":1},{"b":4,"a":3}]`), .Json, {}, a)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	kvs := []parquet.Key_Value{
		{key = "ARROW:schema", value = "arrow_schema_bytes"},
		{key = "geo", value = `{"primary_column":"geom"}`},
	}
	pq_in, _, werr := parquet.write(&jdoc, .Parquet, {}, {key_value_metadata = kvs}, a)
	testing.expect_value(t, werr, nil)
	defer delete(pq_in, a)

	// 1. `engine.format` parquet -> parquet preserves KV metadata.
	pq_out, _, ferr := engine.format(pq_in, parquet.Spec.Parquet, parquet.Spec.Parquet, {}, {}, a)
	testing.expect_value(t, ferr, nil)
	defer delete(pq_out, a)

	info1, ierr1 := parquet.inspect(pq_out, {}, a)
	testing.expect_value(t, ierr1, nil)
	defer parquet.inspect_destroy(&info1)
	testing.expect_value(t, len(info1.key_value_metadata), 2)
	if len(info1.key_value_metadata) == 2 {
		testing.expect_value(t, info1.key_value_metadata[0].key, "ARROW:schema")
		testing.expect_value(t, info1.key_value_metadata[0].value, "arrow_schema_bytes")
		testing.expect_value(t, info1.key_value_metadata[1].key, "geo")
		testing.expect_value(t, info1.key_value_metadata[1].value, `{"primary_column":"geom"}`)
	}

	// 2. `engine.format_to` with `sort_keys = true` also preserves KV metadata while sorting columns.
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 64, a)
	defer bytes.buffer_destroy(&buf)
	_, fterr := engine.format_to(bytes.buffer_to_stream(&buf), pq_in, parquet.Spec.Parquet, parquet.Spec.Parquet, {}, {sort_keys = true}, a)
	testing.expect_value(t, fterr, nil)

	info2, ierr2 := parquet.inspect(bytes.buffer_to_bytes(&buf), {}, a)
	testing.expect_value(t, ierr2, nil)
	defer parquet.inspect_destroy(&info2)
	testing.expect_value(t, len(info2.key_value_metadata), 2)
	testing.expect_value(t, info2.columns[0].path, "a")
	testing.expect_value(t, info2.columns[1].path, "b")

	// 3. Input without KV metadata produces empty KV metadata on rewrite.
	pq_no_kv, _, nwerr := parquet.write(&jdoc, .Parquet, {}, {}, a)
	testing.expect_value(t, nwerr, nil)
	defer delete(pq_no_kv, a)

	pq_no_kv_rw, _, nferr := engine.format(pq_no_kv, parquet.Spec.Parquet, parquet.Spec.Parquet, {}, {sort_keys = true}, a)
	testing.expect_value(t, nferr, nil)
	defer delete(pq_no_kv_rw, a)

	info3, ierr3 := parquet.inspect(pq_no_kv_rw, {}, a)
	testing.expect_value(t, ierr3, nil)
	defer parquet.inspect_destroy(&info3)
	testing.expect_value(t, len(info3.key_value_metadata), 0)
}
