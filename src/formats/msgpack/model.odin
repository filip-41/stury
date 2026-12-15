// Streaming MessagePack schema validation (`check`), model loading (`load`), and direct-buffer model dumping (`dump`),
// with no intermediate `tape.Document`.
package msgpack

import "base:intrinsics"
import "base:runtime"
import "core:encoding/endian"
import "core:io"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/model"

// Validates `src` against compiled schema `plan` by streaming tokens without building a `tape.Document`.
@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Msgpack, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	hook.probe_stack(READ_STACK)
	switch spec {
	case .Msgpack:
		return check_spec(src, plan, .Msgpack, opts, sink, allocator)
	case .Compact:
		return check_spec(src, plan, .Compact, opts, sink, allocator)
	}
	return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
}

@(private = "file")
check_spec :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, opts: schema_check.Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	if opts.dups == .Refuse {
		return check_as(src, plan, S, true, true, opts, sink, allocator)
	}
	when S == .Msgpack {
		return check_as(src, plan, S, true, false, opts, sink, allocator) if opts.budget.steps != 0 else check_as(src, plan, S, false, false, opts, sink, allocator)
	} else {
		return check_as(src, plan, S, true, false, opts, sink, allocator)
	}
}

@(private = "file")
check_as :: #force_no_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, $LAX, $REFUSE: bool, opts: schema_check.Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, seed = opts.seed}
	when REFUSE {
		walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Refusing_Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, schema_check.refusing_hook)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Refusing_Checker, walk_fn)
	} else {
		walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, schema_check.checker_hook)
		}
		build_last :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return build(src, S, opts, a)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Checker, walk_fn, build_last)
	}
}

// Loads `src`, a MessagePack item of `spec`, into `out` according to compiled model `m`
// by streaming tokens over the format walk without building a `tape.Document`.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Msgpack,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
) -> model.Error {
	if m == nil || out == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_raw(model.model_view(m), src, rawptr(out), spec, sink, opts, allocator)
}

@(private = "file")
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

@(private = "file")
load_as :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, lax, refuse: bool, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	if refuse {
		return load_run(mv, src, out, S, true, model.Refusing_Loader, sink, opts, allocator) if lax else load_run(mv, src, out, S, false, model.Refusing_Loader, sink, opts, allocator)
	}
	return load_run(mv, src, out, S, true, model.Stream_Loader, sink, opts, allocator) if lax else load_run(mv, src, out, S, false, model.Stream_Loader, sink, opts, allocator)
}

@(private = "file")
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

@(private = "file", require_results)
dump_raw :: proc(
	mv: model.Model_View, v: rawptr, dst: io.Writer,
	opts: model.Dump_Opts, sink: ^model.Sink, allocator: runtime.Allocator,
) -> (item: []u8, err: model.Error) {
	if mv.plan == nil {
		return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}}
	}
	stack_buf: [DUMP_STACK_BYTES]u8 = ---
	fm: ops_write.Fast_Out
	if oerr := ops_write.fast_start_stack(&fm, &stack_buf[0], DUMP_STACK_BYTES, dst, allocator); oerr != nil {
		return nil, oerr
	}

	err_slot: model.Error
	ok := model.dump_direct_raw(
		mv, v, opts, sink, allocator, &fm, &err_slot,
		MP_SLOP, .Wire, true, true,
		ops_write.fast_buf_state, ops_write.fast_sync_cursor, ops_write.fast_grow, ops_write.fast_has_err,
		mp_put_null, mp_put_bool, mp_put_i64, mp_put_u64, dump_put_f64, dump_put_f32, dump_put_raw_number,
		mp_put_string_inline, mp_put_string_sync,
		dump_open_container, dump_noop_close, dump_noop_sep, dump_put_fast_key, dump_put_member_key,
	)
	return model.dump_finish_fast(&fm, ok, err_slot)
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
dump_open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	_ = empty
	return p[encode_container_head(p, is_obj, u32(count)):], 0
}

@(private = "file")
dump_noop_close :: #force_inline proc(fm: ^ops_write.Fast_Out, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) {
	_, _, _, _ = fm, is_obj, aux, depth
	return buf, p, limit
}

@(private = "file")
dump_noop_sep :: #force_inline proc(fm: ^ops_write.Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) {
	_, _, _ = fm, aux, depth
	return buf, p, limit, false
}

// Emits a pre-validated ASCII struct field key from `plan.wire_keys` (`1 <= size <= 252`, padded by 16 trailing bytes).
@(private = "file")
dump_put_fast_key :: #force_inline proc(fm: ^ops_write.Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_, _, _ = fm, aux, depth
	if size <= 31 {
		p[0] = 0xa0 | u8(size)
		return buf, p[1 + typed.put_fast_bytes(p[1:], src, size):], limit
	}
	p[0], p[1] = 0xd9, u8(size)
	return buf, p[2 + typed.put_fast_bytes(p[2:], src, size):], limit
}

@(private = "file")
dump_put_member_key :: #force_inline proc(fm: ^ops_write.Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_, _ = aux, depth
	if wrote := mp_put_string_inline(p, name); wrote > 0 {
		return buf, p[wrote:], limit, true
	}
	return mp_put_string_sync(fm, buf, p, limit, name, MP_SLOP)
}

@(private = "file", cold)
dump_put_raw_number :: #force_no_inline proc(fm: ^ops_write.Fast_Out, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = slop
	if intrinsics.expect(fm.out.err != nil, false) {
		sc := fm.oom_scratch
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
