package msgpack

import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Streaming piece-by-piece decoder of MessagePack scalar text: tolerated UTF-8 replacement (`U+FFFD`),
// binary keys in base64, integer keys in decimal digits, and Timestamp (`ext -1`) payloads in RFC 3339.

@(private = "file")
BASE64_CHUNK :: 36
#assert(BASE64_CHUNK % 3 == 0 && (BASE64_CHUNK / 3) * 4 >= 24)

@(private = "file")
Text_Mode :: enum u8 {
	Bytes,
	Lax,
	Base64,
	Digits,
}

@(private = "file")
Text_Run :: struct {
	src:      []u8,
	pos, end: u64,
	mode:     Text_Mode,
	scratch:  [(BASE64_CHUNK / 3) * 4]u8,
	given:    bool,
}

@(private = "file")
text_run :: proc "contextless" (src: []u8, t: tape.Token) -> (r: Text_Run) {
	r.src = src
	if t.kind == .Number {
		r.mode = .Digits
		digits := integer_text(src[t.lo:t.lo + u64(t.n)], r.scratch[:24])
		r.pos = 0
		r.end = u64(len(digits))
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

@(private = "file")
text_next :: proc "contextless" (r: ^Text_Run) -> ([]u8, bool) #no_bounds_check {
	switch r.mode {
	case .Digits:
		if r.given {
			return nil, false
		}
		r.given = true
		return r.scratch[r.pos:r.end], true
	case .Base64:
		if r.pos >= r.end {
			return nil, false
		}
		k := min(r.end - r.pos, BASE64_CHUNK)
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
		return number_room(t)
	case t.kind == .Bytes && t.role == .Key:
		room, ok := spell.base64_room(int(t.n))
		return room if ok else 0
	case is_timestamp(t):
		return TIMESTAMP_TEXT_ROOM
	case t.spelling & tape.SPELLING_LAX != 0:
		return 0 if u64(t.n) > u64(max(int)) / 3 else 3 * int(t.n)
	}
	return 0 if u64(t.n) > u64(max(int)) else int(t.n)
}

@(private)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return tape.stream_same_text(src, t, other, o, text_run, text_next)
}

@(private)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return tape.stream_key_hash(src, t, text_run, text_next, seed)
}
