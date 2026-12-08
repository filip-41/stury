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
	policy, ok := resolve_dups(opts.dups, format)
	if !ok {
		return Model_Error{kind = .Bad_Option, want = {text = "dups"}}
	}
	if !mv.plan.can_stream || policy == .Group {
		return load_via_build_raw(mv.plan, mv.judging, src, out, mv.ti, sink, opts, walk_opts, policy, allocator, build_fallback)
	}
	return stream_walk_load(mv, src, format, out, sink, opts, walk_opts, allocator, policy, H, walk, build_fallback)
}

// Loads `src` into `out` by building a `tape.Document` via `build_doc` inside a budgeted scratch scope.
// Used by formats whose model representation relies on document-level features (DSV tables/cell coercion,
// XML/HTML `.Group` / attributes / `#text` / entity decoding).
@(require_results)
load_via_build :: proc(
	mv: Model_View, src: []u8, format: ^tape.Format, out: rawptr, sink: ^Sink, opts: Load_Opts, walk_opts: $WOpts, allocator: runtime.Allocator,
	$build_doc: proc(src: []u8, opts: WOpts, a: runtime.Allocator) -> (tape.Document, tape.Error),
) -> Error {
	if mv.plan == nil || format == nil || out == nil || mv.ti == nil || len(mv.plan.nodes) == 0 {
		return Model_Error{kind = .Bad_Option, want = {text = "target"}}
	}
	policy, ok := resolve_dups(opts.dups, format)
	if !ok {
		return Model_Error{kind = .Bad_Option, want = {text = "dups"}}
	}
	return load_via_build_raw(mv.plan, mv.judging, src, out, mv.ti, sink, opts, walk_opts, policy, allocator, build_doc)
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
	if intrinsics.expect(f.out.err != nil, false) {
		werr := f.out.err
		write.fast_drop(f)
		return nil, lift_write_error(werr)
	}
	werr: write.Error
	text, werr = write.fast_finish(f)
	if werr != nil {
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
	n := n
	if n >= 2 && p[n - 2] == '.' && p[n - 1] == '0' {
		n -= 2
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
