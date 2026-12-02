// Streaming YAML model loading and direct-buffer YAML model dumping, with no intermediate `tape.Document`.
package yaml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/base/spell"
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
	switch spec {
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
		return load_run(mv, src, out, S, true, true, sink, opts, yaml_opts, allocator) if lax else load_run(mv, src, out, S, false, true, sink, opts, yaml_opts, allocator)
	}
	return load_run(mv, src, out, S, true, false, sink, opts, yaml_opts, allocator) if lax else load_run(mv, src, out, S, false, false, sink, opts, yaml_opts, allocator)
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, $LAX, $REFUSE: bool, sink: ^model.Sink, opts: model.Load_Opts, yaml_opts: tape.Yaml_Options, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, format = yaml_opts}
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

@(private = "file")
Dump_Yaml :: struct {
	fy:        Fast_Yaml,
	stack_buf: [^]u8,
	on_stack:  bool,
}

@(private, require_results)
dump_raw :: proc(
	mv: model.Model_View, v: rawptr, dst: io.Writer,
	opts: model.Dump_Opts, wopts: Write_Options, sink: ^model.Sink, allocator: runtime.Allocator,
) -> (text: []u8, err: model.Error) {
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
	dy: Dump_Yaml
	fast_yaml_init(&dy.fy, wopts)
	if dst.procedure != nil {
		if oerr := ops_write.out_start(&dy.fy.out, allocator, dst, 0); oerr != nil {
			return nil, oerr
		}
	} else {
		dy.fy.out = {buf = &stack_buf[0], size = DUMP_STACK_BYTES, allocator = allocator}
		dy.stack_buf = &stack_buf[0]
		dy.on_stack = true
	}

	pretty := !ops_write.compact(wopts)
	err_slot: model.Error
	ok: bool
	switch {
	case pretty && !wopts.ascii:  ok = dump_mode(&dy, mv, v, opts, sink, allocator, &err_slot, true, false)
	case !pretty && !wopts.ascii: ok = dump_mode(&dy, mv, v, opts, sink, allocator, &err_slot, false, false)
	case pretty && wopts.ascii:   ok = dump_mode(&dy, mv, v, opts, sink, allocator, &err_slot, true, true)
	case:                         ok = dump_mode(&dy, mv, v, opts, sink, allocator, &err_slot, false, true)
	}
	if intrinsics.expect(!ok, false) {
		if !dy.on_stack {
			ops_write.out_drop(&dy.fy.out)
		}
		return nil, err_slot
	}
	if intrinsics.expect(dy.fy.out.err != nil, false) {
		werr := dy.fy.out.err
		if !dy.on_stack {
			ops_write.out_drop(&dy.fy.out)
		}
		return nil, lift_write_err(werr)
	}
	if pretty && !dy.fy.ended_nl {
		if dy.on_stack {
			if dy.fy.out.cursor < dy.fy.out.size {
				dy.fy.out.buf[dy.fy.out.cursor] = '\n'
				dy.fy.out.cursor += 1
			} else if dump_spill_to_heap(&dy, 1) {
				ops_write.put_byte(&dy.fy.out, '\n')
			}
		} else {
			ops_write.put_byte(&dy.fy.out, '\n')
		}
	}
	if intrinsics.expect(dy.on_stack, true) {
		if intrinsics.expect(dy.fy.out.err != nil, false) {
			return nil, lift_write_err(dy.fy.out.err)
		}
		n := dy.fy.out.cursor
		if n == 0 {
			return nil, nil
		}
		raw, aerr := tape.alloc_exact(n, 1, allocator)
		if aerr != nil {
			return nil, aerr
		}
		intrinsics.mem_copy_non_overlapping(raw_data(raw), dy.stack_buf, n)
		return raw, nil
	}
	werr: ops_write.Error
	text, werr = ops_write.out_finish(&dy.fy.out)
	if werr != nil {
		return nil, lift_write_err(werr)
	}
	return text, nil
}

@(private = "file", require_results)
dump_mode :: #force_no_inline proc(
	dy: ^Dump_Yaml, mv: model.Model_View, v: rawptr,
	opts: model.Dump_Opts, sink: ^model.Sink, allocator: runtime.Allocator,
	err_out: ^model.Error,
	$PRETTY, $ASCII: bool,
) -> bool {
	SLOP :: YAML_BLOCK_SLOP when PRETTY else YAML_FLOW_SLOP
	SPLIT_FAST :: !ASCII
	oom_buf: [SLOP]u8 = ---
	dy.fy.oom_scratch = &oom_buf[0]
	defer dy.fy.oom_scratch = nil

	grow :: #force_inline proc(dy: ^Dump_Yaml, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		return dump_grow(dy, buf, p, need, slop, PRETTY)
	}
	put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
		return yaml_put_string_inline(p, s, !PRETTY)
	}
	put_string_sync :: #force_inline proc(dy: ^Dump_Yaml, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return dump_put_string_sync(dy, buf, p, limit, s, slop, PRETTY, ASCII)
	}
	open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, empty: bool, count: u64) -> ([^]u8, u32) #no_bounds_check {
		_ = count
		when PRETTY {
			return yaml_open_block(p, is_obj, empty)
		} else {
			return yaml_open_flow(p, is_obj, empty)
		}
	}
	close_container :: #force_inline proc(dy: ^Dump_Yaml, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_ = depth
		buf, p, limit := buf, p, limit
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = dump_grow(dy, buf, p, SLOP, SLOP, PRETTY)
		}
		when PRETTY {
			dy.fy.pending = YAML_PENDING_NONE
			dy.fy.held_space = false
			if is_obj {
				if aux == '{' {
					p[0], p[1] = '{', '}'
					dy.fy.ended_nl = false
					return buf, p[2:], limit
				}
				return buf, p, limit
			}
			if aux == 0 {
				p[0], p[1] = '[', ']'
				dy.fy.ended_nl = false
				return buf, p[2:], limit
			}
			return buf, p, limit
		} else {
			if is_obj {
				if aux == '{' {
					p[0], p[1] = '{', '}'
					return buf, p[2:], limit
				}
				p[0] = '}'
				return buf, p[1:], limit
			}
			p[0] = ']'
			return buf, p[1:], limit
		}
	}
	put_sep :: #force_inline proc(dy: ^Dump_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		when PRETTY {
			return dump_put_block_sep(dy, buf, p, limit, aux, depth, SLOP)
		} else {
			return fast_put_flow_sep(buf, p, limit, aux)
		}
	}
	put_fast_key :: #force_inline proc(dy: ^Dump_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_ = dy; _ = aux; _ = depth; _ = src; _ = size
		return buf, p, limit
	}
	put_member_key :: #force_inline proc(dy: ^Dump_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return dump_put_member_key(dy, buf, p, limit, aux, depth, name, SLOP, PRETTY, ASCII)
	}

	return model.dump_direct_raw(
		mv, v, opts, sink, allocator, dy, err_out,
		SLOP, false, SPLIT_FAST,
		dump_buf_state, dump_sync_cursor, grow, dump_has_err,
		yaml_put_null, yaml_put_bool, yaml_put_i64, yaml_put_u64, dump_put_f64, dump_put_f32, dump_put_raw_number,
		put_string_inline, put_string_sync,
		open_container, close_container, put_sep, put_fast_key, put_member_key,
	)
}

@(private = "file")
dump_buf_state :: #force_inline proc "contextless" (dy: ^Dump_Yaml, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	return fast_buf_state(&dy.fy, slop)
}

@(private = "file")
dump_sync_cursor :: #force_inline proc "contextless" (dy: ^Dump_Yaml, buf, p: [^]u8) {
	fast_sync_cursor(&dy.fy, buf, p)
}

@(private = "file")
dump_has_err :: #force_inline proc "contextless" (dy: ^Dump_Yaml) -> bool {
	return fast_has_err(&dy.fy)
}

@(private = "file", cold)
dump_spill_to_heap :: #force_no_inline proc(dy: ^Dump_Yaml, need: int) -> bool #no_bounds_check {
	written := dy.fy.out.cursor
	if need > max(int) - written {
		dy.fy.out.err = runtime.Allocator_Error.Out_Of_Memory
		dy.fy.out.cursor = 0
		return false
	}
	target := max(written + need, ops_write.ROOM_MAX)
	heap_out: ops_write.Out
	if err := ops_write.out_start(&heap_out, dy.fy.out.allocator, {}, target); err != nil {
		dy.fy.out.err = err
		dy.fy.out.cursor = 0
		return false
	}
	if written > 0 {
		intrinsics.mem_copy_non_overlapping(heap_out.buf, dy.stack_buf, written)
	}
	heap_out.cursor = written
	dy.fy.out = heap_out
	dy.on_stack = false
	return true
}

@(private = "file", cold)
dump_grow :: #force_no_inline proc(dy: ^Dump_Yaml, buf, p: [^]u8, need, slop: int, $PRETTY: bool) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if dy.on_stack {
		dy.fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
		if !dump_spill_to_heap(dy, max(need, slop)) {
			s := dy.fy.oom_scratch
			return s, s, s
		}
		out := &dy.fy.out
		return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
	}
	when PRETTY {
		return fast_grow_block(&dy.fy, buf, p, need, slop)
	} else {
		return fast_grow_flow(&dy.fy, buf, p, need, slop)
	}
}

@(private = "file")
dump_ensure_heap_for :: #force_inline proc(dy: ^Dump_Yaml, need: int) -> bool #no_bounds_check {
	if !dy.on_stack {
		return true
	}
	avail := dy.fy.out.size - dy.fy.out.cursor
	if need <= avail {
		return true
	}
	return dump_spill_to_heap(dy, max(need, ops_write.ROOM_MAX))
}

@(private = "file")
dump_put_block_sep :: #force_inline proc(dy: ^Dump_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf, p, limit
	ind := dy.fy.indents[depth]
	if intrinsics.expect(ind > YAML_LINE_MAX && dy.on_stack, false) {
		dy.fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
		if !dump_spill_to_heap(dy, ind + slop + 16) {
			s := dy.fy.oom_scratch
			return s, s, s, true
		}
		out := &dy.fy.out
		buf, p, limit = out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
	}
	return fast_put_block_sep(&dy.fy, buf, p, limit, aux, depth, slop)
}

@(private = "file")
dump_put_member_key :: #force_inline proc(
	dy: ^Dump_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, slop: int,
	$PRETTY, $ASCII: bool,
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf, p, limit
	when PRETTY {
		ind := dy.fy.indents[depth]
		if intrinsics.expect(ind > YAML_LINE_MAX && dy.on_stack, false) {
			dy.fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
			if !dump_spill_to_heap(dy, ind + slop + 16) {
				s := dy.fy.oom_scratch
				return s, s, s, true
			}
			out := &dy.fy.out
			buf, p, limit = out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
		}
		buf, p, limit, _ = fast_put_block_key_lead(&dy.fy, buf, p, limit, aux, depth, slop)
	} else {
		buf, p, limit = fast_put_flow_key_lead(buf, p, limit, aux)
	}
	if wrote := yaml_put_string_inline(p, name, !PRETTY); wrote > 0 {
		p = p[wrote:]
		p[0], p[1] = ':', ' '
		return buf, p[2:], limit, true
	}
	return dump_put_member_key_slow(dy, buf, p, limit, name, slop, PRETTY, ASCII)
}

@(private = "file", cold)
dump_put_member_key_slow :: #force_no_inline proc(
	dy: ^Dump_Yaml, buf, p, limit: [^]u8, name: string, slop: int,
	$PRETTY, $ASCII: bool,
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = limit
	dy.fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
	explicit := len(name) > KEY_MAX
	shape, valid := shape_of(name, Place{flow = !PRETTY, key = true, ascii = ASCII})
	if !valid {
		return fast_resync_fail(&dy.fy)
	}
	if dy.on_stack {
		need := 6 * len(name) + dy.fy.key_ind + 32 + slop
		if explicit || len(name) > 512 || !dump_ensure_heap_for(dy, need) {
			if dy.on_stack && !dump_spill_to_heap(dy, max(len(name) + dy.fy.key_ind + 64 + slop, ops_write.ROOM_MAX)) {
				sc := dy.fy.oom_scratch
				return sc, sc, sc, true
			}
		}
	}
	if explicit {
		put_str(&dy.fy.out, "? ")
		if shape == .Plain {
			shape = .Single
		}
	}
	put_scalar(&dy.fy.out, name, shape, ASCII)
	if explicit {
		when PRETTY {
			ops_write.put_byte(&dy.fy.out, '\n')
			put_run(&dy.fy.out, dy.fy.key_ind, ' ')
			put_str(&dy.fy.out, ": ")
		} else {
			put_str(&dy.fy.out, " : ")
		}
	} else {
		put_str(&dy.fy.out, ": ")
	}
	return fast_resync_room(&dy.fy, slop, !dy.on_stack)
}

@(private = "file", cold)
dump_put_string_sync :: #force_no_inline proc(
	dy: ^Dump_Yaml, buf, p, limit: [^]u8, s: string, slop: int,
	$PRETTY, $ASCII: bool,
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = limit
	dy.fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
	dy.fy.held_space = false
	shape, valid := shape_of(s, Place{flow = !PRETTY, key = false, block = PRETTY, ascii = ASCII})
	if !valid {
		return fast_resync_fail(&dy.fy)
	}
	if dy.on_stack {
		// Spill conservatively whenever the encoded scalar or block indentation could exceed the stack buffer.
		if shape == .Literal || shape == .Folded || len(s) > 512 || 6 * len(s) + 32 + slop > dy.fy.out.size - dy.fy.out.cursor {
			if !dump_spill_to_heap(dy, max(len(s) + 64 + slop, ops_write.ROOM_MAX)) {
				sc := dy.fy.oom_scratch
				return sc, sc, sc, true
			}
		}
	}
	when PRETTY {
		if shape == .Literal || shape == .Folded {
			put_block(&dy.fy.out, s, shape, dy.fy.val_ind if dy.fy.val_ind > 0 else dy.fy.step)
			dy.fy.ended_nl = true
			return fast_resync_room(&dy.fy, slop, !dy.on_stack)
		}
	}
	put_scalar(&dy.fy.out, s, shape, ASCII)
	return fast_resync_room(&dy.fy, slop, !dy.on_stack)
}

@(private = "file", cold)
dump_put_raw_number :: #force_no_inline proc(dy: ^Dump_Yaml, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = limit
	if !tape.is_json_number(transmute([]u8)text) {
		return buf, p, limit, false
	}
	dy.fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if !dump_ensure_heap_for(dy, len(text) + slop) {
		sc := dy.fy.oom_scratch
		return sc, sc, sc, true
	}
	ops_write.put(&dy.fy.out, transmute([]u8)text)
	return fast_resync_room(&dy.fy, slop, !dy.on_stack)
}

// Strips trailing `.0` to match `model.dump_document`.
@(private = "file")
dump_finish_float :: #force_inline proc "contextless" (p: [^]u8, n: int, ok: bool) -> ([^]u8, bool) #no_bounds_check {
	if !ok {
		return p, false
	}
	n := n
	if n >= 2 && p[n - 2] == '.' && p[n - 1] == '0' {
		n -= 2
	}
	return p[n:], true
}

@(private = "file")
dump_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return dump_finish_float(p, n, ok)
}

@(private = "file")
dump_put_f32 :: #force_inline proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f32(p, f)
	return dump_finish_float(p, n, ok)
}
