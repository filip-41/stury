// Streaming CBOR model loading and direct-buffer CBOR model dumping, with no intermediate `tape.Document`.
package cbor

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

// Loads `src`, a CBOR item of `spec`, directly into `out` according to compiled model `m`
// by streaming tokens over the format walk with zero intermediate `tape.Document` allocation.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Cbor,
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
	case .Cbor:          return load_as(mv, src, out, .Cbor, lax, refuse, sink, opts, allocator)
	case .Preferred:     return load_as(mv, src, out, .Preferred, lax, refuse, sink, opts, allocator)
	case .Deterministic: return load_as(mv, src, out, .Deterministic, lax, refuse, sink, opts, allocator)
	case .Length_First:  return load_as(mv, src, out, .Length_First, lax, refuse, sink, opts, allocator)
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

// Dumps `v` according to compiled model `m` as CBOR bytes of `spec` in a buffer from `allocator`.
// Under `.Cbor` and `.Preferred` (without `wopts.sort_keys` and at `tape.ROOT`), writes straight into the output
// buffer (indefinite containers for `.Cbor`, definite-length preferred containers for `.Preferred`) with no
// intermediate `tape.Document`; `.Deterministic`, `.Length_First`, `sort_keys`, and non-root nodes delegate to
// `model.dump` + `cbor.write`.
@(require_results)
dump :: #force_inline proc(
	m: ^model.Model($T), v: ^T, spec := Spec.Cbor, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> (text: []u8, err: model.Error) {
	if m == nil || v == nil { return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_cbor_write_opts(u8(spec), wopts); werr != nil { return nil, werr }
	if (spec != .Cbor && spec != .Preferred) || wopts.sort_keys || wopts.node != tape.ROOT {
		return model.dump(m, v, DUMP_WRITERS[spec], opts, wopts, sink, allocator)
	}
	return dump_raw(model.model_view(m), rawptr(v), {}, spec, opts, sink, allocator)
}

// `dump` into `w`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink
// the sink may hold a prefix of the item.
@(require_results)
dump_to :: #force_inline proc(
	w: io.Writer, m: ^model.Model($T), v: ^T, spec := Spec.Cbor, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	if w.procedure == nil { return write.Error(tape.Bad_Option{"sink"}) }
	if m == nil || v == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_cbor_write_opts(u8(spec), wopts); werr != nil { return werr }
	if (spec != .Cbor && spec != .Preferred) || wopts.sort_keys || wopts.node != tape.ROOT {
		return model.dump_stream(w, m, v, DUMP_SINK_WRITERS[spec], opts, wopts, sink, allocator)
	}
	_, err := dump_raw(model.model_view(m), rawptr(v), w, spec, opts, sink, allocator)
	return err
}

@(private = "file", rodata)
DUMP_WRITERS := [Spec]model.Format_Write_Proc{
	.Cbor          = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return write.to_buffer(doc, u8(Spec.Cbor), opts, a, write_out) },
	.Preferred     = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return write.to_buffer(doc, u8(Spec.Preferred), opts, a, write_out) },
	.Deterministic = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return write.to_buffer(doc, u8(Spec.Deterministic), opts, a, write_out) },
	.Length_First  = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return write.to_buffer(doc, u8(Spec.Length_First), opts, a, write_out) },
}

@(private = "file", rodata)
DUMP_SINK_WRITERS := [Spec]model.Format_Write_To_Proc{
	.Cbor          = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return write.to_sink(w, doc, u8(Spec.Cbor), opts, a, write_out) },
	.Preferred     = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return write.to_sink(w, doc, u8(Spec.Preferred), opts, a, write_out) },
	.Deterministic = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return write.to_sink(w, doc, u8(Spec.Deterministic), opts, a, write_out) },
	.Length_First  = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return write.to_sink(w, doc, u8(Spec.Length_First), opts, a, write_out) },
}

@(private = "file")
DUMP_STACK_BYTES :: write.ROOM_MAX

@(private = "file")
Dump_Cbor :: struct {
	fc:        Fast_Cbor,
	stack_buf: [^]u8,
	on_stack:  bool,
}

@(private, require_results)
dump_raw :: proc(
	mv: model.Model_View, v: rawptr, dst: io.Writer, spec: Spec,
	opts: model.Dump_Opts, sink: ^model.Sink, allocator: runtime.Allocator,
) -> (text: []u8, err: model.Error) {
	lift_write_err :: #force_inline proc "contextless" (werr: write.Error) -> model.Error {
		if aerr, is_oom := werr.(runtime.Allocator_Error); is_oom {
			return aerr
		}
		return werr
	}
	if mv.plan == nil {
		return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}}
	}
	stack_buf: [DUMP_STACK_BYTES]u8 = ---
	oom_buf: [CBOR_SLOP]u8 = ---
	dc: Dump_Cbor
	dc.fc.oom_scratch = &oom_buf[0]
	defer dc.fc.oom_scratch = nil
	if dst.procedure != nil {
		if oerr := write.out_start(&dc.fc.out, allocator, dst, 0); oerr != nil {
			return nil, oerr
		}
	} else {
		dc.fc.out = {buf = &stack_buf[0], size = DUMP_STACK_BYTES, allocator = allocator}
		dc.stack_buf = &stack_buf[0]
		dc.on_stack = true
	}

	err_slot: model.Error
	ok := dump_mode(&dc, mv, v, opts, sink, allocator, &err_slot, true) if spec == .Cbor else dump_mode(&dc, mv, v, opts, sink, allocator, &err_slot, false)
	if intrinsics.expect(!ok, false) {
		if !dc.on_stack {
			write.out_drop(&dc.fc.out)
		}
		return nil, err_slot
	}
	if intrinsics.expect(dc.fc.out.err != nil, false) {
		werr := dc.fc.out.err
		if !dc.on_stack {
			write.out_drop(&dc.fc.out)
		}
		return nil, lift_write_err(werr)
	}
	if intrinsics.expect(dc.on_stack, true) {
		n := dc.fc.out.cursor
		if n == 0 {
			return nil, nil
		}
		raw, aerr := tape.alloc_exact(n, 1, allocator)
		if aerr != nil {
			return nil, aerr
		}
		intrinsics.mem_copy_non_overlapping(raw_data(raw), dc.stack_buf, n)
		return raw, nil
	}
	werr: write.Error
	text, werr = write.out_finish(&dc.fc.out)
	if werr != nil {
		return nil, lift_write_err(werr)
	}
	return text, nil
}

@(private = "file", require_results)
dump_mode :: #force_no_inline proc(
	dc: ^Dump_Cbor, mv: model.Model_View, v: rawptr,
	opts: model.Dump_Opts, sink: ^model.Sink, allocator: runtime.Allocator,
	err_out: ^model.Error, $INDEFINITE: bool,
) -> bool {
	NEEDS_COUNT :: !INDEFINITE

	open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, empty: bool, count: u64) -> ([^]u8, u32) #no_bounds_check {
		major := u8(5) if is_obj else u8(4)
		if empty {
			return cbor_put_empty(p, major, INDEFINITE), 0
		}
		return cbor_put_open(p, major, count, INDEFINITE), 0
	}
	close_container :: #force_inline proc(dc: ^Dump_Cbor, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_, _, _ = is_obj, aux, depth
		when INDEFINITE {
			buf, p, limit := buf, p, limit
			if uintptr(p) > uintptr(limit) {
				buf, p, limit = dump_grow(dc, buf, p, CBOR_SLOP, CBOR_SLOP)
			}
			p[0] = 0xFF
			return buf, p[1:], limit
		} else {
			return buf, p, limit
		}
	}

	return model.dump_direct_raw(
		mv, v, opts, sink, allocator, dc, err_out,
		CBOR_SLOP, true, true, NEEDS_COUNT,
		dump_buf_state, dump_sync_cursor, dump_grow, dump_has_err,
		cbor_put_null, cbor_put_bool, cbor_put_i64_ptr, dump_put_u64, dump_put_f64, dump_put_f32, dump_put_raw_number,
		cbor_put_text_inline, dump_put_string_sync,
		open_container, close_container, dump_noop_sep, dump_put_fast_key, dump_put_member_key,
	)
}

@(private = "file")
dump_buf_state :: #force_inline proc "contextless" (dc: ^Dump_Cbor, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	return cbor_buf_state(&dc.fc, slop)
}

@(private = "file")
dump_sync_cursor :: #force_inline proc "contextless" (dc: ^Dump_Cbor, buf, p: [^]u8) {
	cbor_sync_cursor(&dc.fc, buf, p)
}

@(private = "file")
dump_has_err :: #force_inline proc "contextless" (dc: ^Dump_Cbor) -> bool {
	return cbor_has_err(&dc.fc)
}

@(private = "file", cold)
dump_spill_to_heap :: #force_no_inline proc(dc: ^Dump_Cbor, need: int) -> bool #no_bounds_check {
	written := dc.fc.out.cursor
	if need > max(int) - written {
		dc.fc.out.err = runtime.Allocator_Error.Out_Of_Memory
		dc.fc.out.cursor = 0
		return false
	}
	target := max(written + need, write.ROOM_MAX)
	heap_out: write.Out
	if err := write.out_start(&heap_out, dc.fc.out.allocator, {}, target); err != nil {
		dc.fc.out.err = err
		dc.fc.out.cursor = 0
		return false
	}
	if written > 0 {
		intrinsics.mem_copy_non_overlapping(heap_out.buf, dc.stack_buf, written)
	}
	heap_out.cursor = written
	dc.fc.out = heap_out
	dc.on_stack = false
	return true
}

@(private = "file", cold)
dump_grow :: #force_no_inline proc(dc: ^Dump_Cbor, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if dc.on_stack {
		dc.fc.out.cursor = int(intrinsics.ptr_sub(p, buf))
		if !dump_spill_to_heap(dc, max(need, slop)) {
			s := dc.fc.oom_scratch
			return s, s, s
		}
		out := &dc.fc.out
		return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
	}
	return cbor_grow(&dc.fc, buf, p, need, slop)
}

@(private = "file")
dump_put_u64 :: #force_inline proc "contextless" (p: [^]u8, v: u64) -> [^]u8 #no_bounds_check {
	return p[cbor_put_head(p, 0, v):]
}

// Model contract refuses non-finite floats with `.Non_Finite`.
@(private = "file")
dump_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	if (transmute(u64)f >> 52) & 0x7FF == 0x7FF {
		return p, false
	}
	return p[cbor_put_f64(p, f):], true
}

@(private = "file")
dump_put_f32 :: #force_inline proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool) #no_bounds_check {
	if (transmute(u32)f >> 23) & 0xFF == 0xFF {
		return p, false
	}
	return p[cbor_put_f32(p, f):], true
}

@(private = "file")
dump_noop_sep :: #force_inline proc(dc: ^Dump_Cbor, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) {
	_, _, _ = dc, aux, depth
	return buf, p, limit, false
}

// Emits a pre-validated struct field key from `plan.quoted_keys` (`'"' + name + '"' + ':'`, padded by 16 trailing bytes).
@(private = "file")
dump_put_fast_key :: #force_inline proc(dc: ^Dump_Cbor, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_, _, _ = dc, aux, depth
	n := size - 3
	if intrinsics.expect(n < 24, true) {
		p[0] = 0x60 | u8(n)
		return buf, p[1 + typed.put_fast_bytes(p[1:], src[1:], n):], limit
	}
	p[0], p[1] = 0x78, u8(n)
	return buf, p[2 + typed.put_fast_bytes(p[2:], src[1:], n):], limit
}

@(private = "file")
dump_put_member_key :: #force_inline proc(dc: ^Dump_Cbor, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_, _ = aux, depth
	if wrote := cbor_put_text_inline(p, name); wrote > 0 {
		return buf, p[wrote:], limit, true
	}
	return dump_put_string_sync(dc, buf, p, limit, name, CBOR_SLOP)
}

@(private = "file")
dump_put_string_sync :: #force_no_inline proc(dc: ^Dump_Cbor, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if intrinsics.expect(dc.fc.out.err != nil, false) {
		sc := dc.fc.oom_scratch
		return sc, sc, sc, true
	}
	n := len(s)
	when !kernel.NO_SIMD && ODIN_ENDIAN == .Little {
		if n >= 24 && n <= 255 && uintptr(p) <= uintptr(limit) && uintptr(2 + n) <= uintptr(limit) - uintptr(p) {
			src := raw_data(s)
			dst := p[2:]
			acc := kernel.load16(src)
			kernel.store16(dst, acc)
			for k := 16; k + 16 < n; k += 16 {
				v := kernel.load16(src[k:])
				acc |= v
				kernel.store16(dst[k:], v)
			}
			tail := kernel.load16(src[n - 16:])
			acc |= tail
			kernel.store16(dst[n - 16:], tail)
			if !kernel.is_ascii16(acc) {
				if _, ok := kernel.utf8_valid_fast(transmute([]u8)s); !ok {
					return buf, p, limit, false
				}
			}
			p[0], p[1] = 0x78, u8(n)
			return buf, p[2 + n:], limit, true
		}
	}
	if _, ok := kernel.utf8_valid_fast(transmute([]u8)s); !ok {
		return buf, p, limit, false
	}
	// Fast path when `s` fits directly in remaining room ahead of `p` with `slop` to spare.
	if uintptr(p) <= uintptr(limit) && uintptr(9 + n) <= uintptr(limit) - uintptr(p) {
		hl := cbor_put_head(p, 3, u64(n))
		if n > 0 {
			intrinsics.mem_copy_non_overlapping(p[hl:], raw_data(s), n)
		}
		return buf, p[hl + n:], limit, true
	}
	dc.fc.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if dc.on_stack {
		avail := dc.fc.out.size - dc.fc.out.cursor
		if n > max(int) - 9 - slop || 9 + n + slop > avail {
			need := max(n + 9 + slop, write.ROOM_MAX) if n <= max(int) - 9 - slop else max(int)
			if !dump_spill_to_heap(dc, need) {
				sc := dc.fc.oom_scratch
				return sc, sc, sc, true
			}
		} else {
			out := &dc.fc.out
			hl := cbor_put_head(out.buf[out.cursor:], 3, u64(n))
			out.cursor += hl
			if n > 0 {
				intrinsics.mem_copy_non_overlapping(out.buf[out.cursor:], raw_data(s), n)
				out.cursor += n
			}
			return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
		}
	}
	put_head(&dc.fc.out, 3, u64(n))
	write.put(&dc.fc.out, transmute([]u8)s)
	return cbor_resync_room(&dc.fc, slop, true)
}

@(private = "file", cold)
dump_put_raw_number :: #force_no_inline proc(dc: ^Dump_Cbor, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if intrinsics.expect(dc.fc.out.err != nil, false) {
		sc := dc.fc.oom_scratch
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
	if number.kind == .Wide || (number.kind == .Float && is_integer_text(text)) {
		digits := text[1:] if len(text) > 0 && text[0] == '-' else text
		if !is_integer_text(text) || len(digits) == 0 || len(digits) > 4096 {
			return buf, p, limit, false
		}
		dc.fc.out.cursor = int(intrinsics.ptr_sub(p, buf))
		// Bignum of <= 4096 decimal digits takes at most 1 + 3 + 1792 = 1796 bytes.
		if dc.on_stack {
			avail := dc.fc.out.size - dc.fc.out.cursor
			if 1800 + slop > avail {
				if !dump_spill_to_heap(dc, 1800 + slop) {
					sc := dc.fc.oom_scratch
					return sc, sc, sc, true
				}
			}
		}
		if !put_bignum(&dc.fc.out, text) {
			return cbor_resync_fail(&dc.fc)
		}
		return cbor_resync_room(&dc.fc, slop, !dc.on_stack)
	}
	switch number.kind {
	case .Int:
		return buf, p[cbor_put_i64(p, i64(number.bits)):], limit, true
	case .Uint:
		return buf, p[cbor_put_head(p, 0, number.bits):], limit, true
	case .Float:
		return buf, p[cbor_put_f64(p, transmute(f64)number.bits):], limit, true
	case .Wide:
	}
	return buf, p, limit, false
}
