package engine_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/dsv"
import "stury:engine"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:lib/schema/schema"
import "stury:formats/parquet"
import "stury:testkit"

@(test)
arrow_parquet_registry_path_and_magic_detection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Name & alias lookup.
	Name_Case :: struct { name: string, id: engine.Format_Id }
	for c in ([]Name_Case{
		{"arrow",        .Arrow},
		{"feather",      .Arrow},
		{"ipc",          .Arrow},
		{"arrow:file",   .Arrow},
		{"arrow:stream", .Arrow_Stream},
		{"arrows",       .Arrow_Stream},
		{"parquet",      .Parquet},
		{"pq",           .Parquet},
		{"parq",         .Parquet},
	}) {
		e, fr, ok := engine.format_and_framing_by_name(c.name)
		testing.expectf(t, ok && e.id == c.id && fr == .Elements, "name=%s got ok=%v id=%v fr=%v", c.name, ok, e.id, fr)
		testing.expect(t, e.binary && e.supports_scan && !e.tabular)
	}

	// Extension detection (including trailing .zst and .gz compression suffixes).
	Path_Case :: struct { path: string, id: engine.Format_Id }
	for c in ([]Path_Case{
		{"table.parquet",       .Parquet},
		{"table.pq.zst",        .Parquet},
		{"table.parq.gz",       .Parquet},
		{"data.arrow",          .Arrow},
		{"data.feather.zst",    .Arrow},
		{"batch.ipc",           .Arrow},
		{"stream.arrows.zst",   .Arrow_Stream},
	}) {
		e, fr, ok := engine.format_of_path(c.path)
		testing.expectf(t, ok && e.id == c.id && fr == .Elements, "path=%s got ok=%v id=%v fr=%v", c.path, ok, e.id, fr)
	}

	// Content magic detection (`PAR1`, `ARROW1`, and Arrow IPC stream continuation `FF FF FF FF`).
	src_json := transmute([]u8)string(`[{"id":1,"name":"ada","ok":true},{"id":2,"name":"bob","ok":false}]`)

	pq_bytes, _, pq_err := engine.format(src_json, json.Spec.Json, parquet.Spec.Parquet)
	testing.expect_value(t, pq_err, nil)
	defer delete(pq_bytes)
	epq, fpq, ok_pq := engine.detect_format(pq_bytes)
	testing.expect(t, ok_pq && epq.id == .Parquet && fpq == .Elements)

	af_bytes, _, af_err := engine.format(src_json, json.Spec.Json, arrow.Spec.File)
	testing.expect_value(t, af_err, nil)
	defer delete(af_bytes)
	eaf, faf, ok_af := engine.detect_format(af_bytes)
	testing.expect(t, ok_af && eaf.id == .Arrow && faf == .Elements)

	as_bytes, _, as_err := engine.format(src_json, json.Spec.Json, arrow.Spec.Stream)
	testing.expect_value(t, as_err, nil)
	defer delete(as_bytes)
	eas, fas, ok_as := engine.detect_format(as_bytes)
	testing.expect(t, ok_as && eas.id == .Arrow_Stream && fas == .Elements)
}

@(test)
arrow_parquet_universal_ops_roundtrip_diff_check_and_edit_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_json := transmute([]u8)string(`[{"id":10,"city":"Prague","temp":18.5},{"id":20,"city":"Oslo","temp":7.25}]`)

	// JSON -> Parquet -> Arrow File -> Arrow Stream -> CSV -> JSON roundtrip.
	pq_b, _, e1 := engine.format(src_json, json.Spec.Json, parquet.Spec.Parquet)
	testing.expect_value(t, e1, nil); defer delete(pq_b)

	af_b, _, e2 := engine.format(pq_b, parquet.Spec.Parquet, arrow.Spec.File)
	testing.expect_value(t, e2, nil); defer delete(af_b)

	as_b, _, e3 := engine.format(af_b, arrow.Spec.File, arrow.Spec.Stream)
	testing.expect_value(t, e3, nil); defer delete(as_b)

	j_back, _, e4 := engine.format(as_b, arrow.Spec.Stream, json.Spec.Json)
	testing.expect_value(t, e4, nil); defer delete(j_back)
	testing.expect_value(t, string(j_back), string(src_json))

	// CSV -> Parquet -> CSV roundtrip.
	csv_in := transmute([]u8)string("k,v\na,1\nb,2\n")
	pq_csv, _, ec1 := engine.format(csv_in, dsv.Spec.Csv, parquet.Spec.Parquet)
	testing.expect_value(t, ec1, nil); defer delete(pq_csv)
	csv_out, _, ec2 := engine.format(pq_csv, parquet.Spec.Parquet, dsv.Spec.Csv)
	testing.expect_value(t, ec2, nil); defer delete(csv_out)
	testing.expect_value(t, string(csv_out), string(csv_in))

	// Cross-format `diff_bytes` between Parquet and Arrow reports zero differences.
	dres, derr := engine.diff_bytes(pq_b, parquet.Spec.Parquet, af_b, arrow.Spec.File)
	testing.expect_value(t, derr, nil)
	defer engine.destroy_diff_result(&dres)
	testing.expect_value(t, len(dres.changes), 0)

	// `check_schema` against JSON Schema passes on both Arrow and Parquet.
	sc_src := transmute([]u8)string(`{
		"type": "array",
		"items": {
			"type": "object",
			"required": ["id", "city", "temp"],
			"properties": {
				"id":   {"type": "integer"},
				"city": {"type": "string"},
				"temp": {"type": "number"}
			}
		}
	}`)
	sc, scerr := schema.compile_text(sc_src, {reader = engine.schema_reader(.Json)})
	testing.expect_value(t, scerr.kind, schema.Error_Kind.None)
	defer schema.destroy(sc)

	cpq := engine.check_schema(pq_b, parquet.Spec.Parquet, &sc.plan)
	defer engine.check_result_destroy(&cpq)
	testing.expect(t, cpq.valid)

	caf := engine.check_schema(af_b, arrow.Spec.File, &sc.plan)
	defer engine.check_result_destroy(&caf)
	testing.expect(t, caf.valid)

	// `scan` works via universal engine dispatch on both Parquet and Arrow.
	dem, _ := tape.demand_of({{tape.All{}, tape.Name("city")}})
	defer tape.destroy(&dem)
	sdoc_pq, spq_err := engine.scan(pq_b, &dem, parquet.Spec.Parquet)
	testing.expect_value(t, spq_err, nil); defer tape.destroy(&sdoc_pq)
	a0, p0, ok0 := tape.answer({doc = &sdoc_pq}, 0, 0)
	testing.expect(t, ok0 && p0 == .Found)
	t0, _ := tape.node_text(&sdoc_pq, a0, nil)
	testing.expect_value(t, t0, "Prague")

	sdoc_af, saf_err := engine.scan(af_b, &dem, arrow.Spec.File)
	testing.expect_value(t, saf_err, nil); defer tape.destroy(&sdoc_af)
	a1, p1, ok1 := tape.answer({doc = &sdoc_af}, 0, 1)
	testing.expect(t, ok1 && p1 == .Found)
	t1, _ := tape.node_text(&sdoc_af, a1, nil)
	testing.expect_value(t, t1, "Oslo")

	// Lossless `edit_commit` refuses rewrite-only Arrow/Parquet with `.Unsupported`.
	pdoc, pberr := engine.build(pq_b, parquet.Spec.Parquet)
	testing.expect_value(t, pberr, nil); defer tape.destroy(&pdoc)
	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &pdoc), nil)
	defer edit.destroy(&ov)
	_, ec_pq := engine.edit_commit(&ov, parquet.Spec.Parquet)
	ref_pq, is_ref_pq := ec_pq.(engine.Edit_Refusal)
	testing.expect(t, is_ref_pq && ref_pq.kind == .Unsupported)

	adoc, aberr := engine.build(af_b, arrow.Spec.File)
	testing.expect_value(t, aberr, nil); defer tape.destroy(&adoc)
	ov2: edit.Overlay
	testing.expect_value(t, edit.init(&ov2, &adoc), nil)
	defer edit.destroy(&ov2)
	_, ec_af := engine.edit_commit(&ov2, arrow.Spec.File)
	ref_af, is_ref_af := ec_af.(engine.Edit_Refusal)
	testing.expect(t, is_ref_af && ref_af.kind == .Unsupported)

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

	Collect :: struct {
		out: strings.Builder,
	}
	emit_cb :: proc(ctx: rawptr, bytes: []u8) -> bool {
		c := (^Collect)(ctx)
		strings.write_bytes(&c.out, bytes)
		return true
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

	ser_col := Collect{out = strings.builder_make()}
	defer strings.builder_destroy(&ser_col.out)
	ser_res := engine.execute(&plan, &dec_ser, pq_bytes, {
		eval = eval_scanned,
		emit = {fn = emit_cb, data = &ser_col},
	})
	testing.expect_value(t, ser_res.err, engine.Exec_Error.None)
	testing.expect(t, strings.builder_len(ser_col.out) > 0)

	// Parallel scan via `engine.execute` with real `host.Pool` + `Counting_Runner`.
	cr: Counting_Runner
	crunner := make_counting(&cr, &pool.runner)
	dec_par := engine.decide(&plan, parquet.Spec.Parquet, .Single, {runner = &crunner})
	testing.expect_value(t, dec_par.kind, engine.Route_Kind.Scan)

	par_col := Collect{out = strings.builder_make()}
	defer strings.builder_destroy(&par_col.out)
	par_res := engine.execute(&plan, &dec_par, pq_bytes, {
		eval   = eval_scanned,
		emit   = {fn = emit_cb, data = &par_col},
		runner = &crunner,
	})
	testing.expect_value(t, par_res.err, engine.Exec_Error.None)
	testing.expect(t, cr.starts > 0, "engine.execute(.Scan) did not invoke parallel Parquet RowGroup runner")
	testing.expect_value(t, strings.to_string(par_col.out), strings.to_string(ser_col.out))

	// Non-zero step budget preserves serial fallback (`starts == 0`) with identical output.
	cr_step: Counting_Runner
	crunner_step := make_counting(&cr_step, &pool.runner)
	step_col := Collect{out = strings.builder_make()}
	defer strings.builder_destroy(&step_col.out)
	step_res := engine.execute(&plan, &dec_par, pq_bytes, {
		eval   = eval_scanned,
		emit   = {fn = emit_cb, data = &step_col},
		runner = &crunner_step,
		read   = {budget = {steps = 1_000_000}},
	})
	testing.expect_value(t, step_res.err, engine.Exec_Error.None)
	testing.expect_value(t, cr_step.starts, 0)
	testing.expect_value(t, strings.to_string(step_col.out), strings.to_string(ser_col.out))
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
