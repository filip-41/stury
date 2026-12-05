// `build` is referenced only inside polymorphic `*_pieces` procs.
#+vet !unused-imports
package msgpack

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Streaming piece-by-piece MessagePack walks across arbitrarily cut input windows.

@(private)
Piece :: struct {
	using base: binary.Piece,
	skip_open:  bool,
	skip_end:   bool,
}

@(private)
short :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), at, d, top: u64, passing: bool) -> hook.Walk_Result {
	when .Windows in C {
		if w.piece[0] != nil && w.piece[0].more {
			return piece_cut(w, at, d, top, passing)
		}
	}
	return fault(u64(len(w.src)), .Truncated)
}

@(private, cold)
count_short :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), i, hl, arg, pair: u64) -> hook.Walk_Result {
	piece: ^binary.Piece
	when .Windows in C {
		if s := w.piece[0]; s != nil {
			if s.more && s.skip_open {
				return 0
			}
			piece = &s.base
		}
	}
	return binary.count_short(piece, w.whole, i, hl, arg, pair, DETAILS)
}

@(private, cold)
piece_cut :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), i, d, top: u64, passing: bool) -> hook.Walk_Result {
	when .Windows in C {
		return binary.piece_cut(&w.piece[0].base, w.stack, i, d, top, passing)
	}
	return hook.walk_result(i, hook.WALK_MORE)
}

@(private)
nest_of :: #force_inline proc "contextless" (a: hook.Action) -> hook.Nest { return hook.nest_of(a) }

@(private)
nested :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), r: hook.Walk_Result, nest: hook.Nest, start, d, top: u64) -> hook.Walk_Result {
	when .Windows in C {
		if u8(r) == hook.WALK_MORE && w.piece[0] != nil {
			return piece_nest(w, r, nest, start, d, top)
		}
	}
	return r
}

@(private, cold)
piece_nest :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), r: hook.Walk_Result, nest: hook.Nest, start, d, top: u64) -> hook.Walk_Result {
	when .Windows in C {
		return binary.piece_nest(&w.piece[0].base, w.stack, r, nest, start, d, top)
	}
	return r
}

@(private)
piece_track :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), s: ^Piece, t: tape.Token, d: u64) -> bool #no_bounds_check {
	if t.role > .Key {
		return true
	}
	if t.kind > .Plain || t.kind == .End {
		if t.kind == .End {
			if s.skip_end && d == 1 {
				s.skip_end = false
				return true
			}
		} else if s.skip_open {
			s.skip_open = false
			return true
		}
		return hook.piece_track_container(w.ctx, &s.state, &s.refused, t)
	}
	return hook.piece_track_scalar(&s.state, t)
}

@(private)
piece_read :: proc(src: []u8, $S: Spec, opts: Options, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	context = ctx^
	walk_fn :: proc "contextless" (text: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, s: ^Piece) -> hook.Walk_Result {
		return piece_walk(text, S, opts, h, regs, a, ctx, on, s)
	}
	keep_fn :: proc "contextless" (s: ^Piece, to: u64) -> u64 {
		return to if s.holding || s.ended else s.cut.i
	}
	return binary.piece_read(src, opts, h, regs, allocator, ctx, &FORMATS[S], &RULES, DETAILS, Piece, walk_fn, keep_fn)
}

@(private)
piece_walk :: proc "contextless" (src: []u8, $S: Spec, opts: Options, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), s: ^Piece) -> (r: hook.Walk_Result) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	W :: Walk(S, H, true, C | WINDOWS)
	run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs, passing: bool) -> hook.Walk_Result { return run(w, i, d, top, hs, on, passing) }
	rest_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64) -> hook.Walk_Result {
		none: hook.Regs
		return run((^Walk(S, hook.No_Hooks, true, hook.NO_HOOKS_CAPS | WINDOWS))(w), i, d, top, &none, hook.no_hook)
	}
	judge_fn :: #force_inline proc "contextless" (w: ^W, i, outer_d, d, top: u64) -> hook.Walk_Result { return judge_item(w, i, outer_d, d, top) }
	keep_fn :: #force_inline proc "contextless" (w: ^W, i, outer_d: u64, hs: ^hook.Regs, stubs: bool, d, top: u64) -> hook.Walk_Result {
		when .Keeps in C {
			return keep_over(w, i, outer_d, hs, true, d, top, false) if stubs else keep_over(w, i, outer_d, hs, false, d, top, false)
		}
		return 0
	}
	give_end :: #force_inline proc "contextless" (w: ^W, hs: ^hook.Regs, end: u64) -> hook.Action { return give(w, hs, end_token(end), on) }
	cd_fn :: #force_inline proc "contextless" (w: ^W, hs: ^hook.Regs, end: u64, d, top: ^u64) -> hook.Walk_Result { return count_down(w, hs, end, d, top, on) }
	return binary.piece_walk(W, Level, WALK_LEVELS, MAX_LEVELS, src, opts, h, regs, allocator, ctx, s, walk_init, run_fn, rest_fn, judge_fn, keep_fn, give_end, cd_fn)
}

@(private)
validate_pieces :: proc(src: []u8, $S: Spec, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	walk_fn :: proc(src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) { return piece_read(src, S, opts, h, regs, a, ctx, hook.no_hook) }
	return build.read_validate_pieces(src, &FORMATS[S], opts, allocator, Piece, walk_fn)
}

@(private)
build_pieces :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk_fn :: proc(src: []u8, opts: Options, h: ^build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) { return piece_read(src, S, opts, h, regs, a, ctx, build.builder_hook_facts) }
	return build.read_build_pieces(src, &FORMATS[S], &RULES, opts, caller, Piece, walk_fn, build.builder_finish_dups)
}

@(private)
find_pieces :: proc(src: []u8, path: []tape.Step, $S: Spec, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Span_Answer, tape.Error) {
	walk_fn :: proc(src: []u8, opts: Options, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) { return piece_read(src, S, opts, h, regs, a, ctx, build.finder_hook) }
	return build.read_find_pieces(src, path, &FORMATS[S], read, opts, caller, respell, Piece, walk_fn)
}

@(private)
scan_pieces :: proc(src: []u8, demand: ^tape.Demand, $S: Spec, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk_fn :: proc(src: []u8, opts: Options, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) { return piece_read(src, S, opts, h, regs, a, ctx, build.scanner_hook) }
	return build.read_scan_pieces(src, demand, &FORMATS[S], read, opts, caller, Piece, walk_fn)
}
