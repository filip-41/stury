// Shared format-adapter helpers for model loads and direct-buffer model dumps across all formats.
package model

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Dispatches `refusing_loader_hook` or `stream_loader_hook` by compile-time loader type `$H`
// (including piece-walk wrappers `Partial_Refusing_Hook` / `Partial_Stream_Hook`).
@(require_results)
loader_hook :: #force_inline proc "contextless" (
	h: ^$H, s: hook.Regs, t: tape.Token,
	$number: proc "contextless" (src: []u8, t: tape.Token) -> spell.Number,
) -> (hook.Regs, hook.Action) {
	when H == Refusing_Loader {
		return refusing_loader_hook(h, s, t, number)
	} else when H == Partial_Refusing_Hook {
		return refusing_loader_hook(h.loader, s, t, number)
	} else when H == Partial_Stream_Hook {
		return stream_loader_hook(h.loader, s, t, number)
	} else {
		return stream_loader_hook(h, s, t, number)
	}
}

// Loads `src` directly into `out` via a single specialized walker `$H` (`Refusing_Loader` when `opts.dups`
// resolves to `.Refuse`, `Stream_Loader` otherwise), avoiding dummy unused-walker stubs at format call sites.
@(require_results)
load_stream_one :: proc(
	mv: Model_View, src: []u8, format: ^tape.Format, out: rawptr, sink: ^Sink, opts: Load_Opts, walk_opts: $WOpts, allocator: runtime.Allocator,
	$H: typeid,
	$walk: proc "contextless" (src: []u8, opts: WOpts, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$build_fallback: proc(src: []u8, opts: WOpts, a: runtime.Allocator) -> (tape.Document, tape.Error),
) -> Error {
	if mv.plan == nil || format == nil || out == nil || mv.ti == nil || len(mv.plan.nodes) == 0 {
		return Model_Error{kind = .Bad_Option, want = {text = "target"}}
	}
	if tape.options_refused(format, {format = opts.format}) != nil {
		return Model_Error{kind = .Bad_Option, want = {text = "format"}}
	}
	policy, ok := resolve_dups(opts.dups, format)
	if !ok {
		return Model_Error{kind = .Bad_Option, want = {text = "dups"}}
	}
	if !mv.plan.can_stream || policy == .Group {
		return load_via_build_raw(mv.plan, mv.judging, src, out, mv.ti, sink, opts, walk_opts, policy, allocator, build_fallback)
	}
	return stream_walk_load(mv, src, format, out, sink, opts, walk_opts, allocator, policy, H, walk, build_fallback)
}

// Probes `hook.READ_STACK`, builds `tape.Options` from `opts`, and delegates to `load_stream_one`.
@(require_results)
load_stream_checked :: proc(
	mv: Model_View, src: []u8, format: ^tape.Format, out: rawptr, sink: ^Sink, opts: Load_Opts, allocator: runtime.Allocator,
	$H: typeid,
	$walk: proc "contextless" (src: []u8, opts: tape.Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$build_fallback: proc(src: []u8, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error),
) -> Error {
	hook.probe_stack(hook.READ_STACK)
	walk_opts := tape.Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	return load_stream_one(mv, src, format, out, sink, opts, walk_opts, allocator, H, walk, build_fallback)
}

// Unwraps `runtime.Allocator_Error` from `write.Error` into `model.Error` so OOM surfaces directly.
@(private, require_results)
lift_write_error :: #force_inline proc "contextless" (werr: write.Error) -> Error {
	if aerr, is_oom := werr.(runtime.Allocator_Error); is_oom {
		return aerr
	}
	return werr
}

// Finishes a direct model dump from `f` (`write.Fast_Out`), dropping heap storage on failure,
// copying stack-resident bytes into an exact allocation, and lifting `write.Error` into `model.Error`.
@(require_results)
dump_finish_fast :: #force_inline proc(f: ^write.Fast_Out, ok: bool, err_slot: Error) -> (text: []u8, err: Error) {
	if intrinsics.expect(!ok, false) {
		write.fast_drop(f)
		return nil, err_slot
	}
	werr: write.Error
	text, werr = write.fast_finish(f)
	if intrinsics.expect(werr != nil, false) {
		return nil, lift_write_error(werr)
	}
	return text, nil
}

// Strips trailing `.0` to match `model.dump_document`.
@(private = "file")
dump_finish_float :: #force_inline proc "contextless" (p: [^]u8, n: int, ok: bool) -> ([^]u8, bool) #no_bounds_check {
	if !ok {
		return p, false
	}
	if n >= 2 && p[n - 2] == '.' && p[n - 1] == '0' {
		return p[n - 2:], true
	}
	return p[n:], true
}

// Writes shortest finite decimal `f` inline at `p`, stripping trailing `.0`. Caller guarantees >= 32 writable bytes.
dump_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return dump_finish_float(p, n, ok)
}

// Writes shortest finite decimal `f` inline at `p`, stripping trailing `.0`. Caller guarantees >= 32 writable bytes.
dump_put_f32 :: #force_inline proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f32(p, f)
	return dump_finish_float(p, n, ok)
}

// No-op pre-encoded key hook for formats using `KEY_MODE = .None`.
dump_noop_fast_key :: #force_inline proc(_: ^$W, buf, p, limit: [^]u8, _: ^u32, _: int, _: [^]u8, _: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	return buf, p, limit
}

// Writes a validated raw JSON number `text` directly into `w` (`write.Fast_Out`), spilling from stack safely if needed.
@(cold)
dump_put_json_number :: #force_no_inline proc(w: ^$W, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if !tape.is_json_number(transmute([]u8)text) {
		return buf, p, limit, false
	}
	w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	avail := w.out.size - w.out.cursor
	if w.on_stack && len(text) > max(avail - slop, 0) {
		need := max(len(text), 0)
		if slop > max(int) - need || !write.fast_spill_to_heap(&w.fast, max(need + slop, write.ROOM_MAX)) {
			sc := w.oom_scratch
			return sc, sc, sc, true
		}
	} else if !write.fast_ensure_heap(&w.fast, len(text) + slop) {
		sc := w.oom_scratch
		return sc, sc, sc, true
	}
	write.put(&w.out, transmute([]u8)text)
	return write.fast_resync_room(&w.fast, slop)
}
