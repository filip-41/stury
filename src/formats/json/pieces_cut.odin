package json

import "base:intrinsics"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Cut-token state and resumption across piece windows for strings, numbers, and JSON5 unquoted keys.

// A token the window ended inside, read up to `on`, which the next window reads on from rather than from its first
// byte. `on` is 0 for none.
@(private)
Cut_Token :: struct {
	lo, on:   u64,
	digits:   [2]u64, // a number's integer and fraction digits so far
	spelling: u16, // the spelling so far
	part:     u8, // the part of the token `on` is in
	quote:    u8, // a string's closing quote
}

// The parts of a token a window cut short, `Cut_Token.part`.
@(private)
CUT_STRING :: u8(0)
@(private = "file")
CUT_INT :: u8(1) // a number's integer digits
@(private = "file")
CUT_FRAC :: u8(2) // its fraction digits
@(private = "file")
CUT_EXP :: u8(3) // its exponent digits
@(private = "file")
CUT_HEX :: u8(4) // a JSON5 number's hex digits
@(private)
CUT_IDENT :: u8(5) // a JSON5 unquoted key

// Records where the number token `t`, which the window's end cut short in a run of digits, is read on from. A number
// cut after its first integer digit or after its point is read again whole, because the next byte decides whether a
// lone `0` is valid and changes the spelling of a JSON5 `5.`.
@(private, cold)
piece_cut_number :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, t: tape.Token) #no_bounds_check {
	b, k, e := w.base, t.lo, t.lo + u64(t.n)
	c := Cut_Token{lo = t.lo, on = e}
	if b[k] == '-' || b[k] == '+' {
		c.spelling = u16(Number_Spelling.Decimal) if b[k] == '+' else 0
		k += 1
	}
	if b[k] - '0' >= 10 && b[k] != '.' {
		return
	}
	if t.spelling & tape.NUMBER_KIND == u16(Number_Spelling.Hex) {
		c.spelling, c.part = u16(Number_Spelling.Hex), CUT_HEX
	} else {
		run := k
		for k < e && b[k] - '0' < 10 {
			k += 1
		}
		c.digits[0], c.part = k - run, CUT_INT
		if k < e && b[k] == '.' {
			k += 1
			run = k
			for k < e && b[k] - '0' < 10 {
				k += 1
			}
			c.digits[1], c.part = k - run, CUT_FRAC
			if c.digits[0] == 0 || c.digits[1] == 0 {
				c.spelling = u16(Number_Spelling.Decimal)
			}
		}
		if k < e {
			c.part = CUT_EXP
		} else if c.digits[c.part - CUT_INT] < 1 + u64(c.part == CUT_INT) {
			return
		}
	}
	pw.s.cut = c
}

// Reads on the token the last window cut short, gives it to the hook once it ends, and continues past it.
@(private, cold)
piece_resume :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, end: [^]u8, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	s := pw.s
	c := s.cut
	s.cut = {}
	hs := w.regs^
	open := u64(len(s.opened))
	object := open > 0 && s.opened[open - 1].object
	q: [^]u8
	t: tape.Token
	kind: tape.Fault_Kind
	if c.part == CUT_STRING {
		q, t.spelling, kind = string_exact_on(S == .Json5, c.quote, w.base[c.on:], end, w.tolerate, c.spelling)
		if kind == .Truncated && pw.more {
			s.cut, s.cut.on, s.cut.spelling = c, at(w, q), t.spelling
		}
		if kind != .None {
			return fault(w, hs, end if kind == .Truncated else q, kind)
		}
		w.tolerated ||= t.spelling & tape.SPELLING_LAX != 0
		key := object && s.place != PLACE_COLON && s.place != PLACE_VALUE
		t = {c.lo + 1, u32(at(w, q) - c.lo - 2), .String, .Key if key else .Value, t.spelling | tape.SPELLING_QUOTED}
	} else if c.part == CUT_IDENT {
		when S == .Json5 {
			esc: bool
			q, esc, kind = ident5_on(w.base[c.lo:], w.base[c.on:], end, c.spelling != 0)
			if q >= end && pw.more && (kind == .None || kind == .Truncated) {
				from := at(w, end) if kind == .None else piece_ident_cut(w, c.on, end)
				s.cut, s.cut.on, s.cut.spelling, kind = c, from, tape.SPELLING_DECODE if esc else 0, .Truncated
			}
			if kind != .None {
				return fault(w, hs, end if kind == .Truncated else q, kind)
			}
			t = {c.lo, u32(at(w, q) - c.lo), .String, .Key, tape.SPELLING_DECODE if esc else 0}
		}
	} else {
		if q, t.spelling, kind = piece_number_on(w, pw, c, end); kind != .None {
			return fault(w, hs, q, kind)
		}
		t = {c.lo, u32(at(w, q) - c.lo), .Number, .Value, t.spelling}
	}
	if too_wide(w.base[c.lo:], q) {
		return fault(w, hs, w.base[c.lo:], .Too_Wide)
	}
	for {
		a := emit_token(w, on, &hs, t)
		if a == .Stop {
			return stopped(w, hs, q)
		}
		if !grows(C, a) {
			break
		}
		if !grow_room(w, &hs) {
			return stopped(w, hs, w.base[c.lo:])
		}
	}
	if open == 0 {
		return done(w, hs, q)
	}
	return enter_place(PLACE_COLON if t.role == .Key else PLACE_AFTER, q, end, open << 1 | u64(object), w, hs.a, hs.b, hs.c, on)
}

// Returns the end of number `c` and its spelling, read on from its digits at `c.on`, or the fault. A number that the
// window's end cuts short again is kept for the next window and answers `Truncated`, so each window after one that cut
// a number reads on from bytes past the last window's. Past its run of digits, the grammar reads on from the run's last
// digit, which gives the same spelling as the whole run would.
@(private = "file")
piece_number_on :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), pw: ^Piece_Walk, c: Cut_Token, end: [^]u8) -> (q: [^]u8, spelling: u16, kind: tape.Fault_Kind) #no_bounds_check {
	c := c
	p := w.base[c.on:]
	q = spell.hex_digit_end(p, end) if c.part == CUT_HEX else spell.digit_end(p, end)
	if c.part == CUT_INT || c.part == CUT_FRAC {
		c.digits[c.part - CUT_INT] += u64(intrinsics.ptr_sub(q, p))
	}
	if q >= end && pw.more {
		pw.s.cut, pw.s.cut.on = c, at(w, q)
		return end, 0, .Truncated
	}
	k := c.spelling & tape.NUMBER_KIND
	flags := tape.NUMBER_EXP if c.part == CUT_EXP else 0
	if q < end && (c.part == CUT_INT && (q[0] == '.' || q[0] | 0x20 == 'e') || c.part == CUT_FRAC && q[0] | 0x20 == 'e') {
		run := q
		tail: u16
		when S == .Json5 {
			q, tail, kind = number5(run[-1:], end)
		} else {
			wide: u64
			q, wide, kind = tape.number_scan(run[-1:], end, true, false)
			tail = u16(wide)
		}
		if kind == .Truncated && pw.more {
			pw.s.cut, pw.s.cut.on = c, at(w, run)
		}
		if kind != .None {
			return
		}
		_, frac := tape.number_digits(tail)
		if c.part == CUT_INT {
			c.digits[1] = u64(frac)
		}
		k = max(k, tail & tape.NUMBER_KIND)
		if q >= end && pw.more {
			// A point with no digit after it reads on from the point, because a digit after it changes the spelling.
			at_run := tail & tape.NUMBER_EXP == 0 && frac == 0
			if !at_run {
				c.part, c.spelling = CUT_EXP if tail & tape.NUMBER_EXP != 0 else CUT_FRAC, k
			}
			pw.s.cut, pw.s.cut.on = c, at(w, run if at_run else q)
			return end, 0, .Truncated
		}
		flags |= tail & (tape.NUMBER_EXP | tape.NUMBER_POINT)
	}
	when H == hook.No_Hooks || .Unspelled in C {
		if k == u16(Number_Spelling.Json) {
			return q, 0, .None
		}
	}
	return q, tape.number_spelling(k, c.digits[0], c.digits[1]) | flags, .None
}

// Records where the unquoted key at `p`, whose escape or UTF-8 sequence the window's end cut short, is read on from.
// A key whose first character is cut is not recorded, because that character may be white space, which the walk of the
// next window reads from the last token.
@(private, cold)
piece_cut_ident :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), p, end: [^]u8, esc: bool) {
	lo := at(w, p)
	on := piece_ident_cut(w, lo, end)
	if on == lo {
		return
	}
	w.piece[0].s.cut = {lo = lo, on = on, spelling = tape.SPELLING_DECODE if esc else 0, part = CUT_IDENT}
}

// The offset of the first byte of the `\u` escape or UTF-8 sequence that the window's `end` cuts in an identifier read
// on from `on`. It is the last `\` or lead byte, since a hex digit or continuation byte is neither.
@(private = "file")
piece_ident_cut :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), on: u64, end: [^]u8) -> u64 #no_bounds_check {
	e := at(w, end)
	for k := e; k > on && k + 6 > e; k -= 1 {
		if w.base[k - 1] == '\\' || w.base[k - 1] >= 0xc0 {
			return k - 1
		}
	}
	return on
}

// The lowest offset that a read past a window ending inside token `c` needs of the token: the bytes from where it reads
// on, and for a number also the digit before, which the grammar reads on from. An unquoted key also needs the byte
// before, because the key may end where the next window starts, and that window's read then needs the byte before the
// key's end.
@(private)
piece_cut_keep :: proc "contextless" (c: Cut_Token) -> u64 {
	return c.on - u64(c.part != CUT_STRING)
}
