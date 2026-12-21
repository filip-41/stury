package json

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Comment and whitespace run state and resumption across piece windows.

// A run of white space and comments the window ended inside, read up to `on`, which the next window reads on from. Its
// comments wait in `Piece.comments`.
@(private)
Cut_Run :: struct {
	state:   u8, // the state the run is read in, 0 for none
	part:    u8, // the part of the run `on` is in
	place:   u8, // the place in the grammar before the run's first comment
	line:    bool, // a line ends in the run before `on`
	crossed: bool, // the run crossed the one comma it may hold
	held:    bool, // the comment `on` is in holds a line end
	comma:   u32, // with `crossed`, the comments before the comma
	lo:      u64, // the first byte of the comment `on` is in
	on:      u64,
}

// The states a run of white space and comments is read in, `Cut_Run.state`: before a value, before a key, before
// a key's colon, past a value (a comma may lie in the run), and past the root value.
@(private)
RUN_VALUE :: u8(1)
@(private)
RUN_KEY :: u8(2)
@(private)
RUN_COLON :: u8(3)
@(private)
RUN_AFTER :: u8(4)
@(private)
RUN_FOOT :: u8(5)

// The parts of a run that `Cut_Run.on` can be in: between its comments, in a `//` comment or in a `/* */` comment.
@(private = "file")
RUN_GAP :: u8(0)
@(private = "file")
RUN_LINE :: u8(1)
@(private = "file")
RUN_BLOCK :: u8(2)

// Handles the bytes after the root value ending at `p`, in a window that more bytes may follow. A run of comments is
// held back, because only the last window ends the foot. Anything else is a fault.
@(private, cold)
piece_tail :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), p, q, end: [^]u8, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	hs := w.regs^
	when S != .Json {
		if opens_run(q, end, S) || piece_short(w, q, end, .Bad_Char) == .Truncated {
			return piece_hold_run(w, hs, p, RUN_FOOT, end, on)
		}
	}
	return fault(w, hs, q, .Bad_Char, .Trailing)
}

// Holds back the run of white space and comments that the window's end cuts short, read in state `run` from `p`. In
// `RUN_AFTER` and `RUN_FOOT`, `p` is the end of the value, whose line a comment may share. Otherwise `p` is the run's
// first byte.
@(private, cold)
piece_hold_run :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: hook.Regs, p: [^]u8, run: u8, end: [^]u8, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	pw := w.piece[0]
	s := pw.s
	r := &s.run
	open := len(s.opened)
	object := open > 0 && s.opened[open - 1].object
	r.state, r.part, r.lo, r.on = run, RUN_GAP, 0, at(w, p)
	r.line, r.crossed, r.held, r.comma = run < RUN_AFTER, false, false, 0
	// The place past a key's colon, as a comment after the colon sets it.
	r.place = PLACE_VALUE if run == RUN_VALUE && object else s.place
	return piece_run(w, pw, hs, end, on)
}

// Reads on the run of white space and comments `s.run` from where it stopped, reading each byte once, as `comment_run`
// does. Keeps each comment for the hook with what its role needs: whether a line ended before it in the run, and
// whether the run's comma did. When the window ends and more bytes may follow, it holds the run back again. Past the
// run it gives the hook the comments, with their roles as `emit_comments` gives them, and continues from the token
// there.
@(private, cold)
piece_run :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, hs: hook.Regs, end: [^]u8, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result #no_bounds_check {
	s := pw.s
	r := &s.run
	w.gap_lo = GAP_UNLEARNABLE
	q := w.base[r.on:]
	for {
		if r.part != RUN_GAP {
			body := q
			nl: bool
			kind: tape.Fault_Kind
			if r.part == RUN_BLOCK {
				q, nl, kind = comment_body(q, end, true, S)
			} else {
				q, nl, kind = comment_body(q, end, false, S)
			}
			r.held ||= nl
			// A `//` comment that the window's end ends may continue in the next window.
			if pw.more && (kind == .Truncated || kind == .None && q >= end && r.part == RUN_LINE) {
				r.on = piece_comment_on(w, body, end, r.part == RUN_BLOCK)
				return piece_run_held(w, pw, hs, end)
			}
			if kind != .None {
				return fault(w, hs, q, kind)
			}
			c := w.base[r.lo:]
			if too_wide(c, q) {
				return fault(w, hs, c, .Too_Wide)
			}
			when H != hook.No_Hooks {
				// With `.Pass` and `nest_open == 0`, facts before the skipped member's colon or value belong to the hook (`pieces.odin`).
				if !piece_passes(w) || s.nest == .Pass && s.nest_open == 0 {
					role := tape.Role.Comment if r.line else .Comment_Inline
					spelling := BLOCK_COMMENT if r.part == RUN_BLOCK else LINE_COMMENT
					t := tape.Token{r.lo, u32(intrinsics.ptr_sub(q, c)), .Plain, role, spelling}
					context = pw.ctx^
					if n_app, err := append(&s.comments, t); err != nil || n_app == 0 {
						pw.refused = true
						return stopped(w, hs, q)
					}
				}
			}
			r.line ||= r.held
			r.part, r.held = RUN_GAP, false
		}
		g := q
		q = kernel.skip_ws(q, end)
		for x := g; !r.line && x < q; x = x[1:] {
			r.line = x[0] == '\n' || x[0] == '\r'
		}
		if q >= end {
			if pw.more {
				r.on = at(w, q)
				return piece_run_held(w, pw, hs, end)
			}
			break
		}
		when S == .Json5 {
			if n := ws5_len(q, end); n > 0 {
				r.line ||= line_end(q, end, S)
				q = q[n:]
				continue
			}
		}
		if piece_short(w, q, end, .Bad_Char) == .Truncated {
			r.on = at(w, q)
			return piece_run_held(w, pw, hs, end)
		}
		when S != .Json {
			if q[0] == '/' {
				if intrinsics.ptr_sub(end, q) < 2 || q[1] != '/' && q[1] != '*' {
					return fault(w, hs, q, .Bad_Char, run_stray(S, r.state))
				}
				r.part, r.lo = RUN_BLOCK if q[1] == '*' else RUN_LINE, at(w, q)
				q = q[2:]
				continue
			}
		}
		if r.state == RUN_AFTER && !r.crossed && q[0] == ',' {
			r.crossed, r.comma = true, u32(len(s.comments))
			q = q[1:]
			continue
		}
		break
	}
	return piece_run_end(w, pw, hs, q, end, on)
}

// The offset from which a comment body or run of white space read from `body` is read on after a window that ended at
// `end`. It is the final `*` of the window, which may close a `/* */` comment, or the first byte of the UTF-8 character
// the window may cut, or else `end`.
@(private = "file")
piece_comment_on :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), body, end: [^]u8, star: bool) -> u64 #no_bounds_check {
	if star && end > body && end[-1] == '*' {
		return at(w, end) - 1
	}
	for k := end; k > body && intrinsics.ptr_sub(end, k) < 4; k = k[-1:] {
		if k[-1] >= 0xc0 {
			return at(w, k) - 1
		}
		if k[-1] < 0x80 {
			break
		}
	}
	return at(w, end)
}

// The result of a walk of a window that ends inside run `s.run`, which is held back for the next window. A run past
// the root value ends the walk past it, and any other run gives the fault `Truncated`.
@(private = "file")
piece_run_held :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, hs: hook.Regs, end: [^]u8) -> hook.Walk_Result {
	if pw.s.run.state == RUN_FOOT {
		pw.foot = true
		return done(w, hs, w.base[pw.s.last:])
	}
	return fault(w, hs, end, .Truncated)
}

// Gives the hook the comments of run `s.run`, which ends at `q`, and continues from the token there in the run's state.
// The place past each comment is set as `piece_fact` sets it, and the place past the run is the place before its token.
@(private = "file")
piece_run_end :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, hs: hook.Regs, q, end: [^]u8, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result #no_bounds_check {
	s := pw.s
	r := &s.run
	hs := hs
	state, crossed, root := r.state, r.crossed, s.last
	r.state = 0
	if state == RUN_FOOT && q < end {
		return fault(w, hs, q, .Bad_Char, .Trailing)
	}
	open := u64(len(s.opened))
	object := open > 0 && s.opened[open - 1].object
	d := open << 1 | u64(object)
	when H != hook.No_Hooks {
		close := u8(']') if state == RUN_VALUE && !object && open > 0 else u8('}') if state == RUN_KEY else (u8(']') | u8(object) << 5) if state == RUN_AFTER else u8(0)
		rest := comment_rest_role(state, close, crossed, q, end)
		for t, i in s.comments {
			t := t
			if t.role != .Comment_Inline {
				t.role = rest
			}
			s.place, s.last = PLACE_MEMBER if crossed && u32(i) >= r.comma else r.place, t.lo
			if emit_token(w, on, &hs, t) == .Stop {
				clear(&s.comments)
				return stopped(w, hs, w.base[t.lo + u64(t.n):])
			}
		}
		clear(&s.comments)
	}
	if state == RUN_FOOT {
		pw.foot = true
		return done(w, hs, w.base[root:])
	}
	s.place, s.last = PLACE_MEMBER if crossed else r.place, at(w, q)
	place := PLACE_VALUE if state == RUN_VALUE else PLACE_KEY if state == RUN_KEY else PLACE_COLON if state == RUN_COLON else PLACE_MEMBER if crossed else PLACE_AFTER_WS
	return enter_place(place, q, end, d, w, hs.a, hs.b, hs.c, on)
}

// The offset of the first byte of the comments that run `s.run` holds back, which a hook that reads a comment's bytes
// needs in the window that gives it the comment. `max(u64)` when the run holds none.
@(private, cold)
piece_run_facts :: proc "contextless" (s: ^Piece) -> u64 {
	r := &s.run
	if r.state == 0 { return max(u64) }
	return s.comments[0].lo if len(s.comments) > 0 else r.lo if r.part != RUN_GAP else max(u64)
}

// Moves the offset the next window reads on from past the white space that ends this window after the last token, so a
// run longer than a window is read once. Past the root value, past a value's comma and past a key's colon, the run is
// held as a run of comments is, and read on in the next window. Otherwise the place stays, and in a spec with comments
// the next read continues from the run's last line end, which tells a comment past the run whether a line ended before
// it.
@(private, cold)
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
