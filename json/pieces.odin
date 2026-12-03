package json

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Walks a text in pieces. Runs the `LAX` walk over one window, tracks each token's place in the grammar and the open
// containers, and ends at the window's end as at a token. The walk of the next window continues from the place past
// the last token and reads again from there. A string, number or JSON5 unquoted key that the window cuts short is read
// on in the next window from where the last stopped, with the spelling its bytes so far gave (`pieces_cut.odin`). So
// is a run of white space and comments, whose comments wait for the token past it (`pieces_comments.odin`). Any other
// token is read again whole.
//
// Inside a container whose hook answered `Skip`, `Keep`, `Keep_Stubs` or `Rest`, and in the value of a member whose key
// it answered `Skip` for, the walk continues in the same states and gives each token to no hook, or to the inner hook
// of the hook's `Keeps`. A window can end inside such a container as anywhere else.

// The places a walk of a text in pieces continues from, past the last token it gave.
@(private)
PLACE_ROOT :: u8(0) // before the root value
@(private)
PLACE_OPEN :: u8(1) // past an open bracket
@(private)
PLACE_AFTER :: u8(2) // past a value
@(private)
PLACE_COLON :: u8(3) // past a key, before its colon
@(private)
PLACE_VALUE :: u8(4) // past a key's colon, which a comment followed
@(private)
PLACE_MEMBER :: u8(5) // past a comma, which a comment followed
@(private)
PLACE_TAIL :: u8(6) // past the root value, whose foot only the last window judges
@(private)
PLACE_KEY :: u8(7) // before an object key, past a held comment run
@(private)
PLACE_AFTER_WS :: u8(8) // past a value and its held comment run (without a comma)

// What JSON's walk keeps from one piece to the next.
@(private)
Piece :: struct {
	using state: hook.Piece_State,
	place:       u8, // the format's place in its grammar past the last token, 0 at the text's start
	last:        u64, // one past the last token the walk gave, or past the run of comments `run` held back before it
	nest_open:   u64, // with `nest`, the containers open inside the one the hook passed
	levels:      [dynamic]u32,
	// The comments of a run of white space and comments the window ended inside, which wait for the token past the run
	// to decide their roles, and are given to the hook in the window the run ends in, which may no longer hold their
	// bytes: a hook that reads a comment's bytes holds them itself.
	comments:    [dynamic]tape.Token,
	gaps:        ^Gaps, // with `GAPS`, the walk's learned gap table across pieces
	cut:         Cut_Token,
	run:         Cut_Run,
}

@(private)
piece_free :: proc(p: ^tape.Pieces) {
	s := (^Piece)(p.state)
	delete(s.levels)
	delete(s.comments)
	free(s.gaps, hook.piece_lists(p))
	hook.piece_release(p)
}

// The window of a text in pieces that a walk reads.
@(private)
Piece_Walk :: struct {
	s:       ^Piece,
	from:    u64, // the window's first byte in the whole text
	end:     u64, // one past its last
	more:    bool, // bytes may follow the window
	cut:     bool, // set by the walk: a scalar reached the window's end, so the next window reads it again
	refused: bool, // set by the walk: memory for an open container was refused
	ended:   bool, // set by the walk: the window ended the read inside its root value, or before its foot
	foot:    bool, // set by the walk: it read the root's foot on from a run of comments the last window held back
	ctx:     ^runtime.Context,
}

// Gives token `t` of a text in pieces to the hook, or stops the walk at a scalar that the window's end cuts, which a
// later window may make longer. Counts `Budget.steps` as `give` does.
@(private)
give_piece :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, t: tape.Token) -> hook.Action {
	if t.kind <= .Plain && t.role <= .Key && (t.kind != .String || t.spelling & tape.SPELLING_QUOTED == 0) && t.lo + u64(t.n) >= pw.end && pw.more {
		pw.cut = true
		if t.kind == .Number {
			piece_cut_number(w, pw, t)
		}
		when S == .Json5 {
			if t.kind == .String {
				pw.s.cut = {lo = t.lo, on = t.lo + u64(t.n), spelling = t.spelling, part = CUT_IDENT}
			}
		}
		return .Stop
	}
	opens := t.kind > .Plain && t.kind != .End
	if opens {
		w.steps[0] -= 1
		if w.steps[0] == 0 {
			return .Stop
		}
	}
	if !piece_track(w, pw, t) {
		return .Stop
	}
	when .Skips in C {
		if pw.s.nest != .None {
			// The inner hook of a kept container takes no credit.
			t := t
			when .Credits in C {
				if t.role == .Key {
					t.spelling = tape.without_credit(t.spelling)
				}
			}
			return piece_nested(w, pw, on, hs, t)
		}
	}
	a: hook.Action
	hs^, a = on(w.hooks, hs^, t)
	when .Skips in C {
		if opens && a >= .Skip && a <= .Keep_Stubs {
			return piece_nest(w, pw, hs, t, a)
		}
		// The states read the member's value as they would any other, and it gives no token.
		if t.role == .Key && a == .Skip {
			pw.s.nest, pw.s.nest_open = .Pass, 0
			return .Next
		}
	}
	return a
}

// Records token `t` in the open containers and sets the place past it. False when memory for one more container is
// refused.
@(private)
piece_track :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, t: tape.Token) -> bool #no_bounds_check {
	s := pw.s
	opened := (^runtime.Raw_Dynamic_Array)(&s.opened)
	levels := ([^]hook.Open_Level)(opened.data)
	n := opened.len
	if t.role > .Key {
		piece_fact(w, pw, t)
		return true
	}
	if t.kind == .End {
		opened.len = n - 1
		if n > 1 {
			levels[n - 2].key.kind = .End
		}
		s.place, s.last = PLACE_AFTER, t.lo + 1
		return true
	}
	if n > 0 && t.role == .Value {
		levels[n - 1].count += 1
	}
	if t.kind > .Plain {
		if n == opened.cap {
			if !piece_open_grow(pw) {
				pw.refused = true
				return false
			}
			levels = ([^]hook.Open_Level)(opened.data)
		}
		levels[n] = {key = {kind = .End}, object = t.kind == .Object, name = -1}
		opened.len = n + 1
		s.place, s.last = PLACE_OPEN, t.lo + 1
		return true
	}
	s.last = t.lo + u64(t.n) + u64(t.kind == .String && t.spelling & tape.SPELLING_QUOTED != 0)
	if t.role == .Key {
		levels[n - 1].key, levels[n - 1].name = t, -1
		s.place = PLACE_COLON
	} else {
		if n > 0 {
			levels[n - 1].key.kind = .End
		}
		s.place = PLACE_AFTER
	}
	return true
}

// Records comment `t`. A colon or comma between the last token and the comment sets the place past it.
@(private, cold)
piece_fact :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, t: tape.Token) #no_bounds_check {
	s := pw.s
	for k := s.last; k < t.lo; k += 1 {
		switch w.base[k] {
		case ':':
			s.place = PLACE_VALUE
		case ',':
			s.place = PLACE_MEMBER
		}
	}
	s.last = t.lo + u64(t.n)
}

@(private, cold)
piece_open_grow :: #force_no_inline proc "contextless" (pw: ^Piece_Walk) -> bool {
	context = pw.ctx^
	return reserve(&pw.s.opened, max(2 * cap(pw.s.opened), 16)) == nil
}

// Applies the hook's action `a` for the container that token `t` opens. The walk reads the container in the same
// states. For `Keep` and `Keep_Stubs` it gives the container's tokens to the inner hook, starting with the open
// bracket, and for `Skip` and `Rest` to no hook.
@(private, cold)
piece_nest :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, hs: ^hook.Regs, t: tape.Token, a: hook.Action) -> hook.Action {
	s := pw.s
	s.nest_open = 0
	if a == .Keep || a == .Keep_Stubs {
		when .Keeps in C {
			s.nest = hook.nest_of(a)
			return piece_keep(w, hs, t, s.nest, true)
		}
		return .Next
	}
	s.nest = hook.nest_of(a)
	if a == .Rest {
		w.rested = true
	}
	return .Next
}

// Gives token `t` of a container the hook passed over to the inner hook that keeps it, if any.
@(private)
piece_nested :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, t: tape.Token) -> hook.Action {
	s := pw.s
	nest := s.nest
	if nest == .Rest {
		return .Next
	}
	if nest == .Pass {
		// The facts before the value are the hook's, and the value ends at its scalar or at the `End` of its container.
		if t.role > .Key {
			if s.nest_open == 0 {
				a: hook.Action
				hs^, a = on(w.hooks, hs^, t)
				return a
			}
		} else if t.kind == .End {
			s.nest_open -= 1
		} else if t.kind > .Plain {
			s.nest_open += 1
		}
		if s.nest_open == 0 && t.role <= .Key {
			s.nest = .None
		}
		return .Next
	}
	if t.kind == .End {
		if s.nest_open == 0 {
			s.nest = .None
			when .Keeps in C {
				if nest != .Skip && piece_keep(w, hs, t, nest, false) == .Stop {
					return .Stop
				}
				when .Rooms in C {
					w.rooms = hook.rooms_end(w.hooks)
				}
			}
			a: hook.Action
			hs^, a = on(w.hooks, hs^, t)
			return a
		}
		s.nest_open -= 1
	} else if t.kind > .Plain {
		s.nest_open += 1
	}
	when .Keeps in C {
		if nest != .Skip {
			return piece_keep(w, hs, t, nest, false)
		}
	}
	return .Next
}

// Gives token `t` to the inner hook of the hook's `Keeps`, with stubs for `Keep_Stubs`, as `keep_through` does. Before
// that it checks the inner hook's room, which the walk does only for a hook with `.Rooms`. With `opens`, `t` is the
// open bracket of the kept container, and the walk's room check moves to the inner hook's room.
@(private)
piece_keep :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs, t: tape.Token, nest: hook.Nest, opens: bool) -> hook.Action {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	when .Rooms in IC {
		inner := (^Inner)(hook.keeps_inner(w.hooks))
		if t.kind != .End && t.role <= .Key && uintptr(hs.a) == hook.rooms_end(inner) && !hook.rooms_grow(inner, hs, t.lo) {
			w.piece[0].refused = true
			return .Stop
		}
		when .Rooms in C {
			if opens {
				w.rooms = hook.rooms_end(inner)
			}
		}
	}
	a: hook.Action
	if nest == .Keep_Stubs {
		hs^, a = hook.keeps_give(w.hooks, hs^, t, true)
	} else {
		hs^, a = hook.keeps_give(w.hooks, hs^, t, false)
	}
	return a
}

// Whether more bytes may follow the walk's window.
@(private)
piece_more :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C)) -> bool {
	when LAX {
		return w.piece[0] != nil && w.piece[0].more
	} else {
		return false
	}
}

// Returns `Truncated` for fault `kind` at `q` when bytes may follow the window and `q` may be the start of a longer
// token: a `/` that may open a comment, or in JSON5 a lead byte of non-ASCII white space whose next bytes the window
// does not hold. Returns `kind` otherwise.
@(private)
piece_short :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), q, end: [^]u8, kind: tape.Fault_Kind) -> tape.Fault_Kind {
	when LAX && S != .Json {
		if kind == .Bad_Char && piece_more(w) && q < end && (q[0] == '/' && q[1:] == end || S == .Json5 && q[0] >= 0xc2 && intrinsics.ptr_sub(end, q) < 3) {
			return .Truncated
		}
	}
	return kind
}

// Whether the walk is inside a container its hook passed over with `Skip` or `Rest`, or a member's value it passed,
// whose tokens no hook stores.
@(private)
piece_passes :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C)) -> bool {
	when LAX && .Skips in C {
		return w.piece[0] != nil && (w.piece[0].s.nest == .Skip || w.piece[0].s.nest == .Rest || w.piece[0].s.nest == .Pass)
	} else {
		return false
	}
}

// Whether the walk is inside a container whose tokens go to the inner hook of the hook's `Keeps`.
@(private)
piece_keeps :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C)) -> bool {
	when LAX {
		return w.piece[0] != nil && (w.piece[0].s.nest == .Keep || w.piece[0].s.nest == .Keep_Stubs)
	} else {
		return false
	}
}

// Grows the room of the inner hook that receives a kept container's tokens, after the hook answered `Grow`.
@(private, cold)
piece_grow_inner :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs) -> bool {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	when .Rooms in IC {
		inner := (^Inner)(hook.keeps_inner(w.hooks))
		if !hook.rooms_grow(inner, hs, w.grow) {
			return false
		}
		w.rooms = hook.rooms_end(inner)
	}
	return true
}

// Walks the window of a text in pieces from its place. For a window that starts the text, `p` is past the root's white
// space. The walk continues with the levels, gaps, budget and nest the last window left. The containers still open
// have no gaps, because their slots were in registers.
@(private)
piece_walk :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, p, end: [^]u8, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result #no_bounds_check {
	s := pw.s
	if !s.started || s.place == PLACE_ROOT && s.last == 0 && s.cut.on == 0 && s.run.state == 0 {
		regs := w.regs^
		return enter(p, end, indent_start(w), w, regs.a, regs.b, regs.c, GAP_START, on)
	}
	when ODIN_DEBUG || ODIN_SANITIZER_FLAGS != {} {
		if (piece_cut_keep(s.cut) if s.cut.on != 0 else piece_keep_from(s, S)) < pw.from {
			runtime.panic_contextless("json: a read of a text in pieces resumes before its window")
		}
	}
	when .Skips in C {
		w.rested = s.rested
	}
	w.tolerated, w.steps[0] = s.tolerated, s.steps
	if s.gaps != nil {
		w.gaps = s.gaps^
		gaps_drop(&w.gaps, pw.from)
	}
	open := u64(len(s.opened))
	if open > w.room && !hook.levels_room(w, open) {
		return too_deep(w, w.regs^, w.base[s.last:], hook.WALK_NO_MEMORY)
	}
	if open > 0 {
		intrinsics.mem_copy_non_overlapping(w.stack, raw_data(s.levels), int(open) * size_of(u32))
	}
	w.depth = min(w.room, w.limit)
	when .Levels in C {
		w.depth = min(w.depth, open + u64(hook.levels_held(w.hooks)) - w.regs.c)
	}
	when .Keeps in C {
		if s.nest == .Keep || s.nest == .Keep_Stubs {
			piece_keep_rooms(w)
		}
	}
	if s.cut.on != 0 {
		return piece_resume(w, pw, end, on)
	}
	if s.run.state != 0 {
		return piece_run(w, pw, w.regs^, end, on)
	}
	q := w.base[s.last:]
	if s.place == PLACE_TAIL || s.place == PLACE_AFTER && open == 0 {
		return done(w, w.regs^, q)
	}
	if s.place == PLACE_ROOT {
		// Past the comments before the root value, which the hook was given.
		regs := w.regs^
		return enter_place(PLACE_VALUE, skip_white_spec(q, end, S), end, 0, w, regs.a, regs.b, regs.c, on)
	}
	d := open << 1 | u64(s.opened[open - 1].object)
	if s.place == PLACE_VALUE {
		q = skip_white_spec(q, end, S)
	}
	regs := w.regs^
	return enter_place(s.place, q, end, d, w, regs.a, regs.b, regs.c, on)
}

// Drops the gaps recorded before offset `from`, the first byte of a window, as a gap is matched against the bytes it
// was recorded from.
@(private, cold)
gaps_drop :: proc "contextless" (gaps: ^Gaps, from: u64) {
	for bits := gaps.live; bits != 0; bits &= bits - 1 {
		row := u64(intrinsics.count_trailing_zeros(bits))
		for &g in gaps.slots[row * GAP_MEMBERS:(row + 1) * GAP_MEMBERS] {
			if g.n != GAP_DEAD && u64(g.lo) < from {
				g.n = 0
			}
		}
	}
}

// Moves the walk's room check to the room of the inner hook a kept container's tokens go to.
@(private)
piece_keep_rooms :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C)) {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	when .Rooms in IC && .Rooms in C {
		w.rooms = hook.rooms_end((^Inner)(hook.keeps_inner(w.hooks)))
	}
}

// Enters the walk at `place` of container `d` at `p`.
@(private)
enter_place :: #force_no_inline proc "contextless" (place: u8, p, end: [^]u8, d: u64, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	ind := indent_start(w)
	switch place {
	case PLACE_OPEN:     return enter_state(PLACE_OPEN, p, end, d, ind, w, s0, s1, s2, on)
	case PLACE_COLON:    return enter_state(PLACE_COLON, p, end, d, ind, w, s0, s1, s2, on)
	case PLACE_VALUE:    return enter_state(PLACE_VALUE, p, end, d, ind, w, s0, s1, s2, on)
	case PLACE_KEY:      return enter_state(PLACE_KEY, p, end, d, ind, w, s0, s1, s2, on)
	case PLACE_MEMBER:   return enter_state(PLACE_MEMBER, p, end, d, ind, w, s0, s1, s2, on)
	case PLACE_AFTER_WS: return enter_state(PLACE_AFTER_WS, p, end, d, ind, w, s0, s1, s2, on)
	}
	return enter_state(PLACE_AFTER, p, end, d, ind, w, s0, s1, s2, on)
}

@(private = "file")
enter_state :: #force_inline proc "contextless" ($P: u8, p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	dispatch :: #force_inline proc "contextless" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk(S, H, LAX, C), s0, s1, s2, m: u64) -> hook.Walk_Result {
		when P == PLACE_OPEN { return st_open(p, end, d, ind, w, s0, s1, s2, m, on, STATE_TIER) }
		else when P == PLACE_COLON { return st_colon(p, end, d, ind, w, s0, s1, s2, m, on, STATE_TIER) }
		else when P == PLACE_VALUE { return st_value(p, end, d, ind, w, s0, s1, s2, m, on, STATE_TIER) }
		else when P == PLACE_KEY { return st_key(p, end, d, ind, w, s0, s1, s2, m, on, STATE_TIER) }
		else when P == PLACE_MEMBER { return st_member_ws(p, end, d, ind, w, s0, s1, s2, m, on, STATE_TIER) }
		else when P == PLACE_AFTER_WS { return st_after_ws(p, end, d, ind, w, s0, s1, s2, m, on, STATE_TIER) }
		else { return st_after(p, end, d, ind, w, s0, s1, s2, m, on, STATE_TIER) }
	}
	when .Address in ODIN_SANITIZER_FLAGS {
		thunk :: proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: rawptr, s0, s1, s2, m: u64) -> hook.Walk_Result {
			return dispatch(p, end, d, ind, (^Walk(S, H, LAX, C))(w), s0, s1, s2, m)
		}
		return call_state(thunk, p, end, d, ind, w, s0, s1, s2, GAP_OFF)
	} else {
		return dispatch(p, end, d, ind, w, s0, s1, s2, GAP_OFF)
	}
}

// The result of a walk of a window that ended as `r`. When more bytes may follow the window and the walk ended inside
// the root value, before its foot, at a `Truncated` fault, at a scalar it cut, or past the root value, the walk's state
// is kept for the next window.
@(private, cold)
piece_end :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, r: hook.Walk_Result) -> hook.Walk_Result {
	s := pw.s
	s.started = true
	if pw.refused {
		return hook.walk_result(u64(r) >> 16, hook.WALK_NO_MEMORY)
	}
	outcome := u8(r)
	if !pw.more || !(outcome == u8(tape.Fault_Kind.Truncated) || outcome == hook.WALK_STOPPED && pw.cut || outcome == 0) {
		return r
	}
	if outcome == 0 && s.run.state == 0 {
		s.place, s.last = PLACE_TAIL, u64(r) >> 16
		piece_pass_white(w, pw)
	} else if outcome == u8(tape.Fault_Kind.Truncated) && !pw.cut && s.cut.on == 0 && s.run.state == 0 {
		piece_pass_white(w, pw)
	}
	context = pw.ctx^
	open := len(s.opened)
	if resize(&s.levels, open) != nil {
		return hook.walk_result(s.last, hook.WALK_NO_MEMORY)
	}
	if open > 0 {
		intrinsics.mem_copy_non_overlapping(raw_data(s.levels), w.stack, open * size_of(u32))
	}
	if GAPS {
		if s.gaps == nil {
			gaps, err := new(Gaps, s.opened.allocator)
			if err != nil || gaps == nil {
				return hook.walk_result(s.last, hook.WALK_NO_MEMORY)
			}
			s.gaps = gaps
		}
		s.gaps^ = w.gaps
	}
	s.regs, s.steps, s.tolerated = w.regs^, w.steps[0], w.tolerated
	when .Skips in C {
		s.rested = w.rested
	}
	pw.ended = true
	return hook.walk_result(s.last, hook.WALK_MORE)
}

// Moves the offset the next window reads on from past the white space that ends this window after the last token, so a
// run longer than a window is read once. Past the root value, past a value's comma and past a key's colon, the run is
// held as a run of comments is, and read on in the next window. Otherwise the place stays, and in a spec with comments
// the next read continues from the run's last line end, which tells a comment past the run whether a line ended before
// it.
@(private)
piece_pass_white :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk) #no_bounds_check {
	s := pw.s
	p, end := w.base[s.last:], w.base[pw.end:]
	// A character the window's end may cut is read in the next window.
	when S == .Json5 {
		if s.place != PLACE_TAIL {
			end = w.base[piece_comment_on(w, p, end, false):]
		}
	}
	run: u8
	// Past the root value, `walk_tail` checked that the rest of the window is white space.
	if s.place == PLACE_TAIL {
		run = RUN_FOOT
	} else if q := skip_white_spec(p, end, S); q < end {
		mark := u8(':') if s.place == PLACE_COLON else ','
		if s.place != PLACE_COLON && s.place != PLACE_AFTER || q[0] != mark || skip_white_spec(q[1:], end, S) != end {
			if s.place == PLACE_VALUE {
				s.last = at(w, q)
			}
			return
		}
		run = RUN_VALUE if s.place == PLACE_COLON else RUN_AFTER
	} else if s.place == PLACE_VALUE {
		run = RUN_VALUE
	} else {
		when S != .Json {
			for k := end; k > p; k = k[-1:] {
				if k[-1] == '\n' || k[-1] == '\r' {
					s.last = at(w, k) - 1
					return
				}
				if S == .Json5 && intrinsics.ptr_sub(k, p) >= 3 && line_sep5(k[-3:], k) {
					s.last = at(w, k) - 3
					return
				}
			}
		}
		s.last = at(w, end)
		return
	}
	r := &s.run
	r.state, r.part, r.lo, r.on, r.crossed, r.held, r.comma = run, RUN_GAP, 0, at(w, end), run == RUN_AFTER, false, 0
	r.place = PLACE_VALUE if run == RUN_VALUE else s.place
	r.line = run == RUN_VALUE
	for x := p; !r.line && x < end; x = x[1:] {
		r.line = line_end(x, end, S)
	}
}

// The first byte past the white space from `p`, including JSON5's white space when `S` is `.Json5`.
@(private)
skip_white_spec :: #force_inline proc "contextless" (p, end: [^]u8, $S: Spec) -> [^]u8 {
	q := kernel.skip_ws(p, end)
	when S == .Json5 {
		for k := ws5_len(q, end); k > 0; k = ws5_len(q, end) {
			q = kernel.skip_ws(q[k:], end)
		}
	}
	return q
}

// The lowest offset that a window after one ending past `last` needs: the bytes from `last`, and in a
// spec with comments the byte before, which the states read back to for a comment after a comma. A run of comments
// that the window ended inside needs the bytes from where it reads on, and the byte before, because the run may end
// where the next window starts, and that window's read then needs the byte before the token past the run.
@(private)
piece_keep_from :: proc "contextless" (s: ^Piece, $S: Spec) -> u64 {
	if s.run.state != 0 {
		return max(s.run.on, 1) - 1
	}
	return s.last - u64(S != .Json && s.last > 0)
}

// Whether `src`, a window that starts a text with more bytes to follow, holds too few bytes to tell a byte order mark
// from none: fewer than 3 bytes that all match the start of the mark.
@(private)
piece_bom_open :: proc "contextless" (src: []u8) -> bool {
	return len(src) < 3 && (len(src) == 0 || src[0] == 0xef && (len(src) == 1 || src[1] == 0xbb))
}
