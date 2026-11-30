// Streaming JSON/JSONC/JSON5 model loading and direct-buffer JSON model dumping, with no intermediate `tape.Document`.
package json

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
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
// streaming tokens through `write.Out` with no intermediate `tape.Document` (falling back to `model.dump`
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
DUMP_LEVELS :: 64
#assert(DUMP_LEVELS > 0, "the stack doubles as it grows")

@(private = "file")
DUMP_OBJ :: u8(1)
@(private = "file")
DUMP_FILLED :: u8(2)
@(private = "file")
DUMP_AFTER_KEY :: u8(4)

@(private = "file")
Json_Dump :: struct {
	out:       write.Out,
	levels:    [^]u8,
	depth:     int,
	held:      int,
	taken:     u32,
	fill:      u64,
	width:     int,
	ascii:     bool,
	allocator: runtime.Allocator,
}

@(private, require_results)
dump_raw :: proc(
	mv: model.Model_View, v: rawptr, dst: io.Writer,
	opts: model.Dump_Opts, wopts: Write_Options, sink: ^model.Sink, allocator: runtime.Allocator,
) -> (text: []u8, err: model.Error) {
	if mv.plan == nil || len(mv.plan.nodes) == 0 {
		return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}}
	}
	inline_levels: [DUMP_LEVELS]u8 = ---
	d := Json_Dump{
		levels    = &inline_levels[0],
		held      = DUMP_LEVELS,
		fill      = u64(0x0909_0909_0909_0909) if wopts.tab else u64(0x2020_2020_2020_2020),
		width     = 1 if wopts.tab else int(wopts.indent),
		ascii     = wopts.ascii,
		allocator = allocator,
	}
	defer hook.free_stack(d.levels, d.held, DUMP_LEVELS, allocator)
	if oerr := write.out_start(&d.out, allocator, dst, 0); oerr != nil {
		return nil, oerr
	}
	if wopts.framing == .Seq {
		write.put_byte(&d.out, RECORD_SEPARATOR)
	}
	if write.compact(wopts) {
		err = dump_mode(&d, mv, v, opts, sink, allocator, false)
	} else {
		err = dump_mode(&d, mv, v, opts, sink, allocator, true)
	}
	if err != nil {
		write.out_drop(&d.out)
		return nil, err
	}
	if wopts.framing != .None {
		write.put_byte(&d.out, '\n')
	}
	werr: write.Error
	text, werr = write.out_finish(&d.out)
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
	d: ^Json_Dump, mv: model.Model_View, v: rawptr,
	opts: model.Dump_Opts, sink: ^model.Sink, allocator: runtime.Allocator,
	$PRETTY: bool,
) -> model.Error {
	take :: #force_inline proc(d: ^Json_Dump, kind: write.Token_Kind, text: string) -> write.Error {
		return dump_take_token(d, kind, text, PRETTY)
	}
	return model.dump_to_tokens_raw(mv, v, opts, sink, allocator, d, take)
}

@(private = "file")
dump_value_prefix :: #force_inline proc(d: ^Json_Dump, $PRETTY: bool) #no_bounds_check {
	if d.depth == 0 {
		return
	}
	top := &d.levels[d.depth - 1]
	if top^ & DUMP_AFTER_KEY != 0 {
		top^ = (top^ &~ DUMP_AFTER_KEY) | DUMP_FILLED
		return
	}
	if top^ & DUMP_FILLED != 0 {
		write.put_byte(&d.out, ',')
	}
	top^ |= DUMP_FILLED
	when PRETTY {
		write.line_indent(&d.out, d.width, d.fill, d.depth)
	}
}

@(private = "file", require_results)
dump_take_token :: #force_inline proc(d: ^Json_Dump, kind: write.Token_Kind, text: string, $PRETTY: bool) -> write.Error #no_bounds_check {
	out := &d.out
	if out.err != nil {
		return out.err
	}
	switch kind {
	case .Key:
		top := &d.levels[d.depth - 1]
		need_comma := top^ & DUMP_FILLED != 0
		when !PRETTY {
			p := write.room(out, 64)
			if p == nil {
				return out.err
			}
			off := 0
			if need_comma {
				p[0] = ','
				off = 1
			}
			if wrote := fast_put_string_inline(p[off:], text); wrote > 0 {
				p[off + wrote] = ':'
				out.cursor += off + wrote + 1
				top^ |= DUMP_AFTER_KEY
				d.taken += 1
				return nil
			}
			if need_comma {
				write.put_byte(out, ',')
			}
			ok := put_string_long_fast(out, text, true, true) if d.ascii else put_string_long_fast(out, text, false, true)
			if !ok {
				return write.Refused{tape.Node_Index(d.taken), .No_Spelling}
			}
			write.put_byte(out, ':')
		} else {
			if need_comma {
				write.put_byte(out, ',')
			}
			write.line_indent(out, d.width, d.fill, d.depth)
			if !put_string_checked(out, d.ascii, text) {
				return write.Refused{tape.Node_Index(d.taken), .No_Spelling}
			}
			put_colon(out, true)
		}
		top^ |= DUMP_AFTER_KEY
	case .Close:
		d.depth -= 1
		top := d.levels[d.depth]
		when PRETTY {
			if top & DUMP_FILLED != 0 {
				write.line_indent(out, d.width, d.fill, d.depth)
			}
		}
		write.put_byte(out, '}' if top & DUMP_OBJ != 0 else ']')
	case .String:
		dump_value_prefix(d, PRETTY)
		if !put_string_checked(out, d.ascii, text) {
			return write.Refused{tape.Node_Index(d.taken), .No_Spelling}
		}
	case .Number:
		if !tape.is_json_number(transmute([]u8)text) {
			return write.Refused{tape.Node_Index(d.taken), .No_Spelling}
		}
		dump_value_prefix(d, PRETTY)
		write.put(out, transmute([]u8)text)
	case .True:
		dump_value_prefix(d, PRETTY)
		if p := write.room(out, 4); p != nil {
			intrinsics.unaligned_store((^u32le)(p), TRUE_TEXT)
			out.cursor += 4
		}
	case .False:
		dump_value_prefix(d, PRETTY)
		if p := write.room(out, 8); p != nil {
			intrinsics.unaligned_store((^u64le)(p), FALSE_TEXT)
			out.cursor += 5
		}
	case .Null:
		dump_value_prefix(d, PRETTY)
		if p := write.room(out, 4); p != nil {
			intrinsics.unaligned_store((^u32le)(p), NULL_TEXT)
			out.cursor += 4
		}
	case .Object, .Array:
		if d.depth == d.held {
			if aerr := hook.grow_stack(&d.levels, &d.held, DUMP_LEVELS, d.allocator); aerr != nil {
				return aerr
			}
		}
		dump_value_prefix(d, PRETTY)
		d.levels[d.depth] = DUMP_OBJ if kind == .Object else 0
		d.depth += 1
		write.put_byte(out, '{' if kind == .Object else '[')
	}
	d.taken += 1
	return out.err
}
