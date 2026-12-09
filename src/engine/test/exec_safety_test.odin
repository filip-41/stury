package engine_tests

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:host"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
Fail_After_Alloc :: struct {
	backing: runtime.Allocator,
	rem:     int,
}

@(private = "file")
fail_after_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	st := (^Fail_After_Alloc)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if st.rem <= 0 {
			return nil, .Out_Of_Memory
		}
		st.rem -= 1
	}
	return st.backing.procedure(st.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
exec_skip_bad_budget_emitter_stop_and_slot_buffer_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 2) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. `skip_bad = true` never skips `tape.Exceeded` (`Budget.steps`), only syntax `tape.Fault`.
	{
		ndjson := transmute([]u8)string("{\"a\":{\"b\":{\"c\":1}}}\n{\"a\":2}\n")
		prog, _ := jq.compile(`.a`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Lines)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, ndjson, {
			eval     = nil,
			skip_bad = true,
			read     = {budget = {steps = 2}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
		_, is_ex := res.read_err.(tape.Exceeded)
		testing.expect(t, is_ex)
		testing.expect_value(t, len(lb.lines), 0)
	}

	// 2. `guard_emit_fn`: when downstream sink rejects emission (`return false`), `emitted` stays 0 and `.Stopped` is returned.
	{
		stop_immediately :: proc(ctx: rawptr, bytes: []u8) -> bool {
			_ = ctx
			_ = bytes
			return false
		}
		echo_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			_ = meta
			if !engine.emit_bytes(emit, transmute([]u8)string("1")) {
				return .Stopped
			}
			return .None
		}
		dec := engine.Decision {
			kind    = .Whole,
			spec    = json.Spec.Json,
			entry   = engine.entry_of(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing = .Single,
		}
		res := engine.execute(nil, &dec, transmute([]u8)string(`{}`), {
			eval = echo_eval,
			emit = {fn = stop_immediately},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Stopped)
		testing.expect_value(t, res.emitted, u64(0))
	}

	// 3. OOM inside `Slot_Buffer` append returns `.No_Memory` cleanly without out-of-bounds panic.
	{
		Fail_After :: struct {
			backing: runtime.Allocator,
			armed:   bool,
		}
		fail_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_ptr: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
			fa := (^Fail_After)(data)
			if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
				if sync.atomic_load(&fa.armed) {
					return nil, .Out_Of_Memory
				}
			}
			return fa.backing.procedure(fa.backing.data, mode, size, alignment, old_ptr, old_size, loc)
		}

		ndjson := transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n{\"a\":4}\n")
		dec := engine.Decision {
			kind        = .Records_Parallel,
			spec        = json.Spec.Json,
			entry       = engine.entry_of(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing     = .Lines,
			demand_mode = .Whole,
			parallel    = true,
		}
		emit_big_oom :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = doc
			_ = meta
			fa := (^Fail_After)(ctx)
			sync.atomic_store(&fa.armed, true)
			buf: [4096]u8
			for i in 0 ..< len(buf) {
				buf[i] = 'x'
			}
			if !engine.emit_bytes(emit, buf[:]) {
				return .Stopped
			}
			return .None
		}

		fa := Fail_After{backing = context.allocator}
		res := engine.execute(nil, &dec, ndjson, {
			eval                 = emit_big_oom,
			eval_ctx             = &fa,
			eval_ctx_thread_safe = true,
			runner               = runner,
			allocator            = runtime.Allocator{procedure = fail_alloc_proc, data = &fa},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.No_Memory)
	}
}

@(test)
exec_oom_nil_and_failing_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `value_to_document` with `mem.nil_allocator()` and failing allocator returns OOM cleanly without leaks.
	{
		// CBOR map: {"payload": h'deadbeef010203', "items": [42, "hello"]}
		cbor_raw := [?]u8{
			0xa2,
			0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x47, 0xde, 0xad, 0xbe, 0xef, 0x01, 0x02, 0x03,
			0x65, 'i', 't', 'e', 'm', 's', 0x82, 0x18, 0x2a, 0x65, 'h', 'e', 'l', 'l', 'o',
		}
		cdoc, cberr := engine.build(cbor_raw[:], cbor.Spec.Cbor)
		testing.expect_value(t, cberr, tape.Error(nil))
		defer tape.destroy(&cdoc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		obj, qst := query.document_value(&h, cdoc, owned = false)
		testing.expect_value(t, qst, query.Status.Ok)
		defer query.release(&h, obj)

		doc_nil, err_nil := engine.value_to_document(&h, obj, preserve_bytes = false, allocator = mem.nil_allocator())
		testing.expect_value(t, err_nil, write.Error(runtime.Allocator_Error.Out_Of_Memory))
		tape.destroy(&doc_nil)

		for limit in 0 ..< 16 {
			fa := Fail_After_Alloc{backing = context.allocator, rem = limit}
			falloc := runtime.Allocator{procedure = fail_after_alloc_proc, data = &fa}
			doc, err := engine.value_to_document(&h, obj, preserve_bytes = false, allocator = falloc)
			if err == nil {
				tape.destroy(&doc)
			} else {
				testing.expect_value(t, err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
			}
		}
	}

	// 2. Direct projection (JSON + CSV) under failing allocator exercises `append_quoted_raw` & `buf_ensure` OOM without crash/leak.
	{
		prog, perrs := jq.compile(`{a: .a, b: .b}`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		ndjson := transmute([]u8)string("{\"a\":\"hello \\\"world\\\" 0123456789abcdefghijklmnopqrstuvwxyz\",\"b\":\"long_value_0123456789abcdefghijklmnopqrstuvwxyz\"}\n")
		csv := transmute([]u8)string("a,b\n\"hello \"\"world\"\" 0123456789abcdefghijklmnopqrstuvwxyz\",\"long_value_0123456789abcdefghijklmnopqrstuvwxyz\"\n")

		dec_j := engine.decide(&plan.contract, json.Spec.Json, .Lines, {input_bytes = len(ndjson)})
		testing.expect_value(t, dec_j.kind, engine.Route_Kind.Projection_Direct)
		dec_c := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv)})
		testing.expect_value(t, dec_c.kind, engine.Route_Kind.Projection_Direct)

		sink :: proc(_: rawptr, _: []u8) -> bool { return true }
		for limit in 0 ..< 24 {
			fa := Fail_After_Alloc{backing = context.allocator, rem = limit}
			falloc := runtime.Allocator{procedure = fail_after_alloc_proc, data = &fa}
			rj := engine.execute(&plan.contract, &dec_j, ndjson, {
				direct_out = .Json,
				allocator  = falloc,
				emit       = {fn = sink},
			})
			testing.expect(t, rj.err == .None || rj.err == .No_Memory)

			fa2 := Fail_After_Alloc{backing = context.allocator, rem = limit}
			falloc2 := runtime.Allocator{procedure = fail_after_alloc_proc, data = &fa2}
			rc := engine.execute(&plan.contract, &dec_c, csv, {
				direct_out = .Json,
				allocator  = falloc2,
				emit       = {fn = sink},
			})
			testing.expect(t, rc.err == .None || rc.err == .No_Memory)
		}
	}

	// 3. DSV cell temp-buffer OOM in `exec_projection_direct` propagates as `.No_Memory` (not `.Write_Error`).
	{
		Fail_Size :: struct {
			backing: runtime.Allocator,
			target:  int,
		}
		fail_size_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_ptr: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
			fs := (^Fail_Size)(data)
			if (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) && size == fs.target {
				return nil, .Out_Of_Memory
			}
			return fs.backing.procedure(fs.backing.data, mode, size, alignment, old_ptr, old_size, loc)
		}

		// JSON string with `t.n == 303` raw bytes (`"a"` + `\n` (2) + 300 `'b'`s) spills past the 256B stack buffer and triggers scratch alloc in `append_node_dsv_cell`.
		payload := strings.builder_make()
		defer strings.builder_destroy(&payload)
		strings.write_string(&payload, `{"s":"a\n`)
		for _ in 0 ..< 300 {
			strings.write_byte(&payload, 'b')
		}
		strings.write_string(&payload, `"}`)

		prog, _ := jq.compile(`.s`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		fs := Fail_Size{backing = context.allocator, target = 303}
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, transmute([]u8)strings.to_string(payload), {
			direct_out = .Csv,
			allocator  = runtime.Allocator{procedure = fail_size_proc, data = &fs},
			emit       = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.No_Memory)
	}
}

@(test)
exec_nil_plan_route_fallbacks :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `execute(nil, &dec, ...)` falls back safely for `.Conditional_Whole`, `.Projection_Direct`, `.Spine_Parallel`.
	src := transmute([]u8)string(`{"x":1}`)
	noop_eval :: proc(_: rawptr, _: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		_ = engine.emit_bytes(emit, transmute([]u8)string("ok\n"))
		return .None
	}
	for kind in ([3]engine.Route_Kind{.Conditional_Whole, .Projection_Direct, .Spine_Parallel}) {
		dec := engine.decide(nil, json.Spec.Json, .Single, {})
		dec.kind = kind
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(nil, &dec, src, {
			eval = noop_eval,
			emit = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 1)
	}
}
