// Streaming CBOR model loading and direct-buffer CBOR model dumping, with no intermediate `tape.Document`.
package cbor

import "base:intrinsics"
import "base:runtime"
import "core:io"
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
		return load_run(mv, src, out, S, true, model.Refusing_Loader, sink, opts, allocator) if lax else load_run(mv, src, out, S, false, model.Refusing_Loader, sink, opts, allocator)
	}
	return load_run(mv, src, out, S, true, model.Stream_Loader, sink, opts, allocator) if lax else load_run(mv, src, out, S, false, model.Stream_Loader, sink, opts, allocator)
}

@(private)
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, $LAX: bool, $H: typeid, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	build_fb :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) { return build(src, S, opts, a) }
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.loader_hook(h, s, t, number_in_place) }
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
	}
	return model.load_stream_one(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, H, walk, build_fb)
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

@(private, require_results)
dump_raw :: proc(
	mv: model.Model_View, v: rawptr, dst: io.Writer, spec: Spec,
	opts: model.Dump_Opts, sink: ^model.Sink, allocator: runtime.Allocator,
) -> (text: []u8, err: model.Error) {
	if mv.plan == nil {
		return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}}
	}
	stack_buf: [DUMP_STACK_BYTES]u8 = ---
	oom_buf: [CBOR_SLOP]u8 = ---
	fc: Fast_Cbor
	fc.oom_scratch = &oom_buf[0]
	defer fc.oom_scratch = nil
	if oerr := write.fast_start_stack(&fc.fast, &stack_buf[0], DUMP_STACK_BYTES, dst, allocator); oerr != nil {
		return nil, oerr
	}

	err_slot: model.Error
	ok := dump_mode(&fc, mv, v, opts, sink, allocator, &err_slot, true) if spec == .Cbor else dump_mode(&fc, mv, v, opts, sink, allocator, &err_slot, false)
	return model.dump_finish_fast(&fc.fast, ok, err_slot)
}

@(private = "file", require_results)
dump_mode :: #force_no_inline proc(
	fc: ^Fast_Cbor, mv: model.Model_View, v: rawptr,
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
	close_container :: #force_inline proc(fc: ^Fast_Cbor, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_, _, _ = is_obj, aux, depth
		when INDEFINITE {
			buf, p, limit := buf, p, limit
			if uintptr(p) > uintptr(limit) {
				buf, p, limit = cbor_grow(fc, buf, p, CBOR_SLOP, CBOR_SLOP)
			}
			p[0] = 0xFF
			return buf, p[1:], limit
		} else {
			return buf, p, limit
		}
	}

	return model.dump_direct_raw(
		mv, v, opts, sink, allocator, fc, err_out,
		CBOR_SLOP, true, true, NEEDS_COUNT,
		cbor_buf_state, cbor_sync_cursor, cbor_grow, cbor_has_err,
		cbor_put_null, cbor_put_bool, cbor_put_i64_ptr, dump_put_u64, dump_put_f64, dump_put_f32, dump_put_raw_number,
		cbor_put_text_inline, cbor_put_string_sync,
		open_container, close_container, dump_noop_sep, dump_put_fast_key, dump_put_member_key,
	)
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
dump_noop_sep :: #force_inline proc(fc: ^Fast_Cbor, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) {
	_, _, _ = fc, aux, depth
	return buf, p, limit, false
}

// Emits a pre-validated struct field key from `plan.quoted_keys` (`'"' + name + '"' + ':'`, padded by 16 trailing bytes).
@(private = "file")
dump_put_fast_key :: #force_inline proc(fc: ^Fast_Cbor, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_, _, _ = fc, aux, depth
	n := size - 3
	if intrinsics.expect(n < 24, true) {
		p[0] = 0x60 | u8(n)
		return buf, p[1 + typed.put_fast_bytes(p[1:], src[1:], n):], limit
	}
	p[0], p[1] = 0x78, u8(n)
	return buf, p[2 + typed.put_fast_bytes(p[2:], src[1:], n):], limit
}

@(private = "file")
dump_put_member_key :: #force_inline proc(fc: ^Fast_Cbor, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_, _ = aux, depth
	if wrote := cbor_put_text_inline(p, name); wrote > 0 {
		return buf, p[wrote:], limit, true
	}
	return cbor_put_string_sync(fc, buf, p, limit, name, CBOR_SLOP)
}

@(private = "file", cold)
dump_put_raw_number :: #force_no_inline proc(fc: ^Fast_Cbor, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if intrinsics.expect(fc.out.err != nil, false) {
		sc := fc.oom_scratch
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
		fc.out.cursor = int(intrinsics.ptr_sub(p, buf))
		// Bignum of <= 4096 decimal digits takes at most 1 + 3 + 1792 = 1796 bytes.
		if !write.fast_ensure_heap(&fc.fast, 1800 + slop) {
			sc := fc.oom_scratch
			return sc, sc, sc, true
		}
		if !put_bignum(&fc.out, text) {
			return write.fast_resync_fail(&fc.fast)
		}
		return write.fast_resync_room(&fc.fast, slop)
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
