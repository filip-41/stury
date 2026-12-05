// `build` is referenced only inside polymorphic `*_pieces` procs.
#+vet !unused-imports
package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Streaming piece-by-piece CBOR walks across arbitrarily cut input windows.

@(private)
Piece :: struct {
	using base: binary.Piece,
	chunks:     struct {
		at, read: u64,
		lax:      bool,
	},
	indefinite: bool,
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

@(private)
short_fault :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), f: hook.Walk_Result, at, d, top: u64, passing: bool) -> hook.Walk_Result {
	when .Windows in C {
		if u8(f) == u8(tape.Fault_Kind.Truncated) && u64(f) >> 16 == u64(len(w.src)) {
			return short(w, at, d, top, passing)
		}
	}
	return f
}

@(private, cold)
count_short :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), i, hl, arg, pair: u64) -> hook.Walk_Result {
	piece: ^binary.Piece
	when .Windows in C {
		if w.piece[0] != nil {
			piece = &w.piece[0].base
		}
	}
	return binary.count_short(piece, w.whole, i, hl, arg, pair, DETAILS)
}

@(private)
date_short :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), q: u64) -> bool {
	when .Windows in C {
		if w.piece[0] != nil && w.piece[0].more {
			src := w.src
			b := src[q]
			if b >> 5 != 3 || b & 31 > 27 && b & 31 != 31 {
				return false
			}
			if b & 31 == 31 {
				return date_chunks_open(src, q)
			}
			arg, hl, ok := read_head(src, q, b & 31)
			return !ok || arg > u64(len(src)) - q - hl
		}
	}
	return false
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
		s := w.piece[0]
		if nest != .Rest {
			s.indefinite = nest != .Pass && w.src[start] & 31 == 31
		}
		return binary.piece_nest(&s.base, w.stack, r, nest, start, d, top)
	}
	return r
}

@(private)
piece_track :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), s: ^Piece, t: tape.Token) -> bool #no_bounds_check {
	if t.role > .Key {
		return true
	}
	if t.kind > .Plain || t.kind == .End {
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
		return piece_keep(s, S, to)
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
	give_end :: #force_inline proc "contextless" (w: ^W, hs: ^hook.Regs, end: u64) -> hook.Action { return give(w, hs, end_token(end, w.piece[0].indefinite), on) }
	cd_fn :: #force_inline proc "contextless" (w: ^W, hs: ^hook.Regs, end: u64, d, top: ^u64) -> hook.Walk_Result { return count_down(w, hs, end, d, top, on) }
	return binary.piece_walk(W, Level(S), WALK_LEVELS, MAX_LEVELS, src, opts, h, regs, allocator, ctx, s, walk_init, run_fn, rest_fn, judge_fn, keep_fn, give_end, cd_fn)
}

@(private)
piece_keep :: proc "contextless" (s: ^Piece, $S: Spec, to: u64) -> u64 {
	if s.holding || s.ended {
		return to
	}
	keep := s.cut.i
	when S >= .Deterministic {
		for frames in ([2][]u64{s.frames[:], s.outer_frames[:] if s.nest != .None && s.nest != .Rest else nil}) {
			levels := ([^]Level(S))(raw_data(frames))[:len(frames) / (size_of(Level(S)) / size_of(u64))]
			for lv in levels {
				if lv.prev[0][1] > 0 {
					keep = min(keep, lv.prev[0][0])
				}
			}
		}
	}
	return keep
}

@(private)
validate_pieces :: proc(src: []u8, $S: Spec, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	walk :: proc(src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) { return piece_read(src, S, opts, h, regs, a, ctx, hook.no_hook) }
	return build.read_validate_pieces(src, &FORMATS[S], opts, allocator, Piece, walk)
}

@(private)
build_pieces :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk :: proc(src: []u8, opts: Options, h: ^build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) { return piece_read(src, S, opts, h, regs, a, ctx, build.builder_hook_facts) }
	return build.read_build_pieces(src, &FORMATS[S], &RULES, opts, caller, Piece, walk, build.builder_finish_dups)
}

@(private)
find_pieces :: proc(src: []u8, path: []tape.Step, $S: Spec, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Span_Answer, tape.Error) {
	walk :: proc(src: []u8, opts: Options, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) { return piece_read(src, S, opts, h, regs, a, ctx, build.finder_hook) }
	return build.read_find_pieces(src, path, &FORMATS[S], read, opts, caller, respell, Piece, walk)
}

@(private)
scan_pieces :: proc(src: []u8, demand: ^tape.Demand, $S: Spec, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk :: proc(src: []u8, opts: Options, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) { return piece_read(src, S, opts, h, regs, a, ctx, build.scanner_hook) }
	return build.read_scan_pieces(src, demand, &FORMATS[S], read, opts, caller, Piece, walk)
}
