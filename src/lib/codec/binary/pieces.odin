package binary

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Streaming piece-window state and frame save/load for binary formats.

// Where a binary walk of a text in pieces resumes: at byte `i`, `d` levels deep with innermost frame `top`,
// and `passing` true when skipping the value of a skipped key.
@(private = "file")
Piece_Cut :: struct {
	i, d, top: u64,
	passing:   bool,
}

@(private = "file")
Piece_Outer :: struct {
	d, top: u64,
}

// Shared streaming piece state embedded by CBOR and MessagePack `Piece`.
// `frames` and `outer_frames` hold 8-byte-aligned 64-bit words so callers can view them as `[^]Level`.
Piece :: struct {
	using state:  hook.Piece_State,
	cut:          Piece_Cut,
	frames:       [dynamic]u64,
	outer:        Piece_Outer,
	outer_frames: [dynamic]u64,
	claims:       [dynamic][2]u64,
	held:         u64,
	holding:      bool,
	more:         bool,
	refused:      bool,
	skip_open:    bool,
	skip_end:     bool,
}

#assert(offset_of(Piece, state) == 0)

// Frees buffers held by an embedded `Piece` (at offset 0 of `p.state`) and releases `p`.
@(private = "file")
piece_free :: proc(p: ^tape.Pieces) {
	s := (^Piece)(p.state)
	delete(s.frames)
	delete(s.outer_frames)
	delete(s.claims)
	hook.piece_release(p)
}

// Copies `d` levels of `stack` into 8-byte-aligned `frames` using `frames.allocator` (never falling back to the global heap).
// Returns false on byte-size overflow, nil allocator when growth is needed, or allocation failure.
@(private = "file")
piece_levels :: proc "contextless" (frames: ^[dynamic]u64, stack: [^]$L, d: u64) -> bool {
	#assert(size_of(L) % size_of(u64) == 0 && align_of(L) <= align_of(u64))
	if d > u64(max(int) / size_of(L)) {
		return false
	}
	words := int(d) * (size_of(L) / size_of(u64))
	raw := (^runtime.Raw_Dynamic_Array)(frames)
	if words > raw.cap {
		alloc := frames.allocator
		if alloc.procedure == nil {
			return false
		}
		if !piece_levels_grow(raw, words, alloc) {
			return false
		}
	}
	raw.len = words
	if words > 0 {
		intrinsics.mem_copy_non_overlapping(raw.data, stack, words * size_of(u64))
	}
	return true
}

@(private = "file", cold)
piece_levels_grow :: #force_no_inline proc "contextless" (raw: ^runtime.Raw_Dynamic_Array, words: int, alloc: runtime.Allocator) -> bool {
	context = runtime.Context{allocator = alloc}
	new_cap := words
	if raw.cap > 0 {
		doubled := max(int) / size_of(u64) if raw.cap > max(int) / (2 * size_of(u64)) else raw.cap * 2
		new_cap = max(words, doubled)
	}
	old := raw.data if raw.data != nil && raw.cap > 0 else nil
	block, got, err := tape.alloc_backoff(old, raw.cap, new_cap, words, size_of(u64), align_of(u64), alloc)
	if err != nil {
		if old != nil && len(block) > 0 {
			raw.data, raw.cap = raw_data(block), got
		}
		return false
	}
	raw.data, raw.cap = raw_data(block), got
	return true
}

// Drops claims whose required byte offset has been reached by `to`, preserving earliest-first order in O(N).
@(private = "file")
piece_claims_prune :: proc "contextless" (claims: ^[dynamic][2]u64, to: u64) {
	keep := 0
	for c in claims {
		if c[1] > to {
			claims[keep] = c
			keep += 1
		}
	}
	(^runtime.Raw_Dynamic_Array)(claims).len = keep
}

// Tracks open container steps and key names for `Pieces.open`, skipping duplicate open/end
// tokens emitted when re-entering a container for `.Skip`/`.Rest`/`.Keep`/`.Keep_Stubs`.
piece_track :: #force_inline proc "contextless" (ctx: ^runtime.Context, s: ^Piece, t: tape.Token, d: u64) -> bool #no_bounds_check {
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
		return hook.piece_track_container(ctx, &s.state, &s.refused, t)
	}
	return hook.piece_track_scalar(&s.state, t)
}

// Saves open walk frames into `s` before ending a piece window at `i`.
piece_cut :: proc "contextless" (s: ^Piece, stack: [^]$Level, i, d, top: u64, passing: bool) -> hook.Walk_Result {
	s.cut = {i, d, top, passing}
	if !piece_levels(&s.frames, stack, d) {
		return hook.walk_result(i, hook.WALK_NO_MEMORY)
	}
	return hook.walk_result(i, hook.WALK_MORE)
}

// Saves the outer walk frames around a nested `Skip`/`Keep`/`Pass` walk that hit a window boundary.
piece_nest :: proc "contextless" (s: ^Piece, stack: [^]$Level, r: hook.Walk_Result, nest: hook.Nest, start, d, top: u64) -> hook.Walk_Result {
	s.nest = nest
	if nest == .Rest {
		return r
	}
	s.outer = {d, top}
	if !piece_levels(&s.outer_frames, stack, d) {
		return hook.walk_result(start, hook.WALK_NO_MEMORY)
	}
	return r
}

// Loads saved piece frames into `w.stack` and sets `w.depth`.
@(private = "file")
piece_load_frames :: proc "contextless" (w: ^$W, s: ^Piece) -> (inner, ok: bool) {
	inner = s.nest != .None && s.nest != .Rest
	base := s.outer.d if inner else 0
	held := base + s.cut.d
	if held > w.limit || (held > w.room && !hook.levels_room(w, held)) {
		return inner, false
	}
	if inner && len(s.outer_frames) > 0 {
		intrinsics.mem_copy_non_overlapping(w.stack, raw_data(s.outer_frames), len(s.outer_frames) * size_of(u64))
	}
	if len(s.frames) > 0 {
		intrinsics.mem_copy_non_overlapping(w.stack[base:], raw_data(s.frames), len(s.frames) * size_of(u64))
	}
	w.depth = held
	return inner, true
}

// Runs one binary piece-window read: begins/initializes `P`, dispatches `walk_fn`, prunes settled claims, checks
// count-too-large / trailing bytes, and updates `opts.pieces` for the next window or returns the final result.
piece_read :: proc(
	src: []u8,
	opts: tape.Options,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	f: ^tape.Format,
	rules: ^tape.Rules,
	codes: Detail_Codes,
	$P: typeid,
	$walk_fn: proc "contextless" (text: []u8, opts: tape.Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, s: ^P) -> hook.Walk_Result,
	$keep_fn: proc "contextless" (s: ^P, to: u64) -> u64,
) -> (root_close: u64, err: tape.Error, took: bool) {
	#assert(P == Piece || intrinsics.type_is_subtype_of(P, Piece))
	p := opts.pieces
	s, text, to, berr := hook.piece_begin(p, P, piece_free, src)
	if berr != nil {
		return 0, berr, false
	}
	s.more = !p.last
	if !s.started {
		s.started, s.steps = true, tape.read_steps(opts)
		lists := hook.piece_lists(p)
		s.frames.allocator, s.outer_frames.allocator, s.claims.allocator = lists, lists, lists
		s.opened.allocator, s.names.allocator, s.steps_buf.allocator = lists, lists, lists
	}
	r: hook.Walk_Result
	switch {
	case s.holding:
		r = hook.Walk_Result(s.held)
	case to == 0 && !s.more:
		p.more, p.open = false, nil
		return 0, tape.Fault{rules = rules, kind = .Truncated, detail = codes.no_item}, false
	case:
		r = walk_fn(text, opts, h, regs, allocator, ctx, s)
	}
	if s.refused {
		r = hook.walk_result(to, hook.WALK_NO_MEMORY)
	}
	piece_claims_prune(&s.claims, to)
	if len(s.claims) > 0 && u8(r) != hook.WALK_NO_MEMORY {
		if !s.more {
			r = hook.walk_result(s.claims[0][0], u8(tape.Fault_Kind.Truncated), codes.count_too_large)
		} else if u8(r) != hook.WALK_MORE {
			s.holding, s.held, r = true, u64(r), hook.walk_result(to, hook.WALK_MORE)
		}
	} else if s.holding {
		s.holding = false
	}
	if u8(r) == 0 && !s.holding {
		if end := u64(r) >> 16; end < to {
			r = hook.walk_result(end, u8(tape.Fault_Kind.Bad_Char), codes.trailing)
		} else if s.more {
			s.holding, s.held, r = true, u64(r), hook.walk_result(to, hook.WALK_MORE)
		}
	}
	took = s.tolerated
	if u8(r) == hook.WALK_MORE {
		s.regs = regs^
		if e := hook.piece_path(p, text, f); e != nil {
			p.more, p.open = false, nil
			return 0, e, took
		}
		p.more, p.at, p.keep = true, to, keep_fn(s, to)
		return 0, nil, took
	}
	p.more, p.open = false, nil
	root_close, err, _ = hook.walk_error(r, rules)
	return root_close, err, took
}

// Resumes a binary piece-window walk across `.None`/`.Rest`/`.Skip`/`.Pass`/`.Keep`/`.Keep_Stubs` states and finishes
// any completed nested subtree via `piece_past`.
piece_walk :: #force_inline proc "contextless" (
	$W, $L: typeid,
	$WALK_LEVELS: int,
	$MAX_LEVELS: u64,
	src: []u8,
	opts: tape.Options,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	s: ^$P,
	$init_fn: proc "contextless" (w: ^W, src: []u8, h: ^H, stack: [^]L, limit, room: u64, opts: tape.Options),
	$run_fn: proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs, passing: bool) -> hook.Walk_Result,
	$rest_fn: proc "contextless" (w: ^W, i, d, top: u64) -> hook.Walk_Result,
	$judge_fn: proc "contextless" (w: ^W, i, outer_d, d, top: u64) -> hook.Walk_Result,
	$keep_fn: proc "contextless" (w: ^W, i, outer_d: u64, hs: ^hook.Regs, stubs: bool, d, top: u64) -> hook.Walk_Result,
	$give_end: proc "contextless" (w: ^W, hs: ^hook.Regs, end: u64) -> hook.Action,
	$count_down_fn: proc "contextless" (w: ^W, hs: ^hook.Regs, end: u64, d, top: ^u64) -> hook.Walk_Result,
) -> (r: hook.Walk_Result) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	stack: [WALK_LEVELS]L = ---
	w: W
	init_fn(&w, src, h, raw_data(stack[:]), min(tape.read_depth(opts), MAX_LEVELS), u64(WALK_LEVELS), opts)
	w.allocator, w.ctx, w.steps, w.piece = allocator, ctx, {s.steps}, {s}
	when P == Piece {
		inner, ok := piece_load_frames(&w, s)
	} else {
		inner, ok := piece_load_frames(&w, &s.base)
	}
	if !ok {
		return hook.walk_result(s.cut.i, hook.WALK_NO_MEMORY)
	}
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	when .Walk in C {
		h.walk = &w
	}
	cut, outer := s.cut, s.outer
	switch s.nest {
	case .None:
		r = run_fn(&w, cut.i, cut.d, cut.top, regs, cut.passing)
	case .Rest:
		r = rest_fn(&w, cut.i, cut.d, cut.top)
	case .Skip, .Pass:
		r = judge_fn(&w, cut.i, outer.d, cut.d, cut.top)
	case .Keep, .Keep_Stubs:
		when .Keeps in C {
			r = keep_fn(&w, cut.i, outer.d, regs, s.nest == .Keep_Stubs, cut.d, cut.top)
		}
	}
	if inner && u8(r) == 0 {
		r = piece_past(&w, regs, u64(r) >> 16, give_end, count_down_fn, run_fn)
	}
	when .Walk in C {
		h.walk = nil
	}
	r = hook.steps_result(r, w.steps[0])
	s.steps = w.steps[0]
	s.tolerated ||= w.tolerated
	if w.owned {
		hook.levels_free(&w)
	}
	return
}

// Finishes a nested `.Skip`/`.Pass`/`.Keep` subtree after it completes in a piece window and resumes the outer walk.
@(private = "file")
piece_past :: #force_inline proc "contextless" (
	w: ^$W,
	regs: ^hook.Regs,
	end: u64,
	$give_end: proc "contextless" (w: ^W, hs: ^hook.Regs, end: u64) -> hook.Action,
	$count_down_fn: proc "contextless" (w: ^W, hs: ^hook.Regs, end: u64, d, top: ^u64) -> hook.Walk_Result,
	$run_fn: proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs, passing: bool) -> hook.Walk_Result,
) -> hook.Walk_Result {
	s := w.piece[0]
	nest := s.nest
	s.nest = .None
	d, top := s.outer.d, s.outer.top
	if nest != .Pass && give_end(w, regs, end) == .Stop {
		return hook.walk_result(end, hook.WALK_STOPPED)
	}
	if r := count_down_fn(w, regs, end, &d, &top); r != 0 {
		return r
	}
	return run_fn(w, end, d, top, regs, false)
}
