package msgpack

import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Streaming piece-by-piece decoder of MessagePack scalar text: tolerated UTF-8 replacement (`U+FFFD`),
// binary keys in base64, integer keys in decimal digits, and Timestamp (`ext -1`) payloads in RFC 3339.

@(private = "file")
Text_Mode :: enum u8 {
	Bytes,
	Lax,
	Base64,
	Digits,
	Timestamp,
}

@(private = "file")
Text_Run :: struct {
	src:      []u8,
	pos, end: u64,
	mode:     Text_Mode,
	scratch:  [TIMESTAMP_TEXT_ROOM]u8,
	given:    bool,
}

@(private)
text_run :: proc "contextless" (src: []u8, t: tape.Token) -> (r: Text_Run) {
	r.src = src
	if t.kind == .Number {
		r.mode = .Digits
		digits := integer_text(src[t.lo:t.lo + u64(t.n)], r.scratch[:24])
		r.pos = 0
		r.end = u64(len(digits))
		return
	}
	if is_timestamp(t) {
		r.mode = .Timestamp
		ts, _ := timestamp_text(src[t.lo:t.lo + u64(t.n)], r.scratch[:])
		r.pos = 0
		r.end = u64(len(ts))
		return
	}
	r.pos, r.end = t.lo, t.lo + u64(t.n)
	if t.kind == .Bytes && t.role == .Key {
		r.mode = .Base64
	} else if t.spelling & tape.SPELLING_LAX != 0 {
		r.mode = .Lax
	}
	return
}

@(private)
text_next :: proc "contextless" (r: ^Text_Run) -> ([]u8, bool) #no_bounds_check {
	switch r.mode {
	case .Digits, .Timestamp:
		if r.given {
			return nil, false
		}
		r.given = true
		return r.scratch[r.pos:r.end], true
	case .Base64:
		if r.pos >= r.end {
			return nil, false
		}
		k := min(r.end - r.pos, 36)
		out := spell.base64_encode(r.scratch[:], r.src[r.pos:r.pos + k])
		r.pos += k
		return out, true
	case .Bytes:
		if r.pos >= r.end {
			return nil, false
		}
		piece := r.src[r.pos:r.end]
		r.pos = r.end
		return piece, true
	case .Lax:
		if r.pos >= r.end {
			return nil, false
		}
		return tape.lax_utf8_piece(r.src, &r.pos, r.end), true
	}
	return nil, false
}

@(private)
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.kind == .Number {
		return number_text(src, t, buf)
	}
	if is_timestamp(t) {
		return timestamp_text(src[t.lo:t.lo + u64(t.n)], buf)
	}
	r := text_run(src, t)
	return tape.stream_text_decoded(&r, buf, text_next)
}

@(private)
decode_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	switch {
	case t.kind == .Number:
		return number_room(src, t)
	case t.kind == .Bytes && t.role == .Key:
		return int(min((u64(t.n) + 2) / 3 * 4, u64(max(int))))
	case is_timestamp(t):
		return TIMESTAMP_TEXT_ROOM
	case t.spelling & tape.SPELLING_LAX != 0:
		return int(min(3 * u64(t.n), u64(max(int))))
	}
	return int(min(u64(t.n), u64(max(int))))
}

@(private)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return tape.stream_same_text(src, t, other, o, text_run, text_next)
}

@(private)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return tape.stream_key_hash(src, t, text_run, text_next, seed)
}
