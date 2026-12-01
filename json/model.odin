// Streaming JSON/JSONC/JSON5 model loading and direct-buffer JSON model dumping, with no intermediate `tape.Document`.
package json

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"
import "stury:lib/schema/model"

// Loads `src`, a JSON/JSONC/JSON5 text of `spec`, directly into `out` according to compiled model `m`
// by streaming tokens over the format walk with zero intermediate `tape.Document` allocation.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Json,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
) -> model.Error {
	if m == nil || out == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_raw(model.model_view(m), src, rawptr(out), spec, sink, opts, allocator)
}

@(private)
load_raw :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	hook.probe_stack(READ_STACK)
	lax := opts.budget.steps != 0
	refuse := opts.dups == .Default || opts.dups == .Refuse
	switch spec {
	case .Json:  return load_as(mv, src, out, .Json, lax, refuse, sink, opts, allocator)
	case .Jsonc: return load_as(mv, src, out, .Jsonc, lax, refuse, sink, opts, allocator)
	case .Json5: return load_as(mv, src, out, .Json5, lax, refuse, sink, opts, allocator)
	}
	return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
}

@(private)
load_as :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, lax, refuse: bool, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	if refuse {
		return load_run(mv, src, out, S, true, true, sink, opts, allocator) if lax else load_run(mv, src, out, S, false, true, sink, opts, allocator)
	}
	return load_run(mv, src, out, S, true, false, sink, opts, allocator) if lax else load_run(mv, src, out, S, false, false, sink, opts, allocator)
}

@(private)
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, $LAX, $REFUSE: bool, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	build_fb :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) { return build(src, S, opts, a) }
	when REFUSE {
		walk_unused :: proc "contextless" (src: []u8, opts: Options, h: ^model.Stream_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return 0, nil, false
		}
		walk_refusing :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^model.Refusing_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			on :: #force_inline proc "contextless" (h: ^model.Refusing_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.refusing_loader_hook(h, s, t, number_value) }
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
		}
		return model.load_stream_raw(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, walk_unused, walk_refusing, build_fb)
	} else {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^model.Stream_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			on :: #force_inline proc "contextless" (h: ^model.Stream_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.stream_loader_hook(h, s, t, number_value) }
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
		}
		walk_refusing_unused :: proc "contextless" (src: []u8, opts: Options, h: ^model.Refusing_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return 0, nil, false
		}
		return model.load_stream_raw(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, walk, walk_refusing_unused, build_fb)
	}
}

// Dumps `v` according to compiled model `m` directly as JSON bytes in a buffer from `allocator`,
// writing straight into the output buffer with no intermediate `tape.Document` (falling back to `model.dump`
// when `wopts.sort_keys` or a non-root `wopts.node` is requested).
@(require_results)
dump :: #force_inline proc(
	m: ^model.Model($T), v: ^T, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> (text: []u8, err: model.Error) {
	if m == nil || v == nil { return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_write_opts(wopts); werr != nil { return nil, werr }
	if wopts.sort_keys || wopts.node != tape.ROOT {
		return model.dump(m, v, dump_write_json, opts, wopts, sink, allocator)
	}
	return dump_raw(model.model_view(m), rawptr(v), {}, opts, wopts, sink, allocator)
}

// `dump` into `w`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink
// the sink may hold a prefix of the text.
@(require_results)
dump_to :: #force_inline proc(
	w: io.Writer, m: ^model.Model($T), v: ^T, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	if w.procedure == nil { return write.Error(tape.Bad_Option{"sink"}) }
	if m == nil || v == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_write_opts(wopts); werr != nil { return werr }
	if wopts.sort_keys || wopts.node != tape.ROOT {
		return model.dump_stream(w, m, v, dump_write_json_to, opts, wopts, sink, allocator)
	}
	_, err := dump_raw(model.model_view(m), rawptr(v), w, opts, wopts, sink, allocator)
	return err
}

@(private = "file")
dump_write_json :: proc(doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) {
	return write.to_buffer(doc, u8(Spec.Json), opts, allocator, write_out)
}

@(private = "file")
dump_write_json_to :: proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, Write_Error) {
	return write.to_sink(w, doc, u8(Spec.Json), opts, allocator, write_out)
}

@(private = "file")
DUMP_STACK_BYTES :: write.ROOM_MAX
@(private = "file")
DUMP_LEAF_ROOM :: 64
@(private = "file")
DUMP_LINE_MAX :: 1024
@(private = "file")
DUMP_COMPACT_SLOP :: 1 + 256 + 16 + DUMP_LEAF_ROOM
@(private = "file")
DUMP_PRETTY_SLOP :: 2 * (1 + DUMP_LINE_MAX) + 32

#assert(DUMP_COMPACT_SLOP <= DUMP_STACK_BYTES)
#assert(DUMP_PRETTY_SLOP <= DUMP_STACK_BYTES)

@(private = "file")
Dump_Json :: struct {
	fj:        Fast_Json,
	stack_buf: [^]u8,
	on_stack:  bool,
}

@(private, require_results)
dump_raw :: proc(
	mv: model.Model_View, v: rawptr, dst: io.Writer,
	opts: model.Dump_Opts, wopts: Write_Options, sink: ^model.Sink, allocator: runtime.Allocator,
) -> (text: []u8, err: model.Error) {
	if mv.plan == nil {
		return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}}
	}
	stack_buf: [DUMP_STACK_BYTES]u8 = ---
	dj: Dump_Json
	if dst.procedure != nil {
		if oerr := write.out_start(&dj.fj.out, allocator, dst, 0); oerr != nil {
			return nil, oerr
		}
	} else {
		dj.fj.out = {buf = &stack_buf[0], size = DUMP_STACK_BYTES, allocator = allocator}
		dj.stack_buf = &stack_buf[0]
		dj.on_stack = true
	}
	if intrinsics.expect(wopts.framing == .Seq, false) {
		if dj.on_stack {
			dj.fj.out.buf[0] = RECORD_SEPARATOR
			dj.fj.out.cursor = 1
		} else {
			write.put_byte(&dj.fj.out, RECORD_SEPARATOR)
		}
	}

	pretty := !write.compact(wopts)
	if intrinsics.expect(pretty, false) {
		fill_u64 := u64(0x0909_0909_0909_0909) if wopts.tab else u64(0x2020_2020_2020_2020)
		dj.fj.fill = fill_u64
		dj.fj.line_fill = transmute(JSON_V)[2]u64{fill_u64, fill_u64}
		dj.fj.width = 1 if wopts.tab else int(wopts.indent)
	}

	err_slot: model.Error
	ok: bool
	if intrinsics.expect(!pretty && !wopts.ascii, true) {
		ok = dump_mode(&dj, mv, v, opts, sink, allocator, &err_slot, false, false)
	} else if pretty && !wopts.ascii {
		ok = dump_mode(&dj, mv, v, opts, sink, allocator, &err_slot, true, false)
	} else if !pretty && wopts.ascii {
		ok = dump_mode(&dj, mv, v, opts, sink, allocator, &err_slot, false, true)
	} else {
		ok = dump_mode(&dj, mv, v, opts, sink, allocator, &err_slot, true, true)
	}
	if intrinsics.expect(!ok, false) {
		if !dj.on_stack {
			write.out_drop(&dj.fj.out)
		}
		return nil, err_slot
	}
	if intrinsics.expect(dj.fj.out.err != nil, false) {
		werr := dj.fj.out.err
		if !dj.on_stack {
			write.out_drop(&dj.fj.out)
		}
		if aerr, is_oom := werr.(runtime.Allocator_Error); is_oom {
			return nil, aerr
		}
		return nil, werr
	}
	if intrinsics.expect(wopts.framing != .None, false) {
		if dj.on_stack {
			if dj.fj.out.cursor < dj.fj.out.size {
				dj.fj.out.buf[dj.fj.out.cursor] = '\n'
				dj.fj.out.cursor += 1
			} else if dump_spill_to_heap(&dj, 1) {
				write.put_byte(&dj.fj.out, '\n')
			}
		} else {
			write.put_byte(&dj.fj.out, '\n')
		}
	}
	if intrinsics.expect(dj.on_stack, true) {
		if intrinsics.expect(dj.fj.out.err != nil, false) {
			werr := dj.fj.out.err
			if aerr, is_oom := werr.(runtime.Allocator_Error); is_oom {
				return nil, aerr
			}
			return nil, werr
		}
		n := dj.fj.out.cursor
		if n == 0 {
			return nil, nil
		}
		raw, aerr := tape.alloc_exact(n, 1, allocator)
		if aerr != nil {
			return nil, aerr
		}
		intrinsics.mem_copy_non_overlapping(raw_data(raw), dj.stack_buf, n)
		return raw, nil
	}
	werr: write.Error
	text, werr = write.out_finish(&dj.fj.out)
	if werr != nil {
		if aerr, is_oom := werr.(runtime.Allocator_Error); is_oom {
			return nil, aerr
		}
		return nil, werr
	}
	return text, nil
}

@(private = "file", require_results)
dump_mode :: #force_no_inline proc(
	dj: ^Dump_Json, mv: model.Model_View, v: rawptr,
	opts: model.Dump_Opts, sink: ^model.Sink, allocator: runtime.Allocator,
	err_out: ^model.Error,
	$PRETTY, $ASCII: bool,
) -> bool {
	SLOP :: DUMP_PRETTY_SLOP when PRETTY else DUMP_COMPACT_SLOP
	SPLIT_FAST :: !PRETTY && !ASCII
	oom_buf: [SLOP]u8 = ---
	dj.fj.oom_scratch = &oom_buf[0]
	defer dj.fj.oom_scratch = nil

	put_string_sync :: #force_inline proc(dj: ^Dump_Json, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		when ASCII {
			return dump_put_string_ascii_sync(dj, buf, p, limit, s, slop)
		} else {
			return dump_put_string_utf8_sync(dj, buf, p, limit, s, slop)
		}
	}
	close_container :: #force_inline proc(dj: ^Dump_Json, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		buf, p, limit := buf, p, limit
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = dump_grow(dj, buf, p, SLOP, SLOP)
		}
		if is_obj {
			if aux == '{' {
				p[0], p[1] = '{', '}'
				return buf, p[2:], limit
			}
			when PRETTY {
				buf, p, limit, _ = dump_put_line(dj, buf, p, limit, depth, SLOP)
			}
			p[0] = '}'
			return buf, p[1:], limit
		}
		when PRETTY {
			if aux != 0 {
				buf, p, limit, _ = dump_put_line(dj, buf, p, limit, depth, SLOP)
			}
		}
		p[0] = ']'
		return buf, p[1:], limit
	}
	put_sep :: #force_inline proc(dj: ^Dump_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		p := p
		p[0] = ','
		p = p[aux^:]
		aux^ = 1
		when PRETTY {
			return dump_put_line(dj, buf, p, limit, depth, SLOP)
		} else {
			return buf, p, limit, false
		}
	}
	put_key_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
		when PRETTY {
			p[0], p[1] = ':', ' '
			return p[2:]
		} else {
			p[0] = ':'
			return p[1:]
		}
	}
	put_fast_key :: #force_inline proc(dj: ^Dump_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		buf, p, limit := buf, p, limit
		p[0] = u8(aux^)
		aux^ = ','
		p = p[1:]
		when PRETTY {
			buf, p, limit, _ = dump_put_line(dj, buf, p, limit, depth, SLOP)
		}
		p = p[typed.put_fast_bytes(p, src, size):]
		when PRETTY {
			p[0] = ' '
			return buf, p[1:], limit
		} else {
			return buf, p, limit
		}
	}
	put_member_key :: #force_inline proc(dj: ^Dump_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		buf, p, limit := buf, p, limit
		p[0] = u8(aux^)
		aux^ = ','
		p = p[1:]
		when PRETTY {
			buf, p, limit, _ = dump_put_line(dj, buf, p, limit, depth, SLOP)
		}
		if wrote := fast_put_string_inline(p, name); wrote > 0 {
			return buf, put_key_after(p[wrote:]), limit, true
		}
		ok: bool
		buf, p, limit, ok = put_string_sync(dj, buf, p, limit, name, SLOP)
		if !ok {
			return buf, p, limit, false
		}
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = dump_grow(dj, buf, p, SLOP, SLOP)
		}
		return buf, put_key_after(p), limit, true
	}

	return model.dump_direct_raw(
		mv, v, opts, sink, allocator, dj, err_out,
		SLOP, true, SPLIT_FAST,
		dump_buf_state, dump_sync_cursor, dump_grow, dump_has_err,
		dump_put_null, dump_put_bool, dump_put_i64, dump_put_u64, dump_put_f64, dump_put_f32, dump_put_raw_number,
		fast_put_string_inline, put_string_sync,
		dump_open_container, close_container, put_sep, put_fast_key, put_member_key,
	)
}

@(private = "file")
dump_buf_state :: #force_inline proc "contextless" (dj: ^Dump_Json, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	return fast_buf_state(&dj.fj, slop)
}

@(private = "file")
dump_sync_cursor :: #force_inline proc "contextless" (dj: ^Dump_Json, buf, p: [^]u8) {
	fast_sync_cursor(&dj.fj, buf, p)
}

@(private = "file")
dump_has_err :: #force_inline proc "contextless" (dj: ^Dump_Json) -> bool {
	return fast_has_err(&dj.fj)
}

@(private = "file", cold)
dump_spill_to_heap :: #force_no_inline proc(dj: ^Dump_Json, need: int) -> bool #no_bounds_check {
	written := dj.fj.out.cursor
	if need > max(int) - written {
		dj.fj.out.err = runtime.Allocator_Error.Out_Of_Memory
		dj.fj.out.cursor = 0
		return false
	}
	target := max(written + need, write.ROOM_MAX)
	heap_out: write.Out
	if err := write.out_start(&heap_out, dj.fj.out.allocator, {}, target); err != nil {
		dj.fj.out.err = err
		dj.fj.out.cursor = 0
		return false
	}
	if written > 0 {
		intrinsics.mem_copy_non_overlapping(heap_out.buf, dj.stack_buf, written)
	}
	heap_out.cursor = written
	dj.fj.out = heap_out
	dj.on_stack = false
	return true
}

@(private = "file", cold)
dump_grow :: #force_no_inline proc(dj: ^Dump_Json, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if dj.on_stack {
		dj.fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
		if !dump_spill_to_heap(dj, max(need, slop)) {
			s := dj.fj.oom_scratch
			return s, s, s
		}
		out := &dj.fj.out
		return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
	}
	return fast_grow(&dj.fj, buf, p, need, slop)
}

@(private = "file")
dump_put_line :: #force_inline proc(dj: ^Dump_Json, buf, p, limit: [^]u8, depth, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf, p, limit
	if intrinsics.expect(depth * dj.fj.width > DUMP_LINE_MAX && dj.on_stack, false) {
		dj.fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
		if !dump_spill_to_heap(dj, depth * dj.fj.width + slop + 16) {
			s := dj.fj.oom_scratch
			return s, s, s, true
		}
		out := &dj.fj.out
		buf = out.buf
		p = out.buf[out.cursor:]
		limit = out.buf[max(out.size - slop, 0):]
	}
	return fast_put_line(&dj.fj, buf, p, limit, depth, slop)
}

@(private = "file")
dump_put_string_sync :: #force_inline proc(dj: ^Dump_Json, buf, p, limit: [^]u8, s: string, slop: int, $ASCII: bool) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	// Fast path for medium clean ASCII strings (e.g. 33..512 B) directly into `(p, limit)` without syncing `dj.fj.out`.
	when !NO_SIMD && ODIN_ENDIAN == .Little {
		n := len(s)
		if n >= 16 && uintptr(n + 18) <= uintptr(limit) - uintptr(p) && uintptr(p) <= uintptr(limit) {
			src := raw_data(s)
			if src[0] < 0x80 {
				i := 0
				clean := true
				for ; i + 16 < n; i += 16 {
					v := kernel.load16(src[i:])
					if json_dirty16(v) {
						clean = false
						break
					}
					kernel.store16(p[1 + i:], v)
				}
				if clean {
					v := kernel.load16(src[n - 16:])
					if !json_dirty16(v) {
						kernel.store16(p[1 + n - 16:], v)
						p[0], p[1 + n] = '"', '"'
						return buf, p[n + 2:], limit, true
					}
				}
			}
		}
	} else {
		_ = kernel.load16
	}
	dj.fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if dj.on_stack {
		avail := dj.fj.out.size - dj.fj.out.cursor
		if len(s) > JSON_SEGMENT || 6 * len(s) + 116 + slop > avail {
			if !dump_spill_to_heap(dj, max(len(s) + 18 + slop, write.ROOM_MAX)) {
				sc := dj.fj.oom_scratch
				return sc, sc, sc, true
			}
		}
	}
	if !put_string_long_fast(&dj.fj.out, s, ASCII, true) {
		out := &dj.fj.out
		if intrinsics.expect(out.buf == nil, false) {
			sc := dj.fj.oom_scratch
			return sc, sc, sc, false
		}
		return out.buf, out.buf[out.cursor:], out.buf, false
	}
	out := &dj.fj.out
	if !dj.on_stack && out.size - out.cursor < slop {
		if out.err == nil {
			_ = write.room(out, slop)
		}
		if intrinsics.expect(out.buf == nil, false) {
			sc := dj.fj.oom_scratch
			return sc, sc, sc, true
		}
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}

@(private = "file")
dump_put_string_utf8_sync :: #force_no_inline proc(dj: ^Dump_Json, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	return dump_put_string_sync(dj, buf, p, limit, s, slop, false)
}

@(private = "file")
dump_put_string_ascii_sync :: #force_no_inline proc(dj: ^Dump_Json, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	return dump_put_string_sync(dj, buf, p, limit, s, slop, true)
}

@(private = "file", cold)
dump_put_raw_number :: #force_no_inline proc(dj: ^Dump_Json, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if !tape.is_json_number(transmute([]u8)text) {
		return buf, p, limit, false
	}
	dj.fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if dj.on_stack {
		avail := dj.fj.out.size - dj.fj.out.cursor
		if len(text) + slop > avail {
			if !dump_spill_to_heap(dj, len(text) + slop) {
				sc := dj.fj.oom_scratch
				return sc, sc, sc, true
			}
		}
	}
	write.put(&dj.fj.out, transmute([]u8)text)
	out := &dj.fj.out
	if !dj.on_stack && out.size - out.cursor < slop {
		if out.err == nil {
			_ = write.room(out, slop)
		}
		if intrinsics.expect(out.buf == nil, false) {
			sc := dj.fj.oom_scratch
			return sc, sc, sc, true
		}
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}

// Invariant: caller guarantees >= 4 writable bytes at `p`.
@(private = "file")
dump_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	intrinsics.unaligned_store((^u32le)(p), NULL_TEXT)
	return p[4:]
}

// Invariant: caller guarantees >= 8 writable bytes at `p`.
@(private = "file")
dump_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		intrinsics.unaligned_store((^u32le)(p), TRUE_TEXT)
		return p[4:]
	}
	intrinsics.unaligned_store((^u64le)(p), FALSE_TEXT)
	return p[5:]
}

// Invariant: caller guarantees >= 24 writable bytes at `p`.
@(private = "file")
dump_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

// Invariant: caller guarantees >= 24 writable bytes at `p`.
@(private = "file")
dump_put_u64 :: #force_inline proc "contextless" (p: [^]u8, v: u64) -> [^]u8 #no_bounds_check {
	return p[spell.put_u64(p, v):]
}

// Invariant: caller guarantees >= 32 writable bytes at `p`. Strips trailing `.0` to match `model.dump_document`.
@(private = "file")
dump_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	if !ok {
		return p, false
	}
	if n >= 2 && p[n - 2] == '.' && p[n - 1] == '0' {
		n -= 2
	}
	return p[n:], true
}

// Invariant: caller guarantees >= 32 writable bytes at `p`. Strips trailing `.0` to match `model.dump_document`.
@(private = "file")
dump_put_f32 :: #force_inline proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f32(p, f)
	if !ok {
		return p, false
	}
	if n >= 2 && p[n - 2] == '.' && p[n - 1] == '0' {
		n -= 2
	}
	return p[n:], true
}

// Invariant: caller guarantees >= 2 writable bytes at `p`.
@(private = "file")
dump_open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	if is_obj {
		if empty {
			p[0], p[1] = '{', '}'
			return p[2:], 0
		}
		return p, '{'
	}
	if empty {
		p[0], p[1] = '[', ']'
		return p[2:], 0
	}
	p[0] = '['
	return p[1:], 0
}
