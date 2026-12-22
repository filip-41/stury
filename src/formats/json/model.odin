// Streaming JSON/JSONC/JSON5 model loading and direct-buffer JSON model dumping, with no intermediate `tape.Document`.
package json

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"

// Loads `src`, a JSON, JSONC, or JSON5 text of `spec`, into `out` under compiled model `m`
// by streaming tokens over the format walk without building a `tape.Document`.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Json,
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
	hook.probe_stack(hook.READ_STACK)
	if opts.format != nil { return model.Model_Error{kind = .Bad_Option, want = {text = "format"}} }
	lax := opts.budget.steps != 0 || opts.budget.nodes != 0
	refuse := opts.dups == .Default || opts.dups == .Refuse
	switch spec {
	case .Json:  return load_as(mv, src, out, .Json, lax, refuse, sink, opts, allocator)
	case .Jsonc: return load_as(mv, src, out, .Jsonc, lax, refuse, sink, opts, allocator)
	case .Json5: return load_as(mv, src, out, .Json5, lax, refuse, sink, opts, allocator)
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
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.loader_hook(h, s, t, number_value) }
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
	}
	return model.load_stream_one(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, H, walk, build_fb)
}

// Feeds window `src` starting at whole-stream byte offset `from` (with `last = true` on the final window)
// into resumable partial stream `st` for JSON, JSONC, or JSON5 (`spec`).
@(require_results)
partial_feed :: #force_inline proc(
	st: ^model.Partial_Stream($T), src: []u8, from: u64, last: bool, spec := Spec.Json,
) -> model.Partial_Result {
	if st == nil { return {status = .Error, err = model.Model_Error{kind = .Bad_Option, want = {text = "stream"}}} }
	return partial_feed_raw(&st.core, src, from, last, spec)
}

@(private = "file")
partial_feed_raw :: #force_inline proc(
	st: ^model.Partial_Stream_Core, src: []u8, from: u64, last: bool, spec: Spec,
) -> model.Partial_Result {
	hook.probe_stack(hook.READ_STACK)
	if st.opts.format != nil {
		return model.partial_fail(st, model.Model_Error{kind = .Bad_Option, want = {text = "format"}})
	}
	refuse := st.opts.dups == .Default || st.opts.dups == .Refuse
	switch spec {
	case .Json:  return partial_feed_run(st, src, from, last, .Json, model.Partial_Refusing_Hook) if refuse else partial_feed_run(st, src, from, last, .Json, model.Partial_Stream_Hook)
	case .Jsonc: return partial_feed_run(st, src, from, last, .Jsonc, model.Partial_Refusing_Hook) if refuse else partial_feed_run(st, src, from, last, .Jsonc, model.Partial_Stream_Hook)
	case .Json5: return partial_feed_run(st, src, from, last, .Json5, model.Partial_Refusing_Hook) if refuse else partial_feed_run(st, src, from, last, .Json5, model.Partial_Stream_Hook)
	}
	return model.partial_fail(st, model.Model_Error{kind = .Bad_Option, want = {text = "spec"}})
}

@(private = "file")
partial_feed_run :: #force_no_inline proc(
	st: ^model.Partial_Stream_Core, src: []u8, from: u64, last: bool,
	$S: Spec, $H: typeid,
) -> model.Partial_Result {
	walk_opts := Options{dups = st.opts.dups, budget = st.opts.budget, scratch = st.opts.scratch, pieces = &st.pieces}
	build_fb :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return build_pieces(src, S, opts, a)
	}
	walk :: proc(src: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return model.loader_hook(h, s, t, number_value)
		}
		return piece_read(src, S, opts, h, regs, a, ctx, on)
	}
	return model.partial_feed_one(st, src, from, last, &FORMATS[S], walk_opts, H, walk, build_fb)
}

@(private = "file")
check_dump_opts :: #force_inline proc "contextless" (wopts: Write_Options) -> Write_Error {
	if wopts.non_finite {
		return tape.Bad_Option{"options"}
	}
	return check_write_opts(wopts)
}

// Dumps `v` according to compiled model `m` directly as JSON bytes in a buffer from `allocator`,
// writing straight into the output buffer with no intermediate `tape.Document` (falling back to `model.dump_out`
// when `wopts.sort_keys`, `wopts.jcs`, or a non-root `wopts.node` is requested).
@(require_results)
dump :: #force_inline proc(
	m: ^model.Model($T), v: ^T, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> (text: []u8, err: model.Error) {
	if m == nil || v == nil { return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_dump_opts(wopts); werr != nil { return nil, werr }
	if wopts.sort_keys || wopts.jcs || wopts.node != tape.ROOT {
		return model.dump_out(m, v, u8(Spec.Json), write_out, opts, wopts, sink, allocator)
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
	if werr := check_dump_opts(wopts); werr != nil { return werr }
	if wopts.sort_keys || wopts.jcs || wopts.node != tape.ROOT {
		return model.dump_to_out(w, m, v, u8(Spec.Json), write_out, opts, wopts, sink, allocator)
	}
	_, err := dump_raw(model.model_view(m), rawptr(v), w, opts, wopts, sink, allocator)
	return err
}

@(private = "file", require_results)
dump_raw :: proc(
	mv: model.Model_View, v: rawptr, dst: io.Writer,
	opts: model.Dump_Opts, wopts: Write_Options, sink: ^model.Sink, allocator: runtime.Allocator,
) -> (text: []u8, err: model.Error) {
	stack_buf: [write.ROOM_MAX]u8 = ---
	fj: Fast_Json
	if _, oerr := write.fast_start(&fj.fast, nil, allocator, dst, stack_buf = stack_buf[:]); oerr != nil {
		return nil, oerr
	}
	if intrinsics.expect(wopts.framing == .Seq, false) {
		write.fast_put_byte(&fj.fast, RECORD_SEPARATOR)
	}

	fj.ascii = wopts.ascii
	pretty := !write.compact(wopts)
	if intrinsics.expect(pretty, false) {
		fast_init_pretty(&fj, wopts)
	}

	err_slot: model.Error
	ok: bool
	if intrinsics.expect(!pretty, true) {
		ok = dump_mode(&fj, mv, v, opts, sink, allocator, &err_slot, false)
	} else {
		ok = dump_mode(&fj, mv, v, opts, sink, allocator, &err_slot, true)
	}
	if ok && fj.out.err == nil && intrinsics.expect(wopts.framing != .None, false) {
		write.fast_put_byte(&fj.fast, '\n')
	}
	return model.dump_finish_fast(&fj.fast, ok, err_slot)
}

@(private = "file", require_results)
dump_mode :: #force_no_inline proc(
	fj: ^Fast_Json, mv: model.Model_View, v: rawptr,
	opts: model.Dump_Opts, sink: ^model.Sink, allocator: runtime.Allocator,
	err_out: ^model.Error,
	$PRETTY: bool,
) -> bool {
	SLOP :: JSON_PRETTY_SLOP when PRETTY else JSON_COMPACT_SLOP
	SPLIT_FAST :: !PRETTY
	oom_buf: [SLOP]u8 = ---
	fj.oom_scratch = &oom_buf[0]
	defer fj.oom_scratch = nil

	close_container :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		return json_close_container(fj, buf, p, limit, is_obj, aux, depth, PRETTY, SLOP)
	}
	put_sep :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return json_put_sep(fj, buf, p, limit, aux, depth, PRETTY, SLOP)
	}
	put_fast_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		return json_put_fast_key(fj, buf, p, limit, aux, depth, src, size, PRETTY, SLOP)
	}
	put_member_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return json_put_member_key(fj, buf, p, limit, aux, depth, name, PRETTY, SLOP)
	}

	return model.dump_direct_raw(
		mv, v, opts, sink, allocator, fj, err_out,
		SLOP, .Encoded, SPLIT_FAST, false,
		fast_buf_state, fast_sync_cursor, fast_grow, fast_has_err,
		write.fast_put_null, write.fast_put_bool, write.fast_put_i64, write.fast_put_u64, model.dump_put_f64, model.dump_put_f32, model.dump_put_json_number,
		fast_put_string_inline, json_put_string_sync,
		json_open_container, close_container, put_sep, put_fast_key, put_member_key,
		json_encode_fast_key,
	)
}

// Encodes a printable ASCII JSON key as `"name":` into the model's lazy format-key slab.
@(private = "file")
json_encode_fast_key :: proc(dst: ^[dynamic]u8, name: string) -> (size: u8, err: runtime.Allocator_Error) {
	if len(name) == 0 || len(name) > 252 || quoted_key(name, nil) == 0 { return 0, nil }
	off := len(dst)
	want := off + len(name) + 3
	non_zero_resize(dst, want) or_return
	if len(dst) < want { return 0, .Out_Of_Memory }
	return u8(quoted_key(name, dst[off:want])), nil
}
