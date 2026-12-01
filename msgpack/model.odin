// Streaming MessagePack model loading and direct-buffer MessagePack model dumping, with no intermediate `tape.Document`.
package msgpack

import "base:intrinsics"
import "base:runtime"
import "core:encoding/endian"
import "core:io"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import "stury:lib/schema/model"

// Loads `src`, a MessagePack item of `spec`, directly into `out` according to compiled model `m`
// by streaming tokens over the format walk with zero intermediate `tape.Document` allocation.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Msgpack,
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
	case .Msgpack: return load_as(mv, src, out, .Msgpack, lax, refuse, sink, opts, allocator)
	case .Compact: return load_as(mv, src, out, .Compact, lax, refuse, sink, opts, allocator)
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
			on :: #force_inline proc "contextless" (h: ^model.Refusing_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.refusing_loader_hook(h, s, t, number_in_place) }
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
		}
		return model.load_stream_raw(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, walk_unused, walk_refusing, build_fb)
	} else {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^model.Stream_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			on :: #force_inline proc "contextless" (h: ^model.Stream_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.stream_loader_hook(h, s, t, number_in_place) }
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
		}
		walk_refusing_unused :: proc "contextless" (src: []u8, opts: Options, h: ^model.Refusing_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return 0, nil, false
		}
		return model.load_stream_raw(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, walk, walk_refusing_unused, build_fb)
	}
}

// Dumps `v` according to compiled model `m` as MessagePack of `spec` in a buffer from `allocator`.
// Without `wopts.sort_keys` and at `tape.ROOT`, writes canonical shortest MessagePack straight into the
// output buffer with no intermediate `tape.Document`; `sort_keys` and non-root nodes delegate to `model.dump`.
@(require_results)
dump :: #force_inline proc(
	m: ^model.Model($T), v: ^T, spec := Spec.Msgpack, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> (item: []u8, err: model.Error) {
	if m == nil || v == nil { return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_write_opts(u8(spec), wopts); werr != nil { return nil, werr }
	if wopts.sort_keys || wopts.node != tape.ROOT {
		fn := dump_write_compact if spec == .Compact else dump_write_msgpack
		return model.dump(m, v, fn, opts, wopts, sink, allocator)
	}
	return dump_raw(model.model_view(m), rawptr(v), {}, opts, sink, allocator)
}

// `dump` into `w`, through a buffer of `write.SINK_BYTES` from `allocator`.
@(require_results)
dump_to :: #force_inline proc(
	w: io.Writer, m: ^model.Model($T), v: ^T, spec := Spec.Msgpack, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	if w.procedure == nil { return Write_Error(tape.Bad_Option{"sink"}) }
	if m == nil || v == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_write_opts(u8(spec), wopts); werr != nil { return werr }
	if wopts.sort_keys || wopts.node != tape.ROOT {
		fn := dump_write_compact_to if spec == .Compact else dump_write_msgpack_to
		return model.dump_stream(w, m, v, fn, opts, wopts, sink, allocator)
	}
	_, err := dump_raw(model.model_view(m), rawptr(v), w, opts, sink, allocator)
	return err
}

@(private = "file")
dump_write_msgpack :: proc(doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) {
	return write(doc, .Msgpack, opts, allocator)
}

@(private = "file")
dump_write_compact :: proc(doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) {
	return write(doc, .Compact, opts, allocator)
}

@(private = "file")
dump_write_msgpack_to :: proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, Write_Error) {
	return write_to(w, doc, .Msgpack, opts, allocator)
}

@(private = "file")
dump_write_compact_to :: proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, Write_Error) {
	return write_to(w, doc, .Compact, opts, allocator)
}

@(private = "file")
DUMP_STACK_BYTES :: ops_write.ROOM_MAX

@(private = "file")
Dump_Msgpack :: struct {
	fm:        Fast_Msgpack,
	stack_buf: [^]u8,
	on_stack:  bool,
}

@(private, require_results)
dump_raw :: proc(
	mv: model.Model_View, v: rawptr, dst: io.Writer,
	opts: model.Dump_Opts, sink: ^model.Sink, allocator: runtime.Allocator,
) -> (item: []u8, err: model.Error) {
	lift_write_err :: #force_inline proc "contextless" (werr: ops_write.Error) -> model.Error {
		if aerr, is_oom := werr.(runtime.Allocator_Error); is_oom {
			return aerr
		}
		return werr
	}
	if mv.plan == nil {
		return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}}
	}
	stack_buf: [DUMP_STACK_BYTES]u8 = ---
	oom_buf: [MP_SLOP]u8 = ---
	dm: Dump_Msgpack
	dm.fm.oom_scratch = &oom_buf[0]
	defer dm.fm.oom_scratch = nil
	if dst.procedure != nil {
		if oerr := ops_write.out_start(&dm.fm.out, allocator, dst, 0); oerr != nil {
			return nil, oerr
		}
	} else {
		dm.fm.out = {buf = &stack_buf[0], size = DUMP_STACK_BYTES, allocator = allocator}
		dm.stack_buf = &stack_buf[0]
		dm.on_stack = true
	}

	err_slot: model.Error
	ok := model.dump_direct_raw(
		mv, v, opts, sink, allocator, &dm, &err_slot,
		MP_SLOP, true, true, true,
		dump_buf_state, dump_sync_cursor, dump_grow, dump_has_err,
		dump_put_null, dump_put_bool, dump_put_i64, dump_put_u64, dump_put_f64, dump_put_f32, dump_put_raw_number,
		mp_put_string_inline, dump_put_string_sync,
		dump_open_container, dump_noop_close, dump_noop_sep, dump_put_fast_key, dump_put_member_key,
	)
	if intrinsics.expect(!ok, false) {
		if !dm.on_stack {
			ops_write.out_drop(&dm.fm.out)
		}
		return nil, err_slot
	}
	if intrinsics.expect(dm.fm.out.err != nil, false) {
		werr := dm.fm.out.err
		if !dm.on_stack {
			ops_write.out_drop(&dm.fm.out)
		}
		return nil, lift_write_err(werr)
	}
	if intrinsics.expect(dm.on_stack, true) {
		n := dm.fm.out.cursor
		if n == 0 {
			return nil, nil
		}
		raw, aerr := tape.alloc_exact(n, 1, allocator)
		if aerr != nil {
			return nil, aerr
		}
		intrinsics.mem_copy_non_overlapping(raw_data(raw), dm.stack_buf, n)
		return raw, nil
	}
	werr: ops_write.Error
	item, werr = ops_write.out_finish(&dm.fm.out)
	if werr != nil {
		return nil, lift_write_err(werr)
	}
	return item, nil
}

@(private = "file")
dump_buf_state :: #force_inline proc "contextless" (dm: ^Dump_Msgpack, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	return mp_buf_state(&dm.fm, slop)
}

@(private = "file")
dump_sync_cursor :: #force_inline proc "contextless" (dm: ^Dump_Msgpack, buf, p: [^]u8) {
	mp_sync_cursor(&dm.fm, buf, p)
}

@(private = "file")
dump_has_err :: #force_inline proc "contextless" (dm: ^Dump_Msgpack) -> bool {
	return mp_has_err(&dm.fm)
}

@(private = "file", cold)
dump_spill_to_heap :: #force_no_inline proc(dm: ^Dump_Msgpack, need: int) -> bool #no_bounds_check {
	written := dm.fm.out.cursor
	if need > max(int) - written {
		dm.fm.out.err = runtime.Allocator_Error.Out_Of_Memory
		dm.fm.out.cursor = 0
		return false
	}
	target := max(written + need, ops_write.ROOM_MAX)
	heap_out: ops_write.Out
	if err := ops_write.out_start(&heap_out, dm.fm.out.allocator, {}, target); err != nil {
		dm.fm.out.err = err
		dm.fm.out.cursor = 0
		return false
	}
	if written > 0 {
		intrinsics.mem_copy_non_overlapping(heap_out.buf, dm.stack_buf, written)
	}
	heap_out.cursor = written
	dm.fm.out = heap_out
	dm.on_stack = false
	return true
}

@(private = "file", cold)
dump_grow :: #force_no_inline proc(dm: ^Dump_Msgpack, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if dm.on_stack {
		dm.fm.out.cursor = int(intrinsics.ptr_sub(p, buf))
		if !dump_spill_to_heap(dm, max(need, slop)) {
			s := dm.fm.oom_scratch
			return s, s, s
		}
		out := &dm.fm.out
		return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
	}
	return mp_grow(&dm.fm, buf, p, need, slop)
}

@(private = "file")
dump_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	p[0] = 0xc0
	return p[1:]
}

@(private = "file")
dump_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	p[0] = 0xc3 if b else 0xc2
	return p[1:]
}

@(private = "file")
dump_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[encode_i64(p, v):]
}

@(private = "file")
dump_put_u64 :: #force_inline proc "contextless" (p: [^]u8, v: u64) -> [^]u8 #no_bounds_check {
	return p[encode_u64(p, v):]
}

// Model contract refuses non-finite floats with `.Non_Finite`.
@(private = "file")
dump_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	bits := transmute(u64)f
	if (bits >> 52) & 0x7FF == 0x7FF {
		return p, false
	}
	return p[encode_float_bits(p, bits):], true
}

@(private = "file")
dump_put_f32 :: #force_inline proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool) #no_bounds_check {
	bits := transmute(u32)f
	if (bits >> 23) & 0xFF == 0xFF {
		return p, false
	}
	p[0] = 0xca
	endian.unchecked_put_u32be(p[1:5], bits)
	return p[5:], true
}

@(private = "file")
dump_open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, empty: bool, count: u64) -> ([^]u8, u32) #no_bounds_check {
	_ = empty
	return p[encode_container_head(p, is_obj, u32(count)):], 0
}

@(private = "file")
dump_noop_close :: #force_inline proc(dm: ^Dump_Msgpack, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) {
	_, _, _, _ = dm, is_obj, aux, depth
	return buf, p, limit
}

@(private = "file")
dump_noop_sep :: #force_inline proc(dm: ^Dump_Msgpack, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) {
	_, _, _ = dm, aux, depth
	return buf, p, limit, false
}

// `plan.quoted_keys` stores `"<name>":` (clean ASCII, `3 <= size <= 255`, with 16-byte tail pad).
@(private = "file")
dump_put_fast_key :: #force_inline proc(dm: ^Dump_Msgpack, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_, _, _ = dm, aux, depth
	n := size - 3
	if n <= 31 {
		p[0] = 0xa0 | u8(n)
		return buf, p[1 + typed.put_fast_bytes(p[1:], src[1:], n):], limit
	}
	p[0], p[1] = 0xd9, u8(n)
	return buf, p[2 + typed.put_fast_bytes(p[2:], src[1:], n):], limit
}

@(private = "file")
dump_put_member_key :: #force_inline proc(dm: ^Dump_Msgpack, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_, _ = aux, depth
	if wrote := mp_put_string_inline(p, name); wrote > 0 {
		return buf, p[wrote:], limit, true
	}
	return dump_put_string_sync(dm, buf, p, limit, name, MP_SLOP)
}

@(private = "file", cold)
dump_put_string_sync :: #force_no_inline proc(dm: ^Dump_Msgpack, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if intrinsics.expect(dm.fm.out.err != nil, false) {
		sc := dm.fm.oom_scratch
		return sc, sc, sc, true
	}
	if u64(len(s)) > u64(max(u32)) {
		return buf, p, limit, false
	}
	if _, ok := kernel.utf8_valid_fast(transmute([]u8)s); !ok {
		return buf, p, limit, false
	}
	n := len(s)
	if uintptr(p) <= uintptr(limit) && uintptr(5 + n) <= uintptr(limit) - uintptr(p) {
		hl := encode_str_head(p, u32(n))
		if n > 0 {
			intrinsics.mem_copy_non_overlapping(p[hl:], raw_data(s), n)
		}
		return buf, p[hl + n:], limit, true
	}
	dm.fm.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if dm.on_stack {
		avail := dm.fm.out.size - dm.fm.out.cursor
		if n > max(int) - 5 - slop || 5 + n + slop > avail {
			need := max(n + 5 + slop, ops_write.ROOM_MAX) if n <= max(int) - 5 - slop else max(int)
			if !dump_spill_to_heap(dm, need) {
				sc := dm.fm.oom_scratch
				return sc, sc, sc, true
			}
		} else {
			out := &dm.fm.out
			hl := encode_str_head(out.buf[out.cursor:], u32(n))
			out.cursor += hl
			if n > 0 {
				intrinsics.mem_copy_non_overlapping(out.buf[out.cursor:], raw_data(s), n)
				out.cursor += n
			}
			return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
		}
	}
	put_str_head(&dm.fm.out, u32(n))
	ops_write.put(&dm.fm.out, transmute([]u8)s)
	return mp_resync_room(&dm.fm, slop)
}

@(private = "file", cold)
dump_put_raw_number :: #force_no_inline proc(dm: ^Dump_Msgpack, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = slop
	if intrinsics.expect(dm.fm.out.err != nil, false) {
		sc := dm.fm.oom_scratch
		return sc, sc, sc, true
	}
	number: spell.Number
	ok := false
	if tape.is_json_number(transmute([]u8)text) {
		number, ok = spell.number_strict(transmute([]u8)text, 0, u64(len(text)))
	}
	if !ok {
		return buf, p, limit, false
	}
	switch number.kind {
	case .Int:
		return buf, p[encode_i64(p, i64(number.bits)):], limit, true
	case .Uint:
		return buf, p[encode_u64(p, number.bits):], limit, true
	case .Float:
		return buf, p[encode_float_bits(p, number.bits):], limit, true
	case .Wide:
		return buf, p, limit, false
	}
	return buf, p, limit, false
}
