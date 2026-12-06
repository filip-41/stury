// Streaming YAML model loading and direct-buffer YAML model dumping, with no intermediate `tape.Document`.
package yaml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:lib/schema/model"

// Loads `src`, a YAML text of `spec`, directly into `out` according to compiled model `m`
// by streaming tokens over the format walk with zero intermediate `tape.Document` allocation.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Yaml_1_2,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
	yaml_opts := tape.Yaml_Options{},
) -> model.Error {
	if m == nil || out == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	if spec > max(Spec) { return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}} }
	if yaml_opts.dialect > max(tape.Yaml_Dialect) { return model.Model_Error{kind = .Bad_Option, want = {text = "format"}} }
	return load_raw(model.model_view(m), src, rawptr(out), spec, sink, opts, yaml_opts, allocator)
}

@(private)
load_raw :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, sink: ^model.Sink, opts: model.Load_Opts, yaml_opts: tape.Yaml_Options, allocator: runtime.Allocator,
) -> model.Error {
	hook.probe_stack(READ_STACK)
	lax := opts.budget.steps != 0
	refuse := opts.dups == .Default || opts.dups == .Refuse
	switch effective_spec_dialect(spec, yaml_opts.dialect) {
	case .Yaml_1_2:   return load_as(mv, src, out, .Yaml_1_2, lax, refuse, sink, opts, yaml_opts, allocator)
	case .Yaml_Merge: return load_as(mv, src, out, .Yaml_Merge, lax, refuse, sink, opts, yaml_opts, allocator)
	}
	return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
}

@(private = "file")
load_as :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, lax, refuse: bool, sink: ^model.Sink, opts: model.Load_Opts, yaml_opts: tape.Yaml_Options, allocator: runtime.Allocator,
) -> model.Error {
	if refuse {
		return load_run(mv, src, out, S, true, model.Refusing_Loader, sink, opts, yaml_opts, allocator) if lax else load_run(mv, src, out, S, false, model.Refusing_Loader, sink, opts, yaml_opts, allocator)
	}
	return load_run(mv, src, out, S, true, model.Stream_Loader, sink, opts, yaml_opts, allocator) if lax else load_run(mv, src, out, S, false, model.Stream_Loader, sink, opts, yaml_opts, allocator)
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, $LAX: bool, $H: typeid, sink: ^model.Sink, opts: model.Load_Opts, yaml_opts: tape.Yaml_Options, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, format = yaml_opts}
	build_fb :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) { return build(src, S, opts, a) }
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.loader_hook(h, s, t, number_value) }
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
	}
	return model.load_stream_one(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, H, walk, build_fb)
}

// Dumps `v` according to compiled model `m` directly as YAML bytes in `allocator` with no intermediate
// `tape.Document`, falling back to `model.dump` for `sort_keys`, non-root `node`, or `.Failsafe` dialect.
@(require_results)
dump :: #force_inline proc(
	m: ^model.Model($T), v: ^T, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> (text: []u8, err: model.Error) {
	if m == nil || v == nil { return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := write_check(u8(Spec.Yaml_1_2), wopts); werr != nil { return nil, werr }
	if wopts.sort_keys || wopts.node != tape.ROOT || write_dialect(wopts) == .Failsafe {
		return model.dump(m, v, dump_write_yaml, opts, wopts, sink, allocator)
	}
	return dump_raw(model.model_view(m), rawptr(v), {}, opts, wopts, sink, allocator)
}

// Dumps `v` according to compiled model `m` directly as YAML into `w`.
@(require_results)
dump_to :: #force_inline proc(
	w: io.Writer, m: ^model.Model($T), v: ^T, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	if w.procedure == nil { return ops_write.Error(tape.Bad_Option{"sink"}) }
	if m == nil || v == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := write_check(u8(Spec.Yaml_1_2), wopts); werr != nil { return werr }
	if wopts.sort_keys || wopts.node != tape.ROOT || write_dialect(wopts) == .Failsafe {
		return model.dump_stream(w, m, v, dump_write_yaml_to, opts, wopts, sink, allocator)
	}
	_, err := dump_raw(model.model_view(m), rawptr(v), w, opts, wopts, sink, allocator)
	return err
}

@(private = "file")
dump_write_yaml :: proc(doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) {
	return ops_write.to_buffer(doc, u8(Spec.Yaml_1_2), opts, allocator, write_out)
}

@(private = "file")
dump_write_yaml_to :: proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, Write_Error) {
	return ops_write.to_sink(w, doc, u8(Spec.Yaml_1_2), opts, allocator, write_out)
}

@(private = "file")
DUMP_STACK_BYTES :: ops_write.ROOM_MAX

@(private, require_results)
dump_raw :: proc(
	mv: model.Model_View, v: rawptr, dst: io.Writer,
	opts: model.Dump_Opts, wopts: Write_Options, sink: ^model.Sink, allocator: runtime.Allocator,
) -> (text: []u8, err: model.Error) {
	if mv.plan == nil {
		return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}}
	}
	stack_buf: [DUMP_STACK_BYTES]u8 = ---
	fy: Fast_Yaml
	fast_yaml_init(&fy, wopts)
	if oerr := ops_write.fast_start_stack(&fy.fast, &stack_buf[0], DUMP_STACK_BYTES, dst, allocator); oerr != nil {
		return nil, oerr
	}
	defer fy.oom_scratch = nil

	pretty := !ops_write.compact(wopts)
	err_slot: model.Error
	ok: bool
	switch {
	case pretty && !wopts.ascii:  ok = dump_mode(&fy, mv, v, opts, sink, allocator, &err_slot, true, false)
	case !pretty && !wopts.ascii: ok = dump_mode(&fy, mv, v, opts, sink, allocator, &err_slot, false, false)
	case pretty && wopts.ascii:   ok = dump_mode(&fy, mv, v, opts, sink, allocator, &err_slot, true, true)
	case:                         ok = dump_mode(&fy, mv, v, opts, sink, allocator, &err_slot, false, true)
	}
	if ok && fy.out.err == nil && pretty && !fy.ended_nl {
		ops_write.fast_put_byte(&fy.fast, '\n')
	}
	return model.dump_finish_fast(&fy.fast, ok, err_slot)
}

@(private = "file", require_results)
dump_mode :: #force_no_inline proc(
	fy: ^Fast_Yaml, mv: model.Model_View, v: rawptr,
	opts: model.Dump_Opts, sink: ^model.Sink, allocator: runtime.Allocator,
	err_out: ^model.Error,
	$PRETTY, $ASCII: bool,
) -> bool {
	SLOP :: YAML_BLOCK_SLOP when PRETTY else YAML_FLOW_SLOP
	SPLIT_FAST :: !ASCII
	oom_buf: [SLOP]u8 = ---
	fy.oom_scratch = &oom_buf[0]
	defer fy.oom_scratch = nil
	when PRETTY {
		indents_buf: [tape.DEFAULT_DEPTH + 4]int = ---
		indents_buf[0] = 0
		indents_buf[1] = 0
		fy.indents = &indents_buf[0]
		defer fy.indents = nil
	}

	grow :: #force_inline proc(fy: ^Fast_Yaml, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		when PRETTY {
			return fast_grow_block(fy, buf, p, need, slop)
		} else {
			return fast_grow_flow(fy, buf, p, need, slop)
		}
	}
	put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
		return yaml_put_string_inline(p, s, !PRETTY)
	}
	put_string_sync :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return fast_put_string_sync(fy, buf, p, limit, s, slop, PRETTY, ASCII)
	}
	open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
		_ = count
		when PRETTY {
			return yaml_open_block(p, is_obj, empty)
		} else {
			return yaml_open_flow(p, is_obj, empty)
		}
	}
	close_container :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_ = depth
		when PRETTY {
			return fast_close_block(fy, buf, p, limit, is_obj, aux, SLOP)
		} else {
			return fast_close_flow(fy, buf, p, limit, is_obj, aux, SLOP)
		}
	}
	put_sep :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		when PRETTY {
			return fast_put_block_sep(fy, buf, p, limit, aux, depth, SLOP)
		} else {
			return fast_put_flow_sep(buf, p, limit, aux)
		}
	}
	put_fast_key :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_ = fy; _ = aux; _ = depth; _ = src; _ = size
		return buf, p, limit
	}
	put_member_key :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return fast_put_member_key(fy, buf, p, limit, aux, depth, name, SLOP, PRETTY, ASCII)
	}

	return model.dump_direct_raw(
		mv, v, opts, sink, allocator, fy, err_out,
		SLOP, .None, SPLIT_FAST, false,
		fast_buf_state, fast_sync_cursor, grow, fast_has_err,
		ops_write.fast_put_null, ops_write.fast_put_bool, ops_write.fast_put_i64, ops_write.fast_put_u64, model.dump_put_f64, model.dump_put_f32, dump_put_raw_number,
		put_string_inline, put_string_sync,
		open_container, close_container, put_sep, put_fast_key, put_member_key,
	)
}

@(private = "file", cold)
dump_put_raw_number :: #force_no_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = limit
	if !tape.is_json_number(transmute([]u8)text) {
		return buf, p, limit, false
	}
	fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if !ops_write.fast_ensure_heap(&fy.fast, len(text) + slop) {
		sc := fy.oom_scratch
		return sc, sc, sc, true
	}
	ops_write.put(&fy.out, transmute([]u8)text)
	return ops_write.fast_resync_room(&fy.fast, slop)
}
