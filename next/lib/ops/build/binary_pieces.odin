package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Shared streaming piece-window state and frame save/load helpers for binary formats (CBOR and MessagePack).

// Where a binary walk of a text in pieces resumes: at byte `i`, `d` levels deep with innermost frame `top`,
// and `passing` true when skipping the value of a skipped key.
@(private = "file")
Binary_Cut :: struct {
	i, d, top: u64,
	passing:   bool,
}

// Shared streaming piece state embedded by CBOR and MessagePack `Piece`.
// `frames` and `outer_frames` hold 8-byte-aligned 64-bit words so callers can view them as `[^]Level`.
Binary_Piece :: struct {
	using state:  hook.Piece_State,
	cut:          Binary_Cut,
	frames:       [dynamic]u64,
	outer:        Binary_Cut,
	outer_frames: [dynamic]u64,
	claims:       [dynamic][2]u64,
	held:         u64,
	holding:      bool,
	ended:        bool,
	more:         bool,
	refused:      bool,
}

// Frees buffers held by an embedded `Binary_Piece` (at offset 0 of `p.state`) and releases `p`.
@(private = "file")
binary_piece_free :: proc(p: ^tape.Pieces) {
	s := (^Binary_Piece)(p.state)
	delete(s.frames)
	delete(s.outer_frames)
	delete(s.claims)
	hook.piece_release(p)
}

// Copies `d` levels of `stack` into 8-byte-aligned `frames` using `frames.allocator` (never falling back to the global heap).
// Returns false on byte-size overflow, nil allocator when growth is needed, or allocation failure.
@(private = "file")
binary_piece_levels :: proc "contextless" (frames: ^[dynamic]u64, stack: [^]$L, d: u64) -> bool {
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
		if !binary_piece_levels_grow(raw, words, alloc) {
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
binary_piece_levels_grow :: #force_no_inline proc "contextless" (raw: ^runtime.Raw_Dynamic_Array, words: int, alloc: runtime.Allocator) -> bool {
	context = runtime.Context{allocator = alloc}
	new_cap := words
	if raw.cap > 0 {
		doubled := max(int) / size_of(u64) if raw.cap > max(int) / (2 * size_of(u64)) else raw.cap * 2
		new_cap = max(words, doubled)
	}
	old := raw.data if raw.data != nil && raw.cap > 0 else nil
	block, got, err := alloc_backoff(old, raw.cap, new_cap, words, size_of(u64), align_of(u64), alloc)
	if err != nil || len(block) < got * size_of(u64) {
		if old == nil {
			runtime.mem_free_bytes(block, alloc)
		} else if len(block) > 0 {
			raw.data, raw.cap = raw_data(block), len(block) / size_of(u64)
		}
		return false
	}
	raw.data, raw.cap = raw_data(block), got
	return true
}

// Drops claims whose required byte offset has been reached by `to`, preserving earliest-first order in O(N).
@(private = "file")
binary_piece_claims_prune :: proc "contextless" (claims: ^[dynamic][2]u64, to: u64) {
	keep := 0
	for c in claims {
		if c[1] > to {
			claims[keep] = c
			keep += 1
		}
	}
	(^runtime.Raw_Dynamic_Array)(claims).len = keep
}

// Saves open walk frames into `s` before ending a piece window at `i`.
binary_piece_cut :: proc "contextless" (s: ^Binary_Piece, stack: [^]$Level, i, d, top: u64, passing: bool) -> hook.Walk_Result {
	s.cut = {i, d, top, passing}
	if !binary_piece_levels(&s.frames, stack, d) {
		return hook.walk_result(i, hook.WALK_NO_MEMORY)
	}
	return hook.walk_result(i, hook.WALK_MORE)
}

// Saves the outer walk frames around a nested `Skip`/`Keep`/`Pass` walk that hit a window boundary.
binary_piece_nest :: proc "contextless" (s: ^Binary_Piece, stack: [^]$Level, r: hook.Walk_Result, nest: hook.Nest, start, d, top: u64) -> hook.Walk_Result {
	s.nest = nest
	if nest == .Rest {
		return r
	}
	s.outer = {start, d, top, false}
	if !binary_piece_levels(&s.outer_frames, stack, d) {
		return hook.walk_result(start, hook.WALK_NO_MEMORY)
	}
	return r
}

// Loads saved piece frames into `w.stack` and sets `w.depth`.
binary_piece_load_frames :: proc "contextless" (w: ^$W, s: ^Binary_Piece) -> (inner, ok: bool) {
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
binary_piece_read :: proc(
	src: []u8,
	opts: tape.Options,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	f: ^tape.Format,
	rules: ^tape.Rules,
	no_item_detail, count_too_large_detail, trailing_detail: u8,
	$P: typeid,
	$walk_fn: proc "contextless" (text: []u8, opts: tape.Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, s: ^P) -> hook.Walk_Result,
	$keep_fn: proc "contextless" (s: ^P, to: u64) -> u64,
) -> (root_close: u64, err: tape.Error, took: bool) {
	#assert(intrinsics.type_is_subtype_of(P, Binary_Piece))
	p := opts.pieces
	s, text, to, berr := hook.piece_begin(p, P, binary_piece_free, src)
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
	case s.ended:
		r = hook.walk_result(s.cut.i, 0)
	case to == 0 && !s.more:
		p.more, p.open = false, nil
		return 0, tape.Fault{rules = rules, kind = .Truncated, detail = no_item_detail}, false
	case:
		r = walk_fn(text, opts, h, regs, allocator, ctx, s)
	}
	if s.refused {
		r = hook.walk_result(to, hook.WALK_NO_MEMORY)
	}
	binary_piece_claims_prune(&s.claims, to)
	if len(s.claims) > 0 {
		if !s.more {
			r = hook.walk_result(s.claims[0][0], u8(tape.Fault_Kind.Truncated), count_too_large_detail)
		} else if u8(r) != hook.WALK_MORE {
			s.holding, s.held, r = true, u64(r), hook.walk_result(to, hook.WALK_MORE)
		}
	} else if s.holding {
		s.holding = false
	}
	if u8(r) == 0 && !s.holding {
		if end := u64(r) >> 16; end < to {
			r = hook.walk_result(end, u8(tape.Fault_Kind.Bad_Char), trailing_detail)
		} else if s.more {
			s.ended, s.cut.i, r = true, end, hook.walk_result(to, hook.WALK_MORE)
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
