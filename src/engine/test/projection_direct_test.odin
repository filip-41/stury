package engine_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:host"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:testkit"

// `.Projection_Direct` deferred CSV header, `tape.Index` headers,
// JSON5 / `.Non_Finite` normalization & refusal, and TSV `\0` NUL escaping.
@(test)
projection_direct_headers_json5_non_finite_and_tsv_nul :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Malformed / empty input must never emit a stray CSV/TSV header.
	{
		prog, _ := jq.compile(`{who: .name, years: .age}`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec_json := engine.decide(&plan.contract, json.Spec.Json, .Single)
		lb1 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb1)
		r1 := engine.execute(&plan.contract, &dec_json, transmute([]u8)string(`{broken`), {
			direct_out        = .Csv,
			direct_csv_header = true,
			emit              = {fn = lines_emit, data = &lb1},
		})
		testing.expect_value(t, r1.err, engine.Exec_Error.Read_Error)
		testing.expect_value(t, len(lb1.lines), 0)

		dec_csv := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines)
		lb2 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb2)
		r2 := engine.execute(&plan.contract, &dec_csv, transmute([]u8)string("name,age\n"), {
			direct_out        = .Csv,
			direct_csv_header = true,
			emit              = {fn = lines_emit, data = &lb2},
		})
		testing.expect_value(t, r2.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb2.lines), 0)
	}

	// 2. Array projection (`[.[0], .[2]]`) emits headerless CSV rows even when `direct_csv_header` is set.
	{
		prog, _ := jq.compile(`[.[0], .[2]]`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, transmute([]u8)string(`[10, 20, 30]`), {
			direct_out        = .Csv,
			direct_csv_header = true,
			emit              = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect_value(t, lb.lines[0], "10,30")
	}

	// 3. JSON5 finite numbers normalize in both JSON and CSV; non-finite `NaN`/`Infinity` fail cleanly
	// in strict JSON & CSV before emitting any CSV header.
	{
		prog, _ := jq.compile(`{x: .x, y: .y}`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		j5_dec := engine.decide(&plan.contract, json.Spec.Json5, .Single)
		j5_src := transmute([]u8)string(`{x: 0x10, y: .5}`)

		lb_json := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_json)
		r_j := engine.execute(&plan.contract, &j5_dec, j5_src, {
			direct_out = .Json,
			emit       = {fn = lines_emit, data = &lb_json},
		})
		testing.expect_value(t, r_j.err, engine.Exec_Error.None)
		testing.expect_value(t, lb_json.lines[0], `{"x":16,"y":0.5}`)

		lb_csv := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_csv)
		r_c := engine.execute(&plan.contract, &j5_dec, j5_src, {
			direct_out        = .Csv,
			direct_csv_header = true,
			emit              = {fn = lines_emit, data = &lb_csv},
		})
		testing.expect_value(t, r_c.err, engine.Exec_Error.None)
		testing.expect_value(t, lb_csv.lines[0], "x,y")
		testing.expect_value(t, lb_csv.lines[1], "16,0.5")

		// Tolerant `.Non_Finite` (`NaN`) in `.Json` must not pass raw fast path into strict JSON or CSV.
		j_dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		nan_src := transmute([]u8)string(`{"x":NaN,"y":1}`)

		lb_nan_json := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_nan_json)
		r_nj := engine.execute(&plan.contract, &j_dec, nan_src, {
			direct_out = .Json,
			read       = {tolerate = {.Non_Finite}},
			emit       = {fn = lines_emit, data = &lb_nan_json},
		})
		testing.expect_value(t, r_nj.err, engine.Exec_Error.Write_Error)
		testing.expect_value(t, len(lb_nan_json.lines), 0)

		lb_nan_csv := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_nan_csv)
		r_nc := engine.execute(&plan.contract, &j_dec, nan_src, {
			direct_out        = .Csv,
			direct_csv_header = true,
			read              = {tolerate = {.Non_Finite}},
			emit              = {fn = lines_emit, data = &lb_nan_csv},
		})
		testing.expect_value(t, r_nc.err, engine.Exec_Error.Write_Error)
		testing.expect_value(t, len(lb_nan_csv.lines), 0)
	}

	// 4. TSV escapes `\0` NUL byte cleanly.
	{
		prog, _ := jq.compile(`{s: .s}`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)

		src := transmute([]u8)string(`{"s":"a\u0000b"}`)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, src, {
			direct_out = .Tsv,
			emit       = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, lb.lines[0], `a\0b`)
	}
}

@(test)
projection_direct_dsv_laws_and_exit_status :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	run_proj :: proc(
		t: ^testing.T,
		expr: string,
		src: string,
		spec: engine.Spec,
		framing: engine.Framing,
		out_mode: engine.Direct_Output,
		header: bool,
		read_opts := tape.Options{},
		r: ^tape.Runner = nil,
	) -> (
		string,
		engine.Exec_Result,
	) {
		prog, _ := jq.compile(expr)
		defer jq.destroy_program(prog)
		pl := jq.analyze(prog)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, spec, framing, {runner = r, input_bytes = len(src), dups = read_opts.dups})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		sink := Byte_Sink{alloc = context.allocator}
		res := engine.execute(&pl.contract, &dec, transmute([]u8)src, {
			direct_out        = out_mode,
			direct_csv_header = header,
			direct_append_nl  = true,
			coalesce_emit     = true,
			read              = read_opts,
			runner            = r,
			emit              = {fn = byte_sink_emit, data = &sink},
		})
		return string(sink.buf[:]), res
	}

	// 1. Header rules: only `.Object` emits a CSV/TSV header; `.Single`, `.Array`, and `.Stream` never do.
	{
		src := "{\"id\":1,\"msg\":\"hi\"}\n"
		o1, r1 := run_proj(t, `.id`, src, json.Spec.Json, .Lines, .Csv, true)
		defer delete(o1)
		testing.expectf(t, r1.err == .None && o1 == "1\n", "single: %v %q", r1.err, o1)

		o2, r2 := run_proj(t, `[.msg, .id]`, src, json.Spec.Json, .Lines, .Csv, true)
		defer delete(o2)
		testing.expectf(t, r2.err == .None && o2 == "hi,1\n", "array: %v %q", r2.err, o2)

		o3, r3 := run_proj(t, `.id, .msg`, src, json.Spec.Json, .Lines, .Csv, true)
		defer delete(o3)
		testing.expectf(t, r3.err == .None && o3 == "1\nhi\n", "stream csv: %v %q", r3.err, o3)

		o4, r4 := run_proj(t, `{id, m: .msg}`, src, json.Spec.Json, .Lines, .Csv, true)
		defer delete(o4)
		testing.expectf(t, r4.err == .None && o4 == "id,m\n1,hi\n", "object csv: %v %q", r4.err, o4)
	}

	// 2. `.Stream` emits field 0 before failing on lone-null field 1; lone-null `{id}` fails with no header.
	{
		o_st, r_st := run_proj(t, `.id, .msg`, "{\"id\":1,\"msg\":null}\n", json.Spec.Json, .Lines, .Csv, true)
		defer delete(o_st)
		ref_st, ok_st := r_st.write_err.(write.Refused)
		testing.expectf(t, r_st.err == .Write_Error && ok_st && ref_st.why == .No_Spelling && o_st == "1\n", "stream nul: %v %v %q", r_st.err, r_st.write_err, o_st)

		o_obj, r_obj := run_proj(t, `{id}`, "{\"id\":null}\n", json.Spec.Json, .Lines, .Csv, true)
		defer delete(o_obj)
		ref_obj, ok_obj := r_obj.write_err.(write.Refused)
		testing.expectf(t, r_obj.err == .Write_Error && ok_obj && ref_obj.why == .No_Spelling && o_obj == "", "obj nul: %v %v %q", r_obj.err, r_obj.write_err, o_obj)
	}

	// 3. Empty string quoting (CSV) vs refusal (TSV), BOM handling, and non-scalar refusal.
	{
		o_ec, r_ec := run_proj(t, `{a: .a, b: .b}`, "{\"a\":\"\",\"b\":\"x\"}\n", json.Spec.Json, .Lines, .Csv, true)
		defer delete(o_ec)
		testing.expectf(t, r_ec.err == .None && o_ec == "a,b\n\"\",x\n", "csv empty: %v %q", r_ec.err, o_ec)

		o_et, r_et := run_proj(t, `{a: .a, b: .b}`, "{\"a\":\"\",\"b\":\"x\"}\n", json.Spec.Json, .Lines, .Tsv, true)
		defer delete(o_et)
		ref_et, ok_et := r_et.write_err.(write.Refused)
		testing.expectf(t, r_et.err == .Write_Error && ok_et && ref_et.why == .No_Spelling, "tsv empty: %v %v", r_et.err, r_et.write_err)

		bom_src := "{\"a\":\"\xef\xbb\xbfhi\"}\n"
		o_bc, r_bc := run_proj(t, `.a`, bom_src, json.Spec.Json, .Lines, .Csv, false)
		defer delete(o_bc)
		testing.expectf(t, r_bc.err == .None && o_bc == "\"\xef\xbb\xbfhi\"\n", "csv bom: %v %q", r_bc.err, o_bc)

		o_bt, r_bt := run_proj(t, `.a`, bom_src, json.Spec.Json, .Lines, .Tsv, false)
		defer delete(o_bt)
		ref_bt, ok_bt := r_bt.write_err.(write.Refused)
		testing.expectf(t, r_bt.err == .Write_Error && ok_bt && ref_bt.why == .No_Spelling, "tsv bom: %v %v", r_bt.err, r_bt.write_err)

		// After header, BOM is not at byte 0 of output so TSV allows it and CSV leaves it unquoted.
		o_bh, r_bh := run_proj(t, `{a}`, bom_src, json.Spec.Json, .Lines, .Tsv, true)
		defer delete(o_bh)
		testing.expectf(t, r_bh.err == .None && o_bh == "a\n\xef\xbb\xbfhi\n", "tsv bom after header: %v %q", r_bh.err, o_bh)

		// Non-scalar cell is refused with `.Not_A_Table`.
		o_ns, r_ns := run_proj(t, `{id}`, "{\"id\":[1]}\n", json.Spec.Json, .Lines, .Csv, true)
		defer delete(o_ns)
		ref_ns, ok_ns := r_ns.write_err.(write.Refused)
		testing.expectf(t, r_ns.err == .Write_Error && ok_ns && ref_ns.why == .Not_A_Table, "non-scalar: %v %v", r_ns.err, r_ns.write_err)
	}

	// 4. `Exec_Result.has_last` / `last_falsy` tracking (serial & parallel NDJSON and parallel DSV).
	{
		o_f, r_f := run_proj(t, `.v`, "{\"v\":true}\n{\"v\":false}\n", json.Spec.Json, .Lines, .Json, false)
		defer delete(o_f)
		testing.expect(t, r_f.err == .None && r_f.has_last && r_f.last_falsy)

		o_t, r_t := run_proj(t, `.v`, "{\"v\":false}\n{\"v\":1}\n", json.Spec.Json, .Lines, .Json, false)
		defer delete(o_t)
		testing.expect(t, r_t.err == .None && r_t.has_last && !r_t.last_falsy)

		o_obj, r_obj := run_proj(t, `{v}`, "{\"v\":false}\n", json.Spec.Json, .Lines, .Csv, true)
		defer delete(o_obj)
		testing.expect(t, r_obj.err == .None && r_obj.has_last && !r_obj.last_falsy)

		// Parallel DSV: `.id, .msg` emits 2 separate lines per row, no header, and tracks `has_last`/`last_falsy`.
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "id,msg,pad\n")
		for i in 0 ..< 400 {
			fmt.sbprintf(&sb, "%d,m%d,padding_bytes_%d\n", i, i, i)
		}
		o_pd, r_pd := run_proj(t, `.id, .msg`, strings.to_string(sb), dsv.Spec.Csv, .Lines, .Csv, true, {}, runner)
		defer delete(o_pd)
		testing.expectf(t, r_pd.err == .None && r_pd.emitted == 800 && r_pd.has_last && !r_pd.last_falsy && strings.has_prefix(o_pd, "0\nm0\n1\nm1\n"),
			"par dsv stream: err=%v emit=%d has_last=%v falsy=%v", r_pd.err, r_pd.emitted, r_pd.has_last, r_pd.last_falsy)
	}
}

@(test)
dsv_comments_infer_del_escape_and_parallel_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. `.@comment` on CSV preserves root and per-row comments (`keep_facts` with `.None` demand + `dsv.records_scan`).
	{
		p, _ := jq.compile(`.@comment`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)

		src := transmute([]u8)string("#top note\na,b\n#row0 note\n1,2\n3,4\n")
		dec_lines := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl.contract, &dec_lines, src, {
			eval     = eval_doc_jq_compact,
			eval_ctx = p,
			read     = {format = tape.Dsv_Options{comment = '#'}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 2)
		testing.expect_value(t, lb.lines[0], "[\"row0 note\"]\n")
		testing.expect_value(t, lb.lines[1], "null\n")

		dec_single := engine.decide(&pl.contract, dsv.Spec.Csv, .Single)
		lb_s := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_s)
		res_s := engine.execute(&pl.contract, &dec_single, src, {
			eval     = eval_doc_jq_compact,
			eval_ctx = p,
			read     = {format = tape.Dsv_Options{comment = '#'}},
			emit     = {fn = lines_emit, data = &lb_s},
		})
		testing.expect_value(t, res_s.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_s.lines), 1)
		testing.expect_value(t, lb_s.lines[0], "[\"top note\"]\n")
	}

	// 2. `Projection_Direct` with `Dsv_Options{infer = true}` quotes typed-looking strings in CSV and refuses them in TSV.
	{
		p, _ := jq.compile(`{a, b}`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		src := transmute([]u8)string("a,b\n\"1\",\"true\"\n2,false\n")
		sink := Byte_Sink{alloc = context.allocator}
		defer delete(sink.buf)
		res := engine.execute(&pl.contract, &dec, src, {
			direct_out        = .Csv,
			direct_csv_header = true,
			direct_append_nl  = true,
			read              = {format = tape.Dsv_Options{infer = true}},
			emit              = {fn = byte_sink_emit, data = &sink},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, string(sink.buf[:]), "a,b\n\"1\",\"true\"\n2,false\n")

		sink_tsv := Byte_Sink{alloc = context.allocator}
		defer delete(sink_tsv.buf)
		res_tsv := engine.execute(&pl.contract, &dec, src, {
			direct_out        = .Tsv,
			direct_csv_header = true,
			direct_append_nl  = true,
			read              = {format = tape.Dsv_Options{infer = true}},
			emit              = {fn = byte_sink_emit, data = &sink_tsv},
		})
		ref, ok := res_tsv.write_err.(write.Refused)
		testing.expectf(t, res_tsv.err == .Write_Error && ok && ref.why == .No_Spelling, "tsv infer: %v %v", res_tsv.err, res_tsv.write_err)
	}

	// 3. `Projection_Direct` escapes both literal 0x7F and `\u007f` as `\u007f` in JSON output.
	{
		p, _ := jq.compile(`.s`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		for src in ([?]string{"{\"s\":\"a\x7fb\"}", "{\"s\":\"a\\u007fb\"}"}) {
			lb := Lines_Buf{alloc = context.allocator}
			defer destroy_lines(&lb)
			res := engine.execute(&pl.contract, &dec, transmute([]u8)src, {
				direct_out = .Json,
				emit       = {fn = lines_emit, data = &lb},
			})
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, len(lb.lines), 1)
			testing.expect_value(t, lb.lines[0], `"a\u007fb"`)
		}
	}

	// 4. Parallel DSV `Projection_Direct` respects `dups = .First` vs `.Last` on duplicate headers.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "k,k,pad\n")
		for i in 0 ..< 400 {
			fmt.sbprintf(&sb, "first_%d,last_%d,padding_bytes_%d\n", i, i, i)
		}
		src := transmute([]u8)strings.to_string(sb)
		p, _ := jq.compile(`.k`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)

		for tc in ([2]struct {
			d: tape.Duplicates,
			p: string,
		}{{.First, "first_0\nfirst_1\n"}, {.Last, "last_0\nlast_1\n"}}) {
			dec := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = len(src), dups = tc.d})
			sink := Byte_Sink{alloc = context.allocator}
			defer delete(sink.buf)
			res := engine.execute(&pl.contract, &dec, src, {
				direct_out       = .Raw,
				direct_append_nl = true,
				coalesce_emit    = true,
				read             = {dups = tc.d},
				runner           = runner,
				emit             = {fn = byte_sink_emit, data = &sink},
			})
			testing.expectf(t, res.err == .None && strings.has_prefix(string(sink.buf[:]), tc.p),
				"dups=%v: err=%v prefix=%q", tc.d, res.err, string(sink.buf[:min(len(sink.buf), 32)]))
		}
	}
}

@(test)
dsv_projection_direct_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Fallback_Spy :: struct {
		calls:   int,
		los:     [dynamic]u64,
		keys_ok: bool,
	}
	fallback_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		_ = emit
		sp := (^Fallback_Spy)(ctx)
		sp.calls += 1
		append(&sp.los, meta.lo)
		// Verify rebuilt DSV row document is a real object (or array for no_header) with valid root.
		if len(doc.nodes) > 0 && (doc.nodes[0].kind == .Object || doc.nodes[0].kind == .Array) {
			if doc.nodes[0].kind == .Object {
				if _, pres := tape.member(tape.Reader{doc = doc}, tape.ROOT, "b"); pres == .Found {
					sp.keys_ok = true
				}
			} else {
				sp.keys_ok = true
			}
		}
		return .None
	}

	prog, perrs := jq.compile(`.a.x`)
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	csv_src := transmute([]u8)string("a,b\n,1\n5,2\n,3\n")
	tsv_src := transmute([]u8)string("a\tb\n\t1\n5\t2\n\t3\n")

	// 1. CSV with `infer = true`: row 1 -> null, row 2 (`5,2` at offset 7) -> eval fallback, row 3 -> null.
	{
		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		spy: Fallback_Spy
		defer delete(spy.los)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, csv_src, {
			eval     = fallback_eval,
			eval_ctx = &spy,
			read     = {format = tape.Dsv_Options{infer = true}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(3))
		testing.expect_value(t, spy.calls, 1)
		testing.expect(t, spy.keys_ok)
		testing.expect_value(t, len(spy.los), 1)
		testing.expect_value(t, spy.los[0], u64(7))
		testing.expect_value(t, len(lb.lines), 2)
		testing.expect_value(t, lb.lines[0], "null")
		testing.expect_value(t, lb.lines[1], "null")
	}

	// 2. CSV without `infer`: empty cells are null, non-empty string cells fall back per row with exact offsets.
	{
		all_str := transmute([]u8)string("a,b\nx,1\ny,2\nz,3\n")
		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(all_str)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		spy: Fallback_Spy
		defer delete(spy.los)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, all_str, {
			eval     = fallback_eval,
			eval_ctx = &spy,
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(3))
		testing.expect_value(t, spy.calls, 3)
		testing.expect(t, spy.keys_ok)
		testing.expect_value(t, len(spy.los), 3)
		testing.expect_value(t, spy.los[0], u64(4))
		testing.expect_value(t, spy.los[1], u64(8))
		testing.expect_value(t, spy.los[2], u64(12))
	}

	// 3. TSV with `infer = true` matches CSV behavior.
	{
		dec := engine.decide(&plan.contract, dsv.Spec.Tsv, .Lines, {input_bytes = len(tsv_src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		spy: Fallback_Spy
		defer delete(spy.los)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, tsv_src, {
			eval     = fallback_eval,
			eval_ctx = &spy,
			read     = {format = tape.Dsv_Options{infer = true}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(3))
		testing.expect_value(t, spy.calls, 1)
		testing.expect(t, spy.keys_ok)
		testing.expect_value(t, len(lb.lines), 2)
		testing.expect_value(t, lb.lines[0], "null")
		testing.expect_value(t, lb.lines[1], "null")
	}

	// 4. CSV with `no_header = true`: rows are arrays, so `.a.x` falls back per row via raw buffer path.
	{
		nohdr := transmute([]u8)string("1,2\n3,4\n")
		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(nohdr)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		spy: Fallback_Spy
		defer delete(spy.los)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, nohdr, {
			eval     = fallback_eval,
			eval_ctx = &spy,
			read     = {format = tape.Dsv_Options{no_header = true}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(2))
		testing.expect_value(t, spy.calls, 2)
		testing.expect(t, spy.keys_ok)
	}

	// 5. Large CSV with parallel runner (`dec.parallel = true`) and middle error row falls back cleanly without dropping tail rows.
	{
		pool: host.Pool
		testing.expect(t, host.pool_init(&pool, 2) == nil)
		defer host.pool_destroy(&pool)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "a,b,pad\n")
		bad_row := 3000
		bad_lo := u64(0)
		for i in 0 ..< 6000 {
			if i == bad_row {
				bad_lo = u64(strings.builder_len(sb))
				fmt.sbprintf(&sb, "5,%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
			} else {
				fmt.sbprintf(&sb, ",%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
			}
		}
		big_csv := transmute([]u8)strings.to_string(sb)
		testing.expect(t, len(big_csv) >= int(engine.RECORDS_PARALLEL_FROM))

		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {runner = &pool.runner, input_bytes = len(big_csv)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, dec.parallel)

		spy: Fallback_Spy
		defer delete(spy.los)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, big_csv, {
			eval     = fallback_eval,
			eval_ctx = &spy,
			runner   = &pool.runner,
			read     = {format = tape.Dsv_Options{infer = true}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(6000))
		testing.expect_value(t, spy.calls, 1)
		testing.expect(t, spy.keys_ok)
		testing.expect_value(t, len(spy.los), 1)
		testing.expect_value(t, spy.los[0], bad_lo)
		testing.expect_value(t, len(lb.lines), 5999)
	}
}

@(test)
dsv_projection_direct_repeated_wide_column_does_not_overflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "a,b\n")
	wide := strings.repeat("x", 5000)
	defer delete(wide)
	for _ in 0 ..< 25 {
		strings.write_string(&sb, wide)
		strings.write_string(&sb, ",y\n")
	}
	csv_bytes := transmute([]u8)strings.to_string(sb)

	prog, perrs := jq.compile(`[.a, .a, .a, .a]`)
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_bytes)})
	testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

	out := Byte_Sink{alloc = context.allocator}
	defer delete(out.buf)
	res := engine.execute(&plan.contract, &dec, csv_bytes, {
		direct_out       = .Csv,
		direct_append_nl = true,
		coalesce_emit    = true,
		emit             = {fn = byte_sink_emit, data = &out},
	})
	testing.expect_value(t, res.err, engine.Exec_Error.None)
	testing.expect_value(t, res.emitted, u64(25))
	expected_row_len := 4 * 5000 + 3 + 1
	testing.expect_value(t, len(out.buf), 25 * expected_row_len)
}

@(test)
dsv_projection_direct_repeated_empty_column_does_not_overflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "a,b\n")
	for _ in 0 ..< 500 {
		strings.write_string(&sb, ",y\n")
	}
	csv_bytes := transmute([]u8)strings.to_string(sb)

	prog, perrs := jq.compile(`[.a, .a, .a, .a]`)
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_bytes)})
	testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

	out := Byte_Sink{alloc = context.allocator}
	defer delete(out.buf)
	res := engine.execute(&plan.contract, &dec, csv_bytes, {
		direct_out       = .Csv,
		direct_append_nl = true,
		coalesce_emit    = true,
		emit             = {fn = byte_sink_emit, data = &out},
	})
	testing.expect_value(t, res.err, engine.Exec_Error.None)
	testing.expect_value(t, res.emitted, u64(500))
	expected_row := "\"\",\"\",\"\",\"\"\n"
	testing.expect_value(t, len(out.buf), 500 * len(expected_row))
	testing.expect_value(t, string(out.buf[:len(expected_row)]), expected_row)
}

@(test)
projection_direct_zero_byte_raw_rows_preserve_counters :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< 65_536 {
		strings.write_string(&sb, "{\"a\":\"\"}\n")
	}
	ndjson := transmute([]u8)strings.to_string(sb)

	prog, perrs := jq.compile(`.a`)
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	pool: host.Pool
	host.pool_init(&pool, 2)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	dec := engine.decide(&plan.contract, json.Spec.Json, .Lines, {
		runner      = runner,
		input_bytes = len(ndjson),
	})
	testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)
	testing.expect(t, dec.parallel)

	out := Byte_Sink{alloc = context.allocator}
	defer delete(out.buf)
	res := engine.execute(&plan.contract, &dec, ndjson, {
		read             = {runner = runner},
		direct_out       = .Raw,
		direct_append_nl = false,
		coalesce_emit    = true,
		emit             = {fn = byte_sink_emit, data = &out},
	})
	testing.expect_value(t, res.err, engine.Exec_Error.None)
	testing.expect_value(t, res.records, u64(65_536))
	testing.expect_value(t, res.emitted, u64(65_536))
	testing.expect(t, res.has_last)
	testing.expect(t, !res.last_falsy)
	testing.expect_value(t, len(out.buf), 0)
}
