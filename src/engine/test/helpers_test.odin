package engine_tests

import "base:runtime"
import "core:fmt"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"

@(private = "package")
Byte_Sink :: struct {
	buf:   [dynamic]u8,
	alloc: runtime.Allocator,
}

@(private = "package")
byte_sink_emit :: proc(data: rawptr, bytes: []u8) -> bool {
	s := (^Byte_Sink)(data)
	if s.buf.allocator.procedure == nil && s.alloc.procedure != nil {
		s.buf.allocator = s.alloc
	}
	append(&s.buf, ..bytes)
	return true
}

@(private = "package")
sb_emit :: proc(data: rawptr, bytes: []u8) -> bool {
	strings.write_bytes((^strings.Builder)(data), bytes)
	return true
}

@(private = "package")
noop_sink :: proc(_: rawptr, _: []u8) -> bool {
	return true
}

@(private = "package")
Count_Lines_Emit :: struct {
	lines: u64,
}

@(private = "package")
count_lines_emit :: proc(ctx: rawptr, bytes: []u8) -> bool {
	ce := (^Count_Lines_Emit)(ctx)
	for b in bytes {
		if b == '\n' {
			ce.lines += 1
		}
	}
	return true
}

@(private = "package")
emit_spine_total :: proc(ctx: rawptr, total: u64, emit: engine.Emitter) -> engine.Exec_Error {
	_ = ctx
	buf: [32]u8
	s := fmt.bprintf(buf[:], "%d", total)
	return .None if engine.emit_bytes(emit, transmute([]u8)s) else .Stopped
}

@(private = "package")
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
