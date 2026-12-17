package engine_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:formats/parquet"
import "stury:formats/yaml"
import "stury:host"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:stury"
import "stury:testkit"

@(private = "file")
run_slurp_fold_session :: proc(
	t: ^testing.T,
	filter: string,
	spec: engine.Spec,
	framing: engine.Framing,
	src: []u8,
	read_opts := tape.Options{},
	budget := tape.Budget{},
	runner: ^tape.Runner = nil,
	skip_bad := false,
	on_bad: engine.Bad_Record_Proc = nil,
	bad_ctx: rawptr = nil,
	release_fn: proc(ctx: rawptr, upto: u64) = nil,
	release_ctx: rawptr = nil,
) -> (res: engine.Exec_Result, dec: engine.Decision, out: string) {
	prog, errs := jq.compile(filter)
	testing.expectf(t, len(errs) == 0, "%s: compile errs %v", filter, errs)
	defer jq.destroy_program(prog)

	plan := jq.analyze(prog, {slurp = true, materialize_each = true})
	defer jq.destroy_plan(&plan)

	s: stury.Query_Session
	stury.session_init_jq(&s, prog, &plan, {budget = budget, track_exit_status = true}, context.allocator)
	defer stury.session_destroy(&s)

	w, wok := stury.session_new_worker(&s, s.locked_alloc)
	testing.expect(t, wok)
	defer stury.session_free_worker(w)

	ropts := stury.build_route_options({
		read            = read_opts,
		budget          = budget,
		runner          = runner,
		slurp           = true,
		input_bytes     = len(src),
		avail_callbacks = stury.session_avail_callbacks(&s, &plan.contract),
	})
	dec = engine.decide(&plan.contract, spec, framing, ropts)
	if dec.kind != .Fold {
		return {}, dec, ""
	}
	sb := strings.builder_make()
	res = stury.session_execute_bytes(&s, w, &plan.contract, &dec, src, {
		read              = read_opts,
		runner            = runner,
		emit              = {fn = sb_emit, data = &sb},
		skip_bad          = skip_bad,
		on_bad_record     = on_bad,
		bad_ctx           = bad_ctx,
		release_input     = release_fn,
		release_input_ctx = release_ctx,
	})
	return res, dec, strings.to_string(sb)
}

@(test)
fold_slurp_across_formats_and_invariants :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ndjson := transmute([]u8)string(
		`{"id":0,"x":2,"s":"bad"}` + "\n" +
		`{"id":1,"x":10,"s":"ok"}` + "\n" +
		`{"id":2,"x":7,"s":"nope"}` + "\n" +
		`{"id":3,"x":1,"s":"ok"}` + "\n" +
		`{"id":4,"x":9,"s":"ok"}` + "\n",
	)
	csv_src := transmute([]u8)string(
		"id,x,s\n" +
		"0,2,bad\n" +
		"1,10,ok\n" +
		"2,7,nope\n" +
		"3,1,ok\n" +
		"4,9,ok\n",
	)

	// Build CBOR concatenated stream and Parquet table from the same 5 records.
	cbor_buf: [dynamic]u8
	defer delete(cbor_buf)
	for rec in ([5]string{
		`{"id":0,"x":2,"s":"bad"}`,
		`{"id":1,"x":10,"s":"ok"}`,
		`{"id":2,"x":7,"s":"nope"}`,
		`{"id":3,"x":1,"s":"ok"}`,
		`{"id":4,"x":9,"s":"ok"}`,
	}) {
		d, derr := json.build(transmute([]u8)rec, .Json)
		testing.expect(t, derr == nil)
		b, _, werr := engine.write(&d, cbor.Spec.Cbor)
		tape.destroy_document(&d)
		testing.expect(t, werr == nil)
		append(&cbor_buf, ..b)
		delete(b)
	}

	arr_json := transmute([]u8)string(
		`[{"id":0,"x":2,"s":"bad"},{"id":1,"x":10,"s":"ok"},{"id":2,"x":7,"s":"nope"},{"id":3,"x":1,"s":"ok"},{"id":4,"x":9,"s":"ok"}]`,
	)
	arr_doc, aderr := json.build(arr_json, .Json)
	testing.expect(t, aderr == nil)
	pq_bytes, _, pq_werr := engine.write(&arr_doc, parquet.Spec.Parquet)
	tape.destroy_document(&arr_doc)
	testing.expect(t, pq_werr == nil)
	defer delete(pq_bytes)

	// 1. NDJSON: length, first, last, .[0], .[-1], .[3], .[99], Count_If (fast + eval_pred).
	Case :: struct {
		filter: string,
		want:   string,
	}
	for c in ([?]Case{
		{`length`, "5"},
		{`map(.) | length`, "5"},
		{`[.[]] | length`, "5"},
		{`first`, `{"id":0,"x":2,"s":"bad"}`},
		{`.[0]`, `{"id":0,"x":2,"s":"bad"}`},
		{`last`, `{"id":4,"x":9,"s":"ok"}`},
		{`.[-1]`, `{"id":4,"x":9,"s":"ok"}`},
		{`.[3]`, `{"id":3,"x":1,"s":"ok"}`},
		{`.[99]`, `null`},
		{`map(select(.x > 5)) | length`, "3"},
		{`[.[] | select(.s == "ok")] | length`, "3"},
		{`map(select(.s | length > 2)) | length`, "2"},
	}) {
		res, dec, out := run_slurp_fold_session(t, c.filter, json.Spec.Json, .Lines, ndjson)
		defer delete(out)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, c.want)
	}

	// 2. JSON Concatenated, CSV, CBOR, Parquet.
	for tc in ([?]struct {
		name:    string,
		spec:    engine.Spec,
		framing: engine.Framing,
		src:     []u8,
		filter:  string,
		want:    string,
	}{
		{"json-concat length", json.Spec.Json, .Concatenated, ndjson, `length`, "5"},
		{"json-concat first", json.Spec.Json, .Concatenated, ndjson, `first`, `{"id":0,"x":2,"s":"bad"}`},
		{"json-concat last", json.Spec.Json, .Concatenated, ndjson, `last`, `{"id":4,"x":9,"s":"ok"}`},
		{"csv length", dsv.Spec.Csv, .Lines, csv_src, `length`, "5"},
		{"csv first", dsv.Spec.Csv, .Lines, csv_src, `first`, `{"id":"0","x":"2","s":"bad"}`},
		{"csv last", dsv.Spec.Csv, .Lines, csv_src, `last`, `{"id":"4","x":"9","s":"ok"}`},
		{"csv .[3]", dsv.Spec.Csv, .Lines, csv_src, `.[3]`, `{"id":"3","x":"1","s":"ok"}`},
		{"csv count_if", dsv.Spec.Csv, .Lines, csv_src, `[.[] | select(.s == "ok")] | length`, "3"},
		{"cbor length", cbor.Spec.Cbor, .Concatenated, cbor_buf[:], `length`, "5"},
		{"cbor first", cbor.Spec.Cbor, .Concatenated, cbor_buf[:], `first`, `{"id":0,"x":2,"s":"bad"}`},
		{"cbor last", cbor.Spec.Cbor, .Concatenated, cbor_buf[:], `last`, `{"id":4,"x":9,"s":"ok"}`},
		{"cbor count_if", cbor.Spec.Cbor, .Concatenated, cbor_buf[:], `map(select(.x > 5)) | length`, "3"},
		{"parquet length (O(1) metadata)", parquet.Spec.Parquet, .Elements, pq_bytes, `length`, "5"},
		{"parquet first", parquet.Spec.Parquet, .Elements, pq_bytes, `first`, `{"id":0,"x":2,"s":"bad"}`},
		{"parquet last", parquet.Spec.Parquet, .Elements, pq_bytes, `last`, `{"id":4,"x":9,"s":"ok"}`},
		{"parquet .[3]", parquet.Spec.Parquet, .Elements, pq_bytes, `.[3]`, `{"id":3,"x":1,"s":"ok"}`},
		{"parquet count_if", parquet.Spec.Parquet, .Elements, pq_bytes, `map(select(.x > 5)) | length`, "3"},
	}) {
		res, dec, out := run_slurp_fold_session(t, tc.filter, tc.spec, tc.framing, tc.src)
		defer delete(out)
		testing.expectf(t, dec.kind == .Fold, "%s: expected Fold got %v", tc.name, dec.kind)
		testing.expectf(t, res.err == .None, "%s: expected err=None got %v", tc.name, res.err)
		testing.expectf(t, out == tc.want, "%s: expected %q got %q", tc.name, tc.want, out)
	}

	// 3. Strict RFC 8259 invariant: invalid trailing JSON on `-s first`, `-s .[0]`, `-s length`, `-s Count_If`
	//    MUST emit 0 bytes and return `.Read_Error`.
	bad_tail := transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n{bad\n")
	for f in ([4]string{`first`, `.[0]`, `length`, `map(select(.a > 0)) | length`}) {
		res, dec, out := run_slurp_fold_session(t, f, json.Spec.Json, .Lines, bad_tail)
		defer delete(out)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)
		testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
		testing.expect_value(t, len(out), 0)
	}

	// 4. Empty input: `first` -> `null`, `length` -> `0`.
	{
		res_f, dec_f, out_f := run_slurp_fold_session(t, `first`, json.Spec.Json, .Lines, nil)
		defer delete(out_f)
		testing.expect_value(t, dec_f.kind, engine.Route_Kind.Fold)
		testing.expect_value(t, res_f.err, engine.Exec_Error.None)
		testing.expect_value(t, out_f, "null")

		res_l, dec_l, out_l := run_slurp_fold_session(t, `length`, json.Spec.Json, .Lines, nil)
		defer delete(out_l)
		testing.expect_value(t, dec_l.kind, engine.Route_Kind.Fold)
		testing.expect_value(t, res_l.err, engine.Exec_Error.None)
		testing.expect_value(t, out_l, "0")
	}

	// 5. Count_If type error returns `.Tainted` with 0 bytes emitted in slurp mode (so caller falls back cleanly).
	{
		mixed := transmute([]u8)string("{\"x\":10}\n123\n")
		res, dec, out := run_slurp_fold_session(t, `map(select(.x > 5)) | length`, json.Spec.Json, .Lines, mixed)
		defer delete(out)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)
		testing.expect_value(t, res.err, engine.Exec_Error.Tainted)
		testing.expect_value(t, len(out), 0)
	}

	// 6. `--dups refuse` and `--max-steps` (`budget.steps > 0`) decline `.Fold`.
	{
		_, dec_dup, out_dup := run_slurp_fold_session(t, `length`, json.Spec.Json, .Lines, ndjson, read_opts = {dups = .Refuse})
		defer delete(out_dup)
		testing.expect(t, dec_dup.kind != .Fold)

		_, dec_steps, out_steps := run_slurp_fold_session(t, `length`, json.Spec.Json, .Lines, ndjson, budget = {steps = 100})
		defer delete(out_steps)
		testing.expect(t, dec_steps.kind != .Fold)
	}
}

@(test)
fold_single_doc_array_prefix_and_non_array_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for tc in ([?]struct {
		filter: string,
		src:    string,
		want:   string,
	}{
		{`length`, `[1,2,3,4]`, "4"},
		{`length`, `[]`, "0"},
		{`length`, `"abc"`, "3"},
		{`length`, `{"a":1,"b":2}`, "2"},
		{`length`, `null`, "0"},
		{`.items | length`, `{"items":[10,20,30]}`, "3"},
		{`.items | length`, `{"items":[]}`, "0"},
		{`.items | length`, `{"items":"hello"}`, "5"},
		{`.items | length`, `{}`, "0"},
		{`map(select(.x > 5)) | length`, `[{"x":1},{"x":6},{"x":9}]`, "2"},
		{`[.items[] | select(.s == "ok")] | length`, `{"items":[{"s":"ok"},{"s":"no"},{"s":"ok"}]}`, "2"},
		{`map(select(true, true)) | length`, `[1,2,3]`, "6"},
	}) {
		prog, errs := stury.jq_compile(tc.filter)
		testing.expectf(t, len(errs) == 0, "%s: compile errs %v", tc.filter, errs)
		defer stury.jq_destroy(prog)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		qres := stury.jq_run(prog, transmute([]u8)tc.src, json.Spec.Json, sb_emit, &sb)
		defer stury.query_result_destroy(&qres)
		testing.expectf(t, qres.err == .None, "%s on %s: err=%v msg=%s", tc.filter, tc.src, qres.err, qres.message)
		testing.expectf(t, strings.to_string(sb) == tc.want, "%s on %s: expected %q got %q", tc.filter, tc.src, tc.want, strings.to_string(sb))
	}

	// Explain & pin JSON roundtrip for `.Fold`, plus thread-equivalence with `.Spine_Parallel`.
	{
		p, errs := jq.compile(`length`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(p)
		plan := jq.analyze(p)
		defer jq.destroy_plan(&plan)

		dec := engine.decide(&plan.contract, json.Spec.Json, .Single, {avail_callbacks = {.Specified, .Emit_Total}})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)
		exp_txt := engine.explain(&plan.contract, &dec)
		defer delete(exp_txt)
		testing.expect(t, strings.contains(exp_txt, "route: fold (hint=fold"))
		testing.expect(t, strings.contains(exp_txt, "hint fold (count):"))

		pin_json := engine.explain_pin_json(&dec)
		defer delete(pin_json)
		pin, pok := engine.parse_plan_pin_json(pin_json)
		defer engine.destroy_plan_pin(&pin)
		testing.expect(t, pok)
		testing.expect_value(t, pin.route, "fold")
		testing.expect_value(t, pin.hint, "fold")

		spine_pin := engine.Plan_Pin{route = "spine_parallel", framing = "single", parallel = true, hint = "spine_split", demand_kind = pin.demand_kind, format = "json"}
		testing.expect(t, engine.compare_plan_pin(spine_pin, pin, ignore_parallel = true))
	}
}

@(test)
fold_sql_count_star_ndjson_csv_parquet :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ndjson := transmute([]u8)string(
		`{"id":1,"status":"ok"}` + "\n" +
		`{"id":2,"status":"err"}` + "\n" +
		`{"id":3,"status":"ok"}` + "\n" +
		`{"id":4,"status":"warn"}` + "\n",
	)
	csv_src := transmute([]u8)string(
		"id,status\n" +
		"1,ok\n" +
		"2,err\n" +
		"3,ok\n" +
		"4,warn\n",
	)
	arr_json := transmute([]u8)string(
		`[{"id":1,"status":"ok"},{"id":2,"status":"err"},{"id":3,"status":"ok"},{"id":4,"status":"warn"}]`,
	)
	arr_doc, aderr := json.build(arr_json, .Json)
	testing.expect(t, aderr == nil)
	pq_bytes, _, pq_werr := engine.write(&arr_doc, parquet.Spec.Parquet)
	tape.destroy_document(&arr_doc)
	testing.expect(t, pq_werr == nil)
	defer delete(pq_bytes)

	for tc in ([?]struct {
		name:    string,
		query:   string,
		spec:    engine.Spec,
		framing: engine.Framing,
		src:     []u8,
		want:    string,
	}{
		{"ndjson count(*)", `SELECT COUNT(*) AS n FROM _`, json.Spec.Json, .Lines, ndjson, `{"n":4}`},
		{"csv count(*)", `SELECT COUNT(*) AS n FROM _`, dsv.Spec.Csv, .Lines, csv_src, `{"n":4}`},
		{"parquet count(*)", `SELECT COUNT(*) AS n FROM _`, parquet.Spec.Parquet, .Elements, pq_bytes, `{"n":4}`},
		{"ndjson count(*) where eq", `SELECT COUNT(*) AS n FROM _ WHERE status = 'ok'`, json.Spec.Json, .Lines, ndjson, `{"n":2}`},
		{"csv count(*) where eq", `SELECT COUNT(*) AS n FROM _ WHERE status = 'ok'`, dsv.Spec.Csv, .Lines, csv_src, `{"n":2}`},
		{"parquet count(*) where eq", `SELECT COUNT(*) AS n FROM _ WHERE status = 'ok'`, parquet.Spec.Parquet, .Elements, pq_bytes, `{"n":2}`},
		{"ndjson count(*) where eval_pred", `SELECT COUNT(*) AS n FROM _ WHERE LENGTH(status) > 2`, json.Spec.Json, .Lines, ndjson, `{"n":2}`},
		{"ndjson empty count(*)", `SELECT COUNT(*) AS n FROM _`, json.Spec.Json, .Lines, nil, `{"n":0}`},
	}) {
		prog, cerr := stury.sql_compile(tc.query)
		testing.expectf(t, cerr.kind == .None, "%s: compile err %v", tc.name, cerr)
		defer stury.sql_destroy(prog)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		qres := stury.sql_eval(prog, tc.src, tc.spec, sb_emit, &sb, {framing = tc.framing})
		defer stury.query_result_destroy(&qres)
		testing.expectf(t, qres.err == .None, "%s: err=%v msg=%s", tc.name, qres.err, qres.message)
		testing.expectf(t, strings.to_string(sb) == tc.want, "%s: expected %q got %q", tc.name, tc.want, strings.to_string(sb))
	}
}

@(test)
fold_parallel_count_and_count_if :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	min_bytes := max(int(engine.RECORDS_PARALLEL_FROM) + 64 * 1024, 320 * 1024)

	// Build >320 KiB NDJSON (`.Lines`), leading-BOM NDJSON, and `--seq` (`.Seq`) streams.
	nd_sb := strings.builder_make()
	defer strings.builder_destroy(&nd_sb)
	seq_sb := strings.builder_make()
	defer strings.builder_destroy(&seq_sb)
	csv_sb := strings.builder_make()
	defer strings.builder_destroy(&csv_sb)
	strings.write_string(&csv_sb, "id,x,s\n")

	total_recs := 0
	for strings.builder_len(nd_sb) < min_bytes {
		x := total_recs % 10
		s := "alpha" if (total_recs % 3 == 0) else "ok"
		fmt.sbprintf(&nd_sb, "{{\"id\":%d,\"x\":%d,\"s\":\"%s\",\"pad\":\"0123456789abcdef0123456789\"}}\n", total_recs, x, s)
		fmt.sbprintf(&seq_sb, "\x1e{{\"id\":%d,\"x\":%d,\"s\":\"%s\",\"pad\":\"0123456789abcdef0123456789\"}}\n", total_recs, x, s)
		fmt.sbprintf(&csv_sb, "%d,%d,%s\n", total_recs, x, s)
		total_recs += 1
	}
	nd_bytes := transmute([]u8)strings.to_string(nd_sb)
	seq_bytes := transmute([]u8)strings.to_string(seq_sb)
	csv_bytes := transmute([]u8)strings.to_string(csv_sb)

	bom_nd := make([]u8, 3 + len(nd_bytes))
	defer delete(bom_nd)
	bom_nd[0], bom_nd[1], bom_nd[2] = 0xEF, 0xBB, 0xBF
	copy(bom_nd[3:], nd_bytes)

	// 1. Parallel vs serial exact parity for `.Count`, `.Count_If` (fast pred), and `.Count_If` (complex pred)
	//    across NDJSON, leading-BOM NDJSON, and `.Seq`; CSV stays `parallel=false`.
	for f in ([3]string{`length`, `map(select(.x > 5)) | length`, `map(select(.s | length > 2)) | length`}) {
		for tc in ([?]struct {
			name:    string,
			framing: engine.Framing,
			src:     []u8,
		}{
			{"ndjson", .Lines, nd_bytes},
			{"ndjson-bom", .Lines, bom_nd},
			{"seq", .Seq, seq_bytes},
		}) {
			s_res, s_dec, s_out := run_slurp_fold_session(t, f, json.Spec.Json, tc.framing, tc.src)
			defer delete(s_out)
			p_res, p_dec, p_out := run_slurp_fold_session(t, f, json.Spec.Json, tc.framing, tc.src, runner = runner)
			defer delete(p_out)

			testing.expectf(t, s_dec.kind == .Fold && !s_dec.parallel, "%s %s: serial dec=%v", tc.name, f, s_dec)
			testing.expectf(t, p_dec.kind == .Fold && p_dec.parallel, "%s %s: parallel dec=%v", tc.name, f, p_dec)
			testing.expectf(t, s_res.err == .None && p_res.err == .None, "%s %s: s=%v p=%v", tc.name, f, s_res.err, p_res.err)
			testing.expectf(t, p_out == s_out, "%s %s: par=%q ser=%q", tc.name, f, p_out, s_out)
			testing.expect_value(t, p_res.records, s_res.records)
		}

		// CSV `.Lines` stays `parallel=false` so `--explain` stays honest.
		c_res, c_dec, c_out := run_slurp_fold_session(t, f, dsv.Spec.Csv, .Lines, csv_bytes, runner = runner)
		defer delete(c_out)
		testing.expect_value(t, c_dec.kind, engine.Route_Kind.Fold)
		testing.expect(t, !c_dec.parallel, "CSV fold must not mark parallel=true")
		testing.expect_value(t, c_res.err, engine.Exec_Error.None)
	}

	// 2. SQL `SELECT COUNT(*)` and `SELECT COUNT(*) WHERE ...` (fast + eval_pred) parallel == serial on >320 KiB NDJSON.
	for q in ([3]string{
		`SELECT COUNT(*) AS n FROM _`,
		`SELECT COUNT(*) AS n FROM _ WHERE x > 5`,
		`SELECT COUNT(*) AS n FROM _ WHERE LENGTH(s) > 2`,
	}) {
		prog, cerr := stury.sql_compile(q)
		testing.expectf(t, cerr.kind == .None, "%s: compile err %v", q, cerr)
		defer stury.sql_destroy(prog)

		sb_s := strings.builder_make()
		defer strings.builder_destroy(&sb_s)
		r_s := stury.sql_eval(prog, nd_bytes, json.Spec.Json, sb_emit, &sb_s, {framing = .Lines})
		defer stury.query_result_destroy(&r_s)

		sb_p := strings.builder_make()
		defer strings.builder_destroy(&sb_p)
		r_p := stury.sql_eval(prog, nd_bytes, json.Spec.Json, sb_emit, &sb_p, {framing = .Lines, read = {runner = runner}})
		defer stury.query_result_destroy(&r_p)

		testing.expectf(t, r_s.err == .None && r_p.err == .None, "%s: ser=%v par=%v", q, r_s.err, r_p.err)
		testing.expectf(t, strings.to_string(sb_p) == strings.to_string(sb_s), "%s: par=%q ser=%q", q, strings.to_string(sb_p), strings.to_string(sb_s))
	}

	// 3. Mid-file UTF-8 BOM rejection past chunk 0: exact byte offset matches serial for `.Count` & `.Count_If`.
	{
		mid_sb := strings.builder_make()
		defer strings.builder_destroy(&mid_sb)
		inserted := false
		for i := 0; strings.builder_len(mid_sb) < min_bytes; i += 1 {
			if !inserted && strings.builder_len(mid_sb) > min_bytes / 2 {
				strings.write_string(&mid_sb, "\xEF\xBB\xBF{\"id\":1,\"x\":9,\"s\":\"ok\"}\n")
				inserted = true
			}
			fmt.sbprintf(&mid_sb, "{{\"id\":%d,\"x\":%d,\"s\":\"ok\",\"pad\":\"0123456789abcdef0123456789\"}}\n", i, i % 10)
		}
		mid_bytes := transmute([]u8)strings.to_string(mid_sb)
		for f in ([2]string{`length`, `map(select(.x > 5)) | length`}) {
			s_res, _, s_out := run_slurp_fold_session(t, f, json.Spec.Json, .Lines, mid_bytes)
			defer delete(s_out)
			p_res, p_dec, p_out := run_slurp_fold_session(t, f, json.Spec.Json, .Lines, mid_bytes, runner = runner)
			defer delete(p_out)

			testing.expect(t, p_dec.parallel)
			testing.expect_value(t, s_res.err, engine.Exec_Error.Read_Error)
			testing.expect_value(t, p_res.err, engine.Exec_Error.Read_Error)
			testing.expect_value(t, len(p_out), 0)
			sf, sok := s_res.read_err.(tape.Fault)
			pf, pok := p_res.read_err.(tape.Fault)
			testing.expect(t, sok && pok)
			testing.expect_value(t, pf.at, sf.at)
		}
	}

	// 4. Earliest error offset determinism: two syntax errors in distinct chunks -> earlier error always wins.
	{
		err_nd := strings.builder_make()
		defer strings.builder_destroy(&err_nd)
		err_seq := strings.builder_make()
		defer strings.builder_destroy(&err_seq)
		e1_done, e2_done := false, false
		for i := 0; strings.builder_len(err_nd) < min_bytes + 64 * 1024; i += 1 {
			cur := strings.builder_len(err_nd)
			if !e1_done && cur > 96 * 1024 {
				strings.write_string(&err_nd, "{bad_first\n")
				strings.write_string(&err_seq, "\x1e{bad_first\n")
				e1_done = true
			} else if !e2_done && cur > 260 * 1024 {
				strings.write_string(&err_nd, "{bad_second\n")
				strings.write_string(&err_seq, "\x1e{bad_second\n")
				e2_done = true
			} else {
				fmt.sbprintf(&err_nd, "{{\"id\":%d,\"x\":%d,\"s\":\"ok\",\"pad\":\"0123456789abcdef0123456789\"}}\n", i, i % 10)
				fmt.sbprintf(&err_seq, "\x1e{{\"id\":%d,\"x\":%d,\"s\":\"ok\",\"pad\":\"0123456789abcdef0123456789\"}}\n", i, i % 10)
			}
		}
		for tc in ([?]struct {
			framing: engine.Framing,
			src:     []u8,
		}{
			{.Lines, transmute([]u8)strings.to_string(err_nd)},
			{.Seq, transmute([]u8)strings.to_string(err_seq)},
		}) {
			for f in ([2]string{`length`, `map(select(.x > 5)) | length`}) {
				s_res, _, s_out := run_slurp_fold_session(t, f, json.Spec.Json, tc.framing, tc.src)
				defer delete(s_out)
				p_res, p_dec, p_out := run_slurp_fold_session(t, f, json.Spec.Json, tc.framing, tc.src, runner = runner)
				defer delete(p_out)

				testing.expect(t, p_dec.parallel)
				testing.expect_value(t, s_res.err, engine.Exec_Error.Read_Error)
				testing.expect_value(t, p_res.err, engine.Exec_Error.Read_Error)
				testing.expect_value(t, len(p_out), 0)
				sf, sok := s_res.read_err.(tape.Fault)
				pf, pok := p_res.read_err.(tape.Fault)
				testing.expect(t, sok && pok)
				testing.expect_value(t, pf.at, sf.at)
			}
		}

		// With `skip_bad = true`: `.Count` invokes `on_bad_record` in strict source order;
		// `.Count_If` without `on_bad_record` skips bad records identically in serial and parallel.
		Bad_Log :: struct {
			offs: [dynamic]u64,
		}
		record_bad_cb :: proc(ctx: rawptr, bad: tape.Bad_Record) -> bool {
			bl := (^Bad_Log)(ctx)
			append(&bl.offs, bad.lo)
			return true
		}
		err_nd_bytes := transmute([]u8)strings.to_string(err_nd)
		{
			s_log, p_log: Bad_Log
			defer delete(s_log.offs)
			defer delete(p_log.offs)
			s_res, _, s_out := run_slurp_fold_session(t, `length`, json.Spec.Json, .Lines, err_nd_bytes, skip_bad = true, on_bad = record_bad_cb, bad_ctx = &s_log)
			defer delete(s_out)
			p_res, p_dec, p_out := run_slurp_fold_session(t, `length`, json.Spec.Json, .Lines, err_nd_bytes, runner = runner, skip_bad = true, on_bad = record_bad_cb, bad_ctx = &p_log)
			defer delete(p_out)

			testing.expect(t, p_dec.parallel)
			testing.expect_value(t, s_res.err, engine.Exec_Error.None)
			testing.expect_value(t, p_res.err, engine.Exec_Error.None)
			testing.expect_value(t, p_out, s_out)
			testing.expect_value(t, p_res.bad_records, u64(2))
			testing.expect_value(t, p_res.records, s_res.records)
			testing.expect_value(t, len(p_log.offs), len(s_log.offs))
			for idx in 0 ..< min(len(p_log.offs), len(s_log.offs)) {
				testing.expect_value(t, p_log.offs[idx], s_log.offs[idx])
			}
		}
		{
			s_res, _, s_out := run_slurp_fold_session(t, `map(select(.x > 5)) | length`, json.Spec.Json, .Lines, err_nd_bytes, skip_bad = true)
			defer delete(s_out)
			p_res, p_dec, p_out := run_slurp_fold_session(t, `map(select(.x > 5)) | length`, json.Spec.Json, .Lines, err_nd_bytes, runner = runner, skip_bad = true)
			defer delete(p_out)

			testing.expect(t, p_dec.parallel)
			testing.expect_value(t, s_res.err, engine.Exec_Error.None)
			testing.expect_value(t, p_res.err, engine.Exec_Error.None)
			testing.expect_value(t, p_out, s_out)
			testing.expect_value(t, p_res.bad_records, u64(2))
			testing.expect_value(t, p_res.records, s_res.records)
		}
	}

	// 5. `Count_If` late-chunk `wrong_kind` fallback keeps mmap/release intact (0 releases) and falls back cleanly.
	{
		mix_sb := strings.builder_make()
		defer strings.builder_destroy(&mix_sb)
		for i := 0; strings.builder_len(mix_sb) < min_bytes; i += 1 {
			fmt.sbprintf(&mix_sb, "{{\"id\":%d,\"x\":%d,\"s\":\"ok\",\"pad\":\"0123456789abcdef0123456789\"}}\n", i, i % 10)
		}
		strings.write_string(&mix_sb, "123\n")
		mix_bytes := transmute([]u8)strings.to_string(mix_sb)

		rel_calls := 0
		rel_fn :: proc(ctx: rawptr, _: u64) {
			(^int)(ctx)^ += 1
		}
		p_res, p_dec, p_out := run_slurp_fold_session(t, `map(select(.x > 5)) | length`, json.Spec.Json, .Lines, mix_bytes, runner = runner, release_fn = rel_fn, release_ctx = &rel_calls)
		defer delete(p_out)
		testing.expect(t, p_dec.kind == .Fold && p_dec.parallel)
		testing.expect_value(t, p_res.err, engine.Exec_Error.Tainted)
		testing.expect_value(t, len(p_out), 0)
		testing.expect_value(t, rel_calls, 0)

		// Non-slurp SQL `SELECT COUNT(*) FROM _ WHERE x > 5` with late-chunk `wrong_kind` falls back cleanly
		// to whole records (both strict mode error and permissive mode count match serial 100%).
		for perm in ([2]bool{false, true}) {
			prog, cerr := stury.sql_compile(`SELECT COUNT(*) AS n FROM _ WHERE x > 5`, {permissive = perm})
			testing.expect(t, cerr.kind == .None)
			defer stury.sql_destroy(prog)
			sb_s := strings.builder_make()
			defer strings.builder_destroy(&sb_s)
			r_s := stury.sql_eval(prog, mix_bytes, json.Spec.Json, sb_emit, &sb_s, {framing = .Lines})
			defer stury.query_result_destroy(&r_s)
			sb_p := strings.builder_make()
			defer strings.builder_destroy(&sb_p)
			r_p := stury.sql_eval(prog, mix_bytes, json.Spec.Json, sb_emit, &sb_p, {framing = .Lines, read = {runner = runner}})
			defer stury.query_result_destroy(&r_p)
			if perm {
				testing.expect_value(t, r_s.err, stury.Query_Error.None)
				testing.expect_value(t, r_p.err, stury.Query_Error.None)
				testing.expect_value(t, strings.to_string(sb_p), strings.to_string(sb_s))
			} else {
				testing.expect_value(t, r_s.err, stury.Query_Error.Failed)
				testing.expect_value(t, r_p.err, stury.Query_Error.Failed)
			}
		}
	}
}

@(test)
fold_regressions_multifile_dups_and_bad_callbacks :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `slurp` with `file_count > 1` must route to `.Whole` (`.Slurp_Whole`), not `.Fold`.
	{
		prog, errs := jq.compile(`length`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog, {slurp = true, materialize_each = true})
		defer jq.destroy_plan(&plan)

		dec1 := engine.decide(&plan.contract, json.Spec.Json, .Lines, {slurp = true, file_count = 1})
		testing.expect_value(t, dec1.kind, engine.Route_Kind.Fold)

		dec2 := engine.decide(&plan.contract, json.Spec.Json, .Lines, {slurp = true, file_count = 2})
		testing.expect_value(t, dec2.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, dec2.primary_why, engine.Route_Why.Slurp_Whole)
	}

	// 2. `.Members` with `dups == .First` rejects `.First`/`.Last`/`.Index` fold;
	//    YAML `--dups first` `-s first` falls back (`.Tainted`, 0 bytes) instead of losing first-key semantics;
	//    YAML default dups `-s first`/`last` succeeds via `.Fold` without copying `src`.
	{
		prog, errs := jq.compile(`first`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog, {slurp = true, materialize_each = true})
		defer jq.destroy_plan(&plan)

		dec_mem := engine.decide(&plan.contract, json.Spec.Json, .Members, {slurp = true, dups = .First})
		testing.expect(t, dec_mem.kind != .Fold, ".Members with dups=.First must not route select to .Fold")

		yaml_dups := transmute([]u8)string("a: 1\na: 2\n---\na: 3\n")
		res_first, dec_y, out_first := run_slurp_fold_session(t, `first`, yaml.Spec.Yaml_1_2, .Concatenated, yaml_dups, read_opts = {dups = .First})
		defer delete(out_first)
		testing.expect_value(t, dec_y.kind, engine.Route_Kind.Fold)
		testing.expect_value(t, res_first.err, engine.Exec_Error.Tainted)
		testing.expect_value(t, len(out_first), 0)

		// Verify whole build of the same YAML with `.First` preserves `a: 1` (not `a: 2`),
		// and default-dups YAML `-s first` / `-s last` works cleanly through `.Fold`.
		ydoc, yerr := engine.build(yaml_dups[:9], yaml.Spec.Yaml_1_2, {dups = .First})
		testing.expect(t, yerr == nil)
		defer tape.destroy_document(&ydoc)
		yjson, _, ywerr := engine.write(&ydoc, json.Spec.Json)
		testing.expect(t, ywerr == nil)
		defer delete(yjson)
		testing.expect_value(t, string(yjson), `{"a":1}`)

		res_def, dec_def, out_def := run_slurp_fold_session(t, `last`, yaml.Spec.Yaml_1_2, .Concatenated, yaml_dups)
		defer delete(out_def)
		testing.expect_value(t, dec_def.kind, engine.Route_Kind.Fold)
		testing.expect_value(t, res_def.err, engine.Exec_Error.None)
		testing.expect_value(t, out_def, `{"a":3}`)
	}

	// 3. `.Count_If` with `on_bad_record != nil` + bad record + `wrong_kind`:
	//    - Non-slurp SQL falls back before scanning so `on_bad_record` fires ONLY ONCE (never twice).
	//    - Slurp jq returns `.Tainted` with 0 callbacks fired so caller fallback reports bad records once.
	{
		bad_and_wrong := transmute([]u8)string("{\"x\":10}\n{bad\n{\"x\":2}\n123\n{\"x\":8}\n")
		count_bad_cb :: proc(ctx: rawptr, _: tape.Bad_Record) -> bool {
			(^int)(ctx)^ += 1
			return true
		}

		// Non-slurp SQL via `session_execute_bytes` with `dec.kind == .Fold`:
		// `{bad` is a bad record and `123` triggers `wrong_kind` fallback; `on_bad_record` must fire only once.
		sql_prog, cerr := stury.sql_compile(`SELECT COUNT(*) AS n FROM _ WHERE x > 5`)
		testing.expect(t, cerr.kind == .None)
		defer stury.sql_destroy(sql_prog)

		s: stury.Query_Session
		stury.session_init_sql(&s, sql_prog, {}, context.allocator)
		defer stury.session_destroy(&s)
		w, wok := stury.session_new_worker(&s, s.locked_alloc)
		testing.expect(t, wok)
		defer stury.session_free_worker(w)
		w.sql_framed = true

		sql_plan := stury.sql_plan_for_framing(sql_prog, true)
		ropts := stury.build_route_options({
			input_bytes     = len(bad_and_wrong),
			avail_callbacks = stury.session_avail_callbacks(&s, sql_plan),
		})
		dec := engine.decide(sql_plan, json.Spec.Json, .Lines, ropts)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)

		bad_calls := 0
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		res := stury.session_execute_bytes(&s, w, sql_plan, &dec, bad_and_wrong, {
			emit          = {fn = sb_emit, data = &sb},
			skip_bad      = true,
			on_bad_record = count_bad_cb,
			bad_ctx       = &bad_calls,
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Failed)
		testing.expect_value(t, bad_calls, 1)

		// Slurp jq with `on_bad_record`: returns `.Tainted` with 0 callbacks fired.
		slurp_bad_calls := 0
		sres, sdec, sout := run_slurp_fold_session(t, `map(select(.x > 5)) | length`, json.Spec.Json, .Lines, bad_and_wrong, skip_bad = true, on_bad = count_bad_cb, bad_ctx = &slurp_bad_calls)
		defer delete(sout)
		testing.expect_value(t, sdec.kind, engine.Route_Kind.Fold)
		testing.expect_value(t, sres.err, engine.Exec_Error.Tainted)
		testing.expect_value(t, len(sout), 0)
		testing.expect_value(t, slurp_bad_calls, 0)
	}

	// 4. `execute_files_parallel` rebinds `eval_each_ctx` to per-file worker ctx (TSan-clean).
	{
		pool: host.Pool
		testing.expect(t, host.pool_init(&pool, 4) == nil)
		defer host.pool_destroy(&pool)

		prog, errs := jq.compile(`.[0]`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog, {materialize_each = true})
		defer jq.destroy_plan(&plan)

		s: stury.Query_Session
		stury.session_init_jq(&s, prog, &plan, {}, context.allocator)
		defer stury.session_destroy(&s)
		w, wok := stury.session_new_worker(&s, s.locked_alloc)
		testing.expect(t, wok)
		defer stury.session_free_worker(w)

		files := [4]engine.File_Input{
			{path = "a.json", src = transmute([]u8)string(`[10,20]`), spec = json.Spec.Json, framing = .Single},
			{path = "b.json", src = transmute([]u8)string(`[30,40]`), spec = json.Spec.Json, framing = .Single},
			{path = "c.json", src = transmute([]u8)string(`[50,60]`), spec = json.Spec.Json, framing = .Single},
			{path = "d.json", src = transmute([]u8)string(`[70,80]`), spec = json.Spec.Json, framing = .Single},
		}
		ropts := stury.build_route_options({
			runner          = &pool.runner,
			file_count      = len(files),
			avail_callbacks = stury.session_avail_callbacks(&s, &plan.contract),
		})
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		res := stury.session_execute_files(&s, w, &plan.contract, files[:], ropts, {
			runner = &pool.runner,
			emit   = {fn = sb_emit, data = &sb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, strings.to_string(sb), "10305070")
	}
}
