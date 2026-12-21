package cbor

import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The strings of an item: byte and text strings, whole or in chunks, and the UTF-8 of their text.

// A string item read: where it ends, its span, spelling and fault.
@(private = "file")
Str :: struct {
	end:      u64,
	lo, n:    u64,
	spelling: u16,
	fault:    hook.Walk_Result,
	// Of a read of chunks that ran past the bytes: the head of the chunk it stopped at, and whether the chunks before it
	// took a tolerance, which a read that goes on from there is given.
	resume:   u64,
	lax:      bool,
}

// Steps over one definite chunk of an indefinite string of `major` at `pos^` within `src[:lim]`.
// Returns st = 1 (chunk), 0 (break/done), -1 (truncated), -2 (malformed chunk).
@(private)
next_chunk :: #force_inline proc "contextless" (src: []u8, lim: u64, pos: ^u64, major: u8) -> (chunk: []u8, st: i8) {
	p := pos^
	if p >= lim {
		return nil, -1
	}
	if src[p] == 0xff {
		return nil, 0
	}
	cai := src[p] & 31
	if src[p] >> 5 != major || cai > 27 {
		return nil, -2
	}
	arg, hl, ok := read_head(src[:lim], p, cai)
	if !ok || arg > lim - p - hl {
		return nil, -1
	}
	pos^ = p + hl + arg
	return src[p + hl:][:arg], 1
}

// Reads the indefinite byte or text string of `major` at `i`, and judges its text. The chunks are read from the one at
// `from`, after `lax` chunks that took a tolerance, as a read in pieces goes on past the chunks it judged. Definite
// bytes are handled inline in `folded`.
@(private)
string_item :: proc "contextless" (src: []u8, i: u64, major: u8, tolerate: bool, from: u64 = 0, lax0 := false) -> (s: Str) {
	n := u64(len(src))
	pos := max(from, i + 1)
	lax := lax0
	for {
		chunk, st := next_chunk(src, n, &pos, major)
		if st == 0 {
			break
		}
		if st == -1 {
			s.fault, s.resume, s.lax = fault(n, .Truncated), pos, lax
			return
		}
		if st == -2 {
			s.fault = fault(pos, .Bad_Char, .Bad_Chunk)
			return
		}
		if major == 3 && !spell.ascii_16(chunk, 0, u64(len(chunk))) {
			bad, tolerated := spell.text_scan(chunk, 0, u64(len(chunk)), tolerate)
			if bad >= 0 {
				lo := pos - u64(len(chunk))
				s.fault = fault(lo + u64(bad), .Bad_Char, .Invalid_Utf8)
				return
			}
			lax ||= tolerated
		}
	}
	if pos - (i + 1) > u64(max(u32)) {
		s.fault = fault(i, .Too_Wide)
		return
	}
	s.lo, s.n, s.end = i + 1, pos - i - 1, pos + 1
	s.spelling = tape.SPELLING_DECODE | STR_INDEF | head_spelling(1)
	if lax {
		s.spelling |= tape.SPELLING_LAX
	}
	return
}

// Where the indefinite string of `major` at `i` ends, when it is one chunk of up to 23 bytes that is bytes or ASCII text
// and the chunk and the break lie within the bytes, else 0, for `string_item` to read.
@(private)
one_chunk :: #force_no_inline proc "contextless" (src: []u8, i: u64, major: u8) -> u64 #no_bounds_check {
	head := i + 1
	if head + 25 > u64(len(src)) {
		return 0
	}
	h := src[head]
	arg := u64(h & 31)
	if h >> 5 != major || arg > 23 || src[head + 1 + arg] != 0xff {
		return 0
	}
	if major == 3 && !spell.ascii_16(src, head + 1, arg) {
		return 0
	}
	return head + arg + 2
}

// Skips an indefinite-length byte or text string of `major` starting at `i` within `src[:lim]`.
@(private)
skip_indef_string :: #force_inline proc "contextless" (src: []u8, i, lim: u64, major: u8) -> (end: u64, ok: bool) {
	pos := i + 1
	for {
		_, st := next_chunk(src, lim, &pos, major)
		if st == 0 {
			return pos + 1, true
		}
		if st < 0 {
			return 0, false
		}
	}
}
