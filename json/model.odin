// Streaming JSON/JSONC/JSON5 model loading and direct-buffer JSON model dumping, with no intermediate `tape.Document`.
package json

import "base:intrinsics"
import "base:runtime"
import "core:io"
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
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.loader_hook(h, s, t, number_value) }
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
	}
	return model.load_stream_one(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, H, walk, build_fb)
}

// One-shot partial decode of JSON/JSONC/JSON5 prefix `src` into `out` under compiled model `m`.
// Open containers defer close-only checks while closed containers and scalars validate eagerly;
// if the root value closed, trailing bytes are validated strictly before returning `.Complete`.
// `Partial_Result.complete` is caller-owned (free via `model.destroy(&res.complete, allocator)` when the root struct has >128 fields).
@(require_results)
load_partial :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Json,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
) -> model.Partial_Result {
	if spec > max(Spec) {
		return {status = .Error, err = model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}}
	}
	return model.load_partial(m, src, &FORMATS[spec], reads(spec), out, sink, opts, nil, allocator)
}

// Feeds window `src` (starting at whole-stream offset `from`) into an initialized `model.Partial_Stream(T)`.
// Set `last = true` on the final chunk so trailing bytes and root closure are judged.
// Both `Partial_Result.open` and `Partial_Result.complete` borrow storage from `st` until the next feed or `model.destroy(&st)`.
@(require_results)
partial_feed :: #force_inline proc(
	st: ^model.Partial_Stream($T), src: []u8, from: u64 = 0, last := false, spec := Spec.Json,
) -> model.Partial_Result {
	if st == nil {
		return {status = .Error, err = model.Model_Error{kind = .Bad_Option, want = {text = "stream"}}}
	}
	return partial_feed_raw(&st.core, src, from, last, spec)
}

@(private)
partial_feed_raw :: #force_inline proc(
	st: ^model.Partial_Stream_Core, src: []u8, from: u64, last: bool, spec: Spec,
) -> model.Partial_Result {
	hook.probe_stack(READ_STACK)
	refuse := st.opts.dups == .Default || st.opts.dups == .Refuse
	switch spec {
	case .Json:  return partial_feed_run(st, src, from, last, .Json, model.Partial_Refusing_Hook) if refuse else partial_feed_run(st, src, from, last, .Json, model.Partial_Stream_Hook)
	case .Jsonc: return partial_feed_run(st, src, from, last, .Jsonc, model.Partial_Refusing_Hook) if refuse else partial_feed_run(st, src, from, last, .Jsonc, model.Partial_Stream_Hook)
	case .Json5: return partial_feed_run(st, src, from, last, .Json5, model.Partial_Refusing_Hook) if refuse else partial_feed_run(st, src, from, last, .Json5, model.Partial_Stream_Hook)
	}
	return {status = .Error, err = model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}}
}

@(private)
partial_feed_run :: #force_no_inline proc(
	st: ^model.Partial_Stream_Core, src: []u8, from: u64, last: bool, $S: Spec, $H: typeid,
) -> model.Partial_Result {
	walk_opts := Options{dups = st.opts.dups, budget = st.opts.budget, scratch = st.opts.scratch, pieces = &st.pieces}
	build_fb :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) { return build(src, S, opts, a) }
	walk :: proc(src: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.loader_hook(h, s, t, number_value) }
		return piece_read(src, S, opts, h, regs, a, ctx, on)
	}
	return model.partial_feed_one(st, src, from, last, &FORMATS[S], walk_opts, H, walk, build_fb)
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

@(private, require_results)
dump_raw :: proc(
	mv: model.Model_View, v: rawptr, dst: io.Writer,
	opts: model.Dump_Opts, wopts: Write_Options, sink: ^model.Sink, allocator: runtime.Allocator,
) -> (text: []u8, err: model.Error) {
	if mv.plan == nil {
		return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}}
	}
	stack_buf: [DUMP_STACK_BYTES]u8 = ---
	fj: Fast_Json
	if oerr := write.fast_start_stack(&fj.fast, &stack_buf[0], DUMP_STACK_BYTES, dst, allocator); oerr != nil {
		return nil, oerr
	}
	if intrinsics.expect(wopts.framing == .Seq, false) {
		write.fast_put_byte(&fj.fast, RECORD_SEPARATOR)
	}

	pretty := !write.compact(wopts)
	if intrinsics.expect(pretty, false) {
		fast_init_pretty(&fj, wopts)
	}

	err_slot: model.Error
	ok: bool
	if intrinsics.expect(!pretty && !wopts.ascii, true) {
		ok = dump_mode(&fj, mv, v, opts, sink, allocator, &err_slot, false, false)
	} else if pretty && !wopts.ascii {
		ok = dump_mode(&fj, mv, v, opts, sink, allocator, &err_slot, true, false)
	} else if !pretty && wopts.ascii {
		ok = dump_mode(&fj, mv, v, opts, sink, allocator, &err_slot, false, true)
	} else {
		ok = dump_mode(&fj, mv, v, opts, sink, allocator, &err_slot, true, true)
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
	$PRETTY, $ASCII: bool,
) -> bool {
	SLOP :: JSON_PRETTY_SLOP when PRETTY else JSON_COMPACT_SLOP
	SPLIT_FAST :: !PRETTY && !ASCII
	oom_buf: [SLOP]u8 = ---
	fj.oom_scratch = &oom_buf[0]
	defer fj.oom_scratch = nil

	put_string_sync :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		when ASCII {
			return fast_put_string_ascii_sync(fj, buf, p, limit, s, slop)
		} else {
			return fast_put_string_utf8_sync(fj, buf, p, limit, s, slop)
		}
	}
	close_container :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		buf, p, limit := buf, p, limit
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = fast_grow(fj, buf, p, SLOP, SLOP)
		}
		if is_obj {
			if aux == '{' {
				p[0], p[1] = '{', '}'
				return buf, p[2:], limit
			}
			when PRETTY {
				buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
			}
			p[0] = '}'
			return buf, p[1:], limit
		}
		when PRETTY {
			if aux != 0 {
				buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
			}
		}
		p[0] = ']'
		return buf, p[1:], limit
	}
	put_sep :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		p := p
		p[0] = ','
		p = p[aux^:]
		aux^ = 1
		when PRETTY {
			return fast_put_line(fj, buf, p, limit, depth, SLOP)
		} else {
			return buf, p, limit, false
		}
	}
	put_fast_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		buf, p, limit := buf, p, limit
		p[0] = u8(aux^)
		aux^ = ','
		p = p[1:]
		when PRETTY {
			buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
		}
		p = p[typed.put_fast_bytes(p, src, size):]
		when PRETTY {
			p[0] = ' '
			return buf, p[1:], limit
		} else {
			return buf, p, limit
		}
	}
	put_member_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		buf, p, limit := buf, p, limit
		p[0] = u8(aux^)
		aux^ = ','
		p = p[1:]
		when PRETTY {
			buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
		}
		if wrote := fast_put_string_inline(p, name); wrote > 0 {
			return buf, json_put_key_after(p[wrote:], PRETTY), limit, true
		}
		ok: bool
		buf, p, limit, ok = put_string_sync(fj, buf, p, limit, name, SLOP)
		if !ok {
			return buf, p, limit, false
		}
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = fast_grow(fj, buf, p, SLOP, SLOP)
		}
		return buf, json_put_key_after(p, PRETTY), limit, true
	}

	return model.dump_direct_raw(
		mv, v, opts, sink, allocator, fj, err_out,
		SLOP, .Encoded, SPLIT_FAST, false,
		fast_buf_state, fast_sync_cursor, fast_grow, fast_has_err,
		write.fast_put_null, write.fast_put_bool, write.fast_put_i64, write.fast_put_u64, model.dump_put_f64, model.dump_put_f32, dump_put_raw_number,
		fast_put_string_inline, put_string_sync,
		json_open_container, close_container, put_sep, put_fast_key, put_member_key,
		json_encode_fast_key,
	)
}

// Encodes a printable ASCII JSON key as `"name":` into the model's lazy format-key slab.
@(private = "file")
json_encode_fast_key :: proc(dst: ^[dynamic]u8, name: string) -> (size: u8, err: runtime.Allocator_Error) {
	if len(name) == 0 || len(name) + 3 > 255 { return 0, nil }
	for c in transmute([]u8)name {
		if c < 0x20 || c >= 0x7f || c == '"' || c == '\\' { return 0, nil }
	}
	off := len(dst)
	non_zero_resize(dst, off + len(name) + 3) or_return
	dst[off] = '"'
	copy(dst[off + 1:], name)
	dst[off + 1 + len(name)] = '"'
	dst[off + 2 + len(name)] = ':'
	return u8(len(name) + 3), nil
}

@(private = "file", cold)
dump_put_raw_number :: #force_no_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if !tape.is_json_number(transmute([]u8)text) {
		return buf, p, limit, false
	}
	fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if !write.fast_ensure_heap(&fj.fast, len(text) + slop) {
		sc := fj.oom_scratch
		return sc, sc, sc, true
	}
	write.put(&fj.out, transmute([]u8)text)
	return write.fast_resync_room(&fj.fast, slop)
}
