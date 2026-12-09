package engine_tests

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:formats/xml"
import "stury:host"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
Byte_Sink :: struct {
	buf:   [dynamic]u8,
	alloc: runtime.Allocator,
}

@(private = "file")
byte_sink_emit :: proc(data: rawptr, bytes: []u8) -> bool {
	s := (^Byte_Sink)(data)
	if s.buf.allocator.procedure == nil {
		s.buf.allocator = s.alloc
	}
	append(&s.buf, ..bytes)
	return true
}

@(private = "file")
eval_doc_jq_compact :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	_ = meta
	prog := (^jq.Program)(ctx)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	v, s := query.document_value(&h, doc^, owned = false)
	if s != .Ok {
		return .Failed
	}
	if prog == nil {
		defer query.release(&h, v)
		buf := make([dynamic]u8, context.allocator)
		defer delete(buf)
		if query.write_json(&h, &buf, v) != .Ok {
			return .Write_Error
		}
		append(&buf, '\n')
		return .None if engine.emit_bytes(emit, buf[:]) else .Stopped
	}
	run: jq.Run
	jq.run_init(&run, prog, &h, nil)
	defer jq.run_destroy(&run)
	Ctx :: struct {
		emit:    engine.Emitter,
		stopped: bool,
	}
	cx := Ctx{emit = emit}
	on_val :: proc(data: rawptr, out: query.Value, hp: ^query.Heap) -> bool {
		c := (^Ctx)(data)
		defer query.release(hp, out)
		buf := make([dynamic]u8, context.allocator)
		defer delete(buf)
		if query.write_json(hp, &buf, out) != .Ok {
			return false
		}
		append(&buf, '\n')
		if !engine.emit_bytes(c.emit, buf[:]) {
			c.stopped = true
			return false
		}
		return true
	}
	end := jq.run_value(&run, v, on_val, &cx)
	if cx.stopped {
		return .Stopped
	}
	#partial switch end {
	case .Done:    return .None
	case .Tainted: return .Tainted
	case .Halted:  return .Halted
	}
	return .Failed
}

// Runtime execution under `dups = .All` and `dups = .Refuse` on framed JSON, DSV,
// and fallback guards when `read.dups = .All` is passed without updating `Decision`.
@(test)
exec_dups_all_and_refuse_framed :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 2) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	emit_doc_compact :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		_ = ctx
		_ = meta
		txt, _, werr := json.write(doc, .Json, {})
		if werr != nil {
			return .Write_Error
		}
		defer delete(txt)
		return .None if engine.emit_bytes(emit, txt) else .Stopped
	}

	// 1. NDJSON `dups = .Refuse` catches Duplicate_Key; `dups = .All` preserves duplicates (serial & parallel).
	{
		prog, _ := jq.compile(`.a`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		ndjson := transmute([]u8)string("{\"a\":1}\n{\"a\":2,\"a\":3}\n")

		dec_ref := engine.decide(&plan.contract, json.Spec.Json, .Lines, {dups = .Refuse})
		lb_ref := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_ref)
		res_ref := engine.execute(&plan.contract, &dec_ref, ndjson, {
			eval = nil,
			read = {dups = .Refuse},
			emit = {fn = lines_emit, data = &lb_ref},
		})
		testing.expect_value(t, res_ref.err, engine.Exec_Error.Read_Error)
		f_err, is_fault := res_ref.read_err.(tape.Fault)
		testing.expect(t, is_fault && f_err.kind == .Duplicate_Key)
		testing.expect_value(t, len(lb_ref.lines), 1)
		testing.expect_value(t, lb_ref.lines[0], `{"a":1}`)

		dec_all := engine.decide(&plan.contract, json.Spec.Json, .Lines, {dups = .All})
		lb_all := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_all)
		res_all := engine.execute(&plan.contract, &dec_all, ndjson, {
			eval = nil,
			read = {dups = .All},
			emit = {fn = lines_emit, data = &lb_all},
		})
		testing.expect_value(t, res_all.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_all.lines), 2)
		testing.expect_value(t, lb_all.lines[1], `{"a":2,"a":3}`)

		par_ndjson := transmute([]u8)string("{\"a\":1,\"a\":2}\n{\"a\":3,\"a\":4}\n{\"a\":5,\"a\":6}\n")
		dec_par := engine.decide(&plan.contract, json.Spec.Json, .Lines, {dups = .All, runner = runner, input_bytes = max(len(par_ndjson), int(engine.RECORDS_PARALLEL_FROM))})
		testing.expect_value(t, dec_par.kind, engine.Route_Kind.Records_Parallel)

		lb_par := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_par)
		res_par := engine.execute(&plan.contract, &dec_par, par_ndjson, {
			eval   = emit_doc_compact,
			runner = runner,
			read   = {dups = .All},
			emit   = {fn = lines_emit, data = &lb_par},
		})
		testing.expect_value(t, res_par.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_par.lines), 3)
		testing.expect_value(t, lb_par.lines[0], `{"a":1,"a":2}`)
		testing.expect_value(t, lb_par.lines[2], `{"a":5,"a":6}`)
	}

	// 2. DSV + `dups == .All` works through `decide` + `execute` and through direct `.Records_Serial` fallback.
	{
		csv_dups := transmute([]u8)string("a,a\n1,2\n")
		prog, _ := jq.compile(`.`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {dups = .All})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Whole)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, csv_dups, {
			eval = nil,
			read = {dups = .All},
			emit = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, lb.lines[0], `[{"a":"1","a":"2"}]`)

		dec_recs := engine.Decision {
			kind    = .Records_Serial,
			spec    = dsv.Spec.Csv,
			entry   = engine.entry_of(engine.Format_Id.Csv) or_else engine.Format_Entry{},
			framing = .Lines,
		}
		lb2 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb2)
		res2 := engine.execute(&plan.contract, &dec_recs, csv_dups, {
			eval = nil,
			read = {dups = .All},
			emit = {fn = lines_emit, data = &lb2},
		})
		testing.expect_value(t, res2.err, engine.Exec_Error.None)
		testing.expect_value(t, lb2.lines[0], `[{"a":"1","a":"2"}]`)
	}

	// 3. `dups_needs_build` fallback guards inside `exec_projection_direct`, `exec_conditional_whole`, `exec_spine_parallel`
	// when caller passes `read.dups = .All` without updating `Decision`.
	{
		dup_json := transmute([]u8)string(`{"a":1,"a":2}`)

		p_dir, _ := jq.compile(`.a`)
		defer jq.destroy_program(p_dir)
		pl_dir := jq.analyze(p_dir)
		defer jq.destroy_plan(&pl_dir)
		d_dir := engine.decide(&pl_dir.contract, json.Spec.Json, .Single)
		testing.expect_value(t, d_dir.kind, engine.Route_Kind.Projection_Direct)

		lb1 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb1)
		r1 := engine.execute(&pl_dir.contract, &d_dir, dup_json, {
			eval = emit_doc_compact,
			read = {dups = .All},
			emit = {fn = lines_emit, data = &lb1},
		})
		testing.expect_value(t, r1.err, engine.Exec_Error.None)
		testing.expect_value(t, lb1.lines[0], `{"a":1,"a":2}`)

		p_cw, _ := jq.compile(`select(.a == 1)`)
		defer jq.destroy_program(p_cw)
		pl_cw := jq.analyze(p_cw)
		defer jq.destroy_plan(&pl_cw)
		d_cw := engine.decide(&pl_cw.contract, json.Spec.Json, .Single)
		testing.expect_value(t, d_cw.kind, engine.Route_Kind.Conditional_Whole)

		lb2 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb2)
		r2 := engine.execute(&pl_cw.contract, &d_cw, dup_json, {
			eval = emit_doc_compact,
			read = {dups = .All},
			emit = {fn = lines_emit, data = &lb2},
		})
		testing.expect_value(t, r2.err, engine.Exec_Error.None)
		testing.expect_value(t, lb2.lines[0], `{"a":1,"a":2}`)

		p_sp, _ := jq.compile(`.items[] | .a`)
		defer jq.destroy_program(p_sp)
		pl_sp := jq.analyze(p_sp)
		defer jq.destroy_plan(&pl_sp)
		d_sp := engine.Decision {
			kind        = .Spine_Parallel,
			active_hint = .Spine_Split,
			spec        = json.Spec.Json,
			entry       = engine.entry_of(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing     = .Single,
			parallel    = true,
		}
		lb3 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb3)
		r3 := engine.execute(&pl_sp.contract, &d_sp, transmute([]u8)string(`{"items":[{"a":1,"a":2}]}`), {
			eval      = emit_doc_compact,
			eval_each = emit_doc_compact,
			runner    = runner,
			read      = {dups = .All},
			emit      = {fn = lines_emit, data = &lb3},
		})
		testing.expect_value(t, r3.err, engine.Exec_Error.None)
		testing.expect_value(t, lb3.lines[0], `{"items":[{"a":1,"a":2}]}`)
	}
}

// `.Conditional_Whole` single-doc `Wrong_Kind` with `eval == nil`,
// DSV taint rerun `reran_whole`, and `emit_raw_or_compact` forwarding `opts.read`.
@(test)
conditional_whole_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Single-doc Wrong_Kind with `eval == nil` returns `.Failed` (matching framed mode, not emitting raw input).
	{
		prog, _ := jq.compile(`select(.a.b == 1)`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, transmute([]u8)string(`{"a":5}`), {
			eval = nil,
			emit = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Failed)
		testing.expect_value(t, len(lb.lines), 0)
	}

	// 2. Framed taint rerun sets `reran_whole = true` cleanly on DSV.
	{
		prog, _ := jq.compile(`select(.status == "ok")`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec_csv := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines)
		testing.expect_value(t, dec_csv.kind, engine.Route_Kind.Conditional_Whole)

		plan.contract.hints.conditional.cmp.op = .None
		pred_taint :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (bool, engine.Exec_Error) {
			_ = ctx
			_ = doc
			_ = meta
			return false, .Tainted
		}
		eval_echo :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = meta
			txt, _, err := json.write(doc, .Json, {})
			if err != nil {
				return .Write_Error
			}
			defer delete(txt)
			_ = engine.emit_bytes(emit, txt)
			return .None
		}
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec_csv, transmute([]u8)string("status,n\nok,1\n"), {
			eval                 = eval_echo,
			pred_eval            = pred_taint,
			rerun_whole_on_taint = true,
			emit                 = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect(t, res.reran_whole)
		testing.expect_value(t, lb.lines[0], `{"status":"ok","n":"1"}`)
	}

	// 3. Framed XML matching without `eval` forwards `opts.read` (`Xml_Options{infer = true}`).
	{
		prog, _ := jq.compile(`select(.r.flag == true)`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.Decision {
			kind        = .Conditional_Whole,
			active_hint = .Conditional_Whole,
			spec        = xml.Spec.Xml,
			entry       = engine.entry_of(engine.Format_Id.Xml) or_else engine.Format_Entry{},
			framing     = .Concatenated,
		}
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, transmute([]u8)string(`<r><flag>true</flag></r>`), {
			eval = nil,
			read = {format = tape.Xml_Options{infer = true}},
			emit = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, lb.lines[0], `{"r":{"flag":true}}`)
	}
}

@(test)
fast_json_canonical_and_spine_trailing_fault :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	pad_size := max(int(engine.SPINE_PARALLEL_FROM), int(engine.RECORDS_PARALLEL_FROM), 16 * 1024)

	// 1. Non-canonical JSON (`\/`, `\u0041`, `\x7f`) bypasses `fast_json` and matches jq canonical formatter output.
	for bad_doc in ([]string{
		`{"s":"a\/b"}`,
		`{"s":"\u0041"}`,
		"{\"s\":\"a\x7fb\"}",
	}) {
		p, _ := jq.compile(`.`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single)

		st := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&st)

		res := engine.execute(&pl.contract, &dec, transmute([]u8)bad_doc, {
			eval      = eval_doc_jq_compact,
			fast_json = .Compact,
			emit      = {fn = lines_emit, data = &st},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(st.lines), 1)
		if strings.contains(bad_doc, `\/`) {
			testing.expect_value(t, st.lines[0], "{\"s\":\"a/b\"}\n")
		} else if strings.contains(bad_doc, `\u0041`) {
			testing.expect_value(t, st.lines[0], "{\"s\":\"A\"}\n")
		} else {
			testing.expect_value(t, st.lines[0], "{\"s\":\"a\\u007fb\"}\n")
		}
	}

	// 2. `can_fast_json_doc` refuses `opts.read.dups == .All` so evaluator deduplication runs consistently.
	{
		p_id, _ := jq.compile(`.`)
		defer jq.destroy_program(p_id)
		pl_id := jq.analyze(p_id)
		defer jq.destroy_plan(&pl_id)
		dec := engine.decide(&pl_id.contract, json.Spec.Json, .Single, {dups = .All})

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl_id.contract, &dec, transmute([]u8)string(`{"a":1,"a":2}`), {
			eval      = eval_doc_jq_compact,
			fast_json = .Compact,
			read      = {dups = .All},
			emit      = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect_value(t, lb.lines[0], "{\"a\":2}\n")
	}

	// 3. `exec_spine_coarse_parallel` malformed trailing shell after `]` reports `.Read_Error` after valid prefix emissions.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"items":[`)
		for i := 0; strings.builder_len(sb) < pad_size || i < 200; i += 1 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			fmt.sbprintf(&sb, "{{\"id\":%d,\"msg\":\"ok_%d\"}}", i, i)
		}
		strings.write_string(&sb, `],"broken":}`)
		corrupt := transmute([]u8)strings.to_string(sb)

		p, _ := jq.compile(`.items[] | .id`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p, {materialize_each = true})
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(corrupt)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		st := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&st)
		res := engine.execute(&pl.contract, &dec, corrupt, {
			eval      = eval_doc_jq_compact,
			eval_each = eval_doc_jq_compact,
			runner    = runner,
			emit      = {fn = lines_emit, data = &st},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
		testing.expect(t, len(st.lines) > 0)
	}
}

@(test)
fast_paths_deduplicate_last :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. Whole-doc fast JSON (`exec_whole`, `.Compact` & `.Pretty2`) deduplicates duplicate keys to `.Last`.
	{
		p, _ := jq.compile(`.`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single)

		for mode in ([?]engine.Fast_Json_Mode{.Compact, .Pretty2}) {
			lb := Lines_Buf{alloc = context.allocator}
			defer destroy_lines(&lb)
			res := engine.execute(&pl.contract, &dec, transmute([]u8)string(`{"k":[1,2],"k":0,"n":{"a":1,"a":2}}`), {
				eval      = eval_doc_jq_compact,
				fast_json = mode,
				emit      = {fn = lines_emit, data = &lb},
			})
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, len(lb.lines), 1)
			testing.expect_value(t, lb.lines[0], "{\"k\":0,\"n\":{\"a\":2}}\n")
		}
	}

	// 2. Serial & coarse-parallel NDJSON fast JSON deduplicates duplicate-key records while keeping clean records fast.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for i in 0 ..< 400 {
			if i % 25 == 0 {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"a\":1,\"a\":2,\"pad\":\"record_payload_%d\"}}\n", i, i)
			} else {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"a\":2,\"pad\":\"record_payload_%d\"}}\n", i, i)
			}
		}
		src := transmute([]u8)strings.to_string(sb)
		p, _ := jq.compile(`.`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)

		for r in ([?]^tape.Runner{nil, runner}) {
			dec := engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = r, input_bytes = len(src)})
			out := Byte_Sink{alloc = context.allocator}
			defer delete(out.buf)
			res := engine.execute(&pl.contract, &dec, src, {
				eval                 = eval_doc_jq_compact,
				eval_ctx_thread_safe = true,
				fast_json            = .Compact,
				runner               = r,
				coalesce_emit        = true,
				emit                 = {fn = byte_sink_emit, data = &out},
			})
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, res.records, u64(400))
			got := string(out.buf[:])
			testing.expect(t, !strings.contains(got, `"a":1,"a":2`))
			testing.expect(t, strings.contains(got, `{"id":0,"a":2,"pad":"record_payload_0"}`))
		}
	}

	// 3. Coarse-parallel JSON array spine (`fast_json_each`) deduplicates duplicate keys inside elements.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		pad_each := (int(engine.SPINE_PARALLEL_FROM) + 399) / 400
		pad_buf := make([]u8, pad_each)
		defer delete(pad_buf)
		for &ch in pad_buf {
			ch = 'z'
		}
		strings.write_byte(&sb, '[')
		for i in 0 ..< 400 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			if i % 20 == 0 {
				if pad_each > 0 && i > 0 {
					fmt.sbprintf(&sb, "{{\"id\":%d,\"k\":1,\"k\":2,\"pad\":\"spine_payload_%d_%s\"}}", i, i, string(pad_buf))
				} else {
					fmt.sbprintf(&sb, "{{\"id\":%d,\"k\":1,\"k\":2,\"pad\":\"spine_payload_%d\"}}", i, i)
				}
			} else if pad_each > 0 {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"k\":2,\"pad\":\"spine_payload_%d_%s\"}}", i, i, string(pad_buf))
			} else {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"k\":2,\"pad\":\"spine_payload_%d\"}}", i, i)
			}
		}
		strings.write_byte(&sb, ']')
		src := transmute([]u8)strings.to_string(sb)

		p, _ := jq.compile(`.[]`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		out := Byte_Sink{alloc = context.allocator}
		defer delete(out.buf)
		res := engine.execute(&pl.contract, &dec, src, {
			eval                 = eval_doc_jq_compact,
			eval_ctx             = p,
			eval_each            = eval_doc_jq_compact,
			eval_ctx_thread_safe = true,
			fast_json_each       = .Compact,
			runner               = runner,
			coalesce_emit        = true,
			emit                 = {fn = byte_sink_emit, data = &out},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.emitted, u64(400))
		got := string(out.buf[:])
		testing.expect(t, !strings.contains(got, `"k":1,"k":2`))
		testing.expect(t, strings.contains(got, `{"id":0,"k":2,"pad":"spine_payload_0"}`))
	}

	// 4. `Projection_Direct` deduplicates projected containers and routes duplicate-key object literals off direct path.
	{
		p, _ := jq.compile(`.a`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl.contract, &dec, transmute([]u8)string(`{"a":[{"x":1,"x":2},{"y":3,"y":4}]}`), {
			direct_out = .Json,
			emit       = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect_value(t, lb.lines[0], `[{"x":2},{"y":4}]`)

		p_dup, _ := jq.compile(`{a: .x, a: .y}`)
		defer jq.destroy_program(p_dup)
		pl_dup := jq.analyze(p_dup)
		defer jq.destroy_plan(&pl_dup)
		dec_dup := engine.decide(&pl_dup.contract, json.Spec.Json, .Single)
		testing.expect(t, dec_dup.kind != .Projection_Direct)
	}

	// 5. `Conditional_Whole` respects `read.dups = .First` vs `.Last` in `eval_simple_compare_fast`.
	{
		p, _ := jq.compile(`select(.a == 1)`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		src := transmute([]u8)string(`{"a":1,"a":2}`)

		dec_last := engine.decide(&pl.contract, json.Spec.Json, .Single, {dups = .Last})
		lb_last := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_last)
		r_last := engine.execute(&pl.contract, &dec_last, src, {
			eval = eval_doc_jq_compact,
			read = {dups = .Last},
			emit = {fn = lines_emit, data = &lb_last},
		})
		testing.expect_value(t, r_last.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_last.lines), 0)

		dec_first := engine.decide(&pl.contract, json.Spec.Json, .Single, {dups = .First})
		lb_first := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_first)
		r_first := engine.execute(&pl.contract, &dec_first, src, {
			eval = eval_doc_jq_compact,
			read = {dups = .First},
			emit = {fn = lines_emit, data = &lb_first},
		})
		testing.expect_value(t, r_first.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_first.lines), 1)
	}
}

@(test)
dsv_infer_53bit_int_vs_float_and_fast_json_has_last :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. CSV -> JSON with `infer = true` handles numbers, bools, nulls, quoted strings, and leading zeros identically in 1T & MT.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "a,b,c,d,e\n")
		for i in 0 ..< 2000 {
			if i % 2 == 0 {
				fmt.sbprintf(&sb, "%d,true,01,\"123\",\n", i)
			} else {
				fmt.sbprintf(&sb, "-0,false,3.0,\"true\",hello\n")
			}
		}
		src := transmute([]u8)strings.to_string(sb)
		p, _ := jq.compile(`.`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)

		dec_1t := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(src)})
		sink_1t := Byte_Sink{alloc = context.allocator}
		defer delete(sink_1t.buf)
		res_1t := engine.execute(&pl.contract, &dec_1t, src, {
			fast_json     = .Compact,
			coalesce_emit = true,
			read          = {format = tape.Dsv_Options{infer = true}},
			emit          = {fn = byte_sink_emit, data = &sink_1t},
		})
		testing.expect_value(t, res_1t.err, engine.Exec_Error.None)
		testing.expect_value(t, res_1t.records, u64(2000))
		want_prefix := "{\"a\":0,\"b\":true,\"c\":\"01\",\"d\":\"123\",\"e\":null}\n{\"a\":-0,\"b\":false,\"c\":3.0,\"d\":\"true\",\"e\":\"hello\"}\n"
		testing.expectf(t, strings.has_prefix(string(sink_1t.buf[:]), want_prefix), "1T infer prefix=%q", string(sink_1t.buf[:min(len(sink_1t.buf), len(want_prefix))]))

		dec_mt := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = max(len(src), int(engine.RECORDS_PARALLEL_FROM))})
		sink_mt := Byte_Sink{alloc = context.allocator}
		defer delete(sink_mt.buf)
		res_mt := engine.execute(&pl.contract, &dec_mt, src, {
			eval                 = eval_doc_jq_compact,
			eval_ctx             = p,
			eval_ctx_thread_safe = true,
			fast_json            = .Compact,
			coalesce_emit        = true,
			read                 = {format = tape.Dsv_Options{infer = true}},
			runner               = runner,
			emit                 = {fn = byte_sink_emit, data = &sink_mt},
		})
		testing.expect_value(t, res_mt.err, engine.Exec_Error.None)
		testing.expect_value(t, string(sink_1t.buf[:]), string(sink_mt.buf[:]))
	}

	// 2. >53-bit integer cell vs float RHS (`9007199254740993` vs `9007199254740992.0`) falls back cleanly instead of rounding equal.
	{
		prog, perrs := jq.compile(`select((.id | tonumber) == 9007199254740992.0)`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		testing.expect(t, plan.hints.conditional.active)
		testing.expect(t, plan.hints.conditional.num_pred.active)
		testing.expect(t, !plan.hints.conditional.num_pred.rhs_is_int)

		csv := transmute([]u8)string("id,tag\n9007199254740992,exact\n9007199254740993,plus1\n")
		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, csv, {
			eval          = eval_doc_jq_compact,
			eval_ctx      = prog,
			fast_json     = .Compact,
			coalesce_emit = true,
			emit          = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect(t, strings.contains(lb.lines[0], "exact"))
		testing.expect(t, !strings.contains(lb.lines[0], "plus1"))
	}

	// 3. `has_last` / `last_falsy` tracking on `exec_dsv_fast_json_parallel`, `exec_dsv_conditional_parallel` (`direct_json`),
	//    `emit_fast_json_doc`, and `eval_serial_batch` (`fast_json`).
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "id,pad\n")
		for i in 0 ..< 4500 {
			fmt.sbprintf(&sb, "%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
		}
		big_csv := transmute([]u8)strings.to_string(sb)
		testing.expect(t, len(big_csv) >= int(engine.RECORDS_PARALLEL_FROM))

		noop_eval :: proc(_: rawptr, _: ^tape.Document, _: engine.Record_Meta, _: engine.Emitter) -> engine.Exec_Error {
			return .None
		}
		sink :: proc(_: rawptr, _: []u8) -> bool { return true }

		// 3a. `exec_dsv_fast_json_parallel`
		prog_id, perrs_id := jq.compile(`.`)
		testing.expect_value(t, len(perrs_id), 0)
		defer jq.destroy_program(prog_id)
		plan_id := jq.analyze(prog_id)
		defer jq.destroy_plan(&plan_id)

		dec_id := engine.decide(&plan_id.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = len(big_csv)})
		r_fj := engine.execute(&plan_id.contract, &dec_id, big_csv, {
			eval          = noop_eval,
			runner        = runner,
			fast_json     = .Compact,
			coalesce_emit = true,
			emit          = {fn = sink},
		})
		testing.expect_value(t, r_fj.err, engine.Exec_Error.None)
		testing.expect(t, r_fj.has_last && !r_fj.last_falsy)

		// 3b. `exec_dsv_conditional_parallel` (`direct_json`)
		prog_cond, perrs_c := jq.compile(`select(.id == "1")`)
		testing.expect_value(t, len(perrs_c), 0)
		defer jq.destroy_program(prog_cond)
		plan_cond := jq.analyze(prog_cond)
		defer jq.destroy_plan(&plan_cond)

		dec_c := engine.decide(&plan_cond.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = len(big_csv)})
		r_cond := engine.execute(&plan_cond.contract, &dec_c, big_csv, {
			eval          = noop_eval,
			runner        = runner,
			fast_json     = .Compact,
			coalesce_emit = true,
			emit          = {fn = sink},
		})
		testing.expect_value(t, r_cond.err, engine.Exec_Error.None)
		testing.expect_value(t, r_cond.emitted, u64(1))
		testing.expect(t, r_cond.has_last && !r_cond.last_falsy)

		// 3c. `emit_fast_json_doc` (single doc container fast_json)
		dec_whole := engine.decide(&plan_id.contract, json.Spec.Json, .Single, {})
		r_true := engine.execute(&plan_id.contract, &dec_whole, transmute([]u8)string(`{"a":1}`), {
			eval      = noop_eval,
			fast_json = .Compact,
			emit      = {fn = sink},
		})
		testing.expect(t, r_true.err == .None && r_true.has_last && !r_true.last_falsy)

		// 3d. `eval_serial_batch` (`fast_json` on NDJSON containers)
		dec_nd := engine.decide(&plan_id.contract, json.Spec.Json, .Lines, {})
		r_nd := engine.execute(&plan_id.contract, &dec_nd, transmute([]u8)string("{\"a\":1}\n[2,3]\n"), {
			eval      = noop_eval,
			fast_json = .Compact,
			emit      = {fn = sink},
		})
		testing.expect(t, r_nd.err == .None && r_nd.emitted == 2 && r_nd.has_last && !r_nd.last_falsy)
	}
}
