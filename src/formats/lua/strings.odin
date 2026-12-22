package lua

import "base:intrinsics"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Lua 5.4 identifier checks, keyword table, quote bounds, and allocation-free streaming
// decoding/comparison/hashing for `'...'`, `"..."`, `[=[...]=]`, and integer table keys.

// Set on `.String` tokens representing `[=[...]=]` long bracket literals.
@(private)
SPELLING_LONG_BRACKET :: u16(1) << 14
// Set on `.String` tokens representing numeric table keys `[n]` (raw bytes hold the number literal).
@(private)
SPELLING_INT_KEY :: u16(1) << 15
#assert(SPELLING_LONG_BRACKET & (tape.SPELLING_SHARED | tape.TEXT_STYLE | tape.SPELLING_TEMPLATE | SPELLING_INT_KEY) == 0)
#assert(SPELLING_INT_KEY & (tape.SPELLING_SHARED | tape.TEXT_STYLE | tape.SPELLING_TEMPLATE | SPELLING_LONG_BRACKET) == 0)

@(private, require_results)
is_ident_start :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || b == '_'
}

@(private, require_results)
is_ident_cont :: #force_inline proc "contextless" (b: u8) -> bool {
	return is_ident_start(b) || (b >= '0' && b <= '9')
}

@(private, require_results)
is_lua_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\v' || b == '\f'
}

@(private, require_results)
is_lua_keyword :: proc "contextless" (s: string) -> bool {
	switch s {
	case "and", "break", "do", "else", "elseif", "end",
	     "false", "for", "function", "goto", "if", "in",
	     "local", "nil", "not", "or", "repeat", "return",
	     "then", "true", "until", "while":
		return true
	}
	return false
}

@(private, require_results)
is_valid_ident :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if len(s) == 0 || !is_ident_start(s[0]) || is_lua_keyword(s) {
		return false
	}
	for i in 1 ..< len(s) {
		if !is_ident_cont(s[i]) {
			return false
		}
	}
	return true
}

// Measures `[=*[` long bracket opener at `pos`. Returns `(eq_count, open_len, ok)`.
@(private, require_results)
match_long_open :: proc "contextless" (src: []u8, pos: int) -> (eq_count: int, open_len: int, ok: bool) #no_bounds_check {
	n := len(src)
	if pos >= n || src[pos] != '[' {
		return 0, 0, false
	}
	p := pos + 1
	for p < n && src[p] == '=' {
		p += 1
	}
	if p < n && src[p] == '[' {
		return p - pos - 1, p - pos + 1, true
	}
	return 0, 0, false
}

// Leading and trailing delimiter byte counts for `Format.bounds`.
@(private, require_results)
bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) #no_bounds_check {
	if t.kind != .String && t.kind != .Plain {
		return 0, 0
	}
	if t.spelling & SPELLING_INT_KEY != 0 {
		return 0, 0
	}
	if t.spelling & SPELLING_LONG_BRACKET != 0 {
		// Walk backwards from `t.lo` to find the `[` opening `[=*[`.
		if t.lo >= 2 && t.lo <= u64(len(src)) && src[t.lo - 1] == '[' {
			p := int(t.lo) - 2
			eq := 0
			for p >= 0 && src[p] == '=' {
				eq += 1
				p -= 1
			}
			if p >= 0 && src[p] == '[' {
				d := u8(min(eq + 2, 255))
				return d, d
			}
		}
		return 0, 0
	}
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

// Exact upper bound in bytes required to decode scalar token `t`.
@(private, require_results)
decode_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int #no_bounds_check {
	if t.spelling & (SPELLING_INT_KEY | tape.SPELLING_PLACED) != 0 {
		return 24 // fits any i64/u64 decimal representation
	}
	if t.spelling & tape.SPELLING_LAX != 0 {
		return int(t.n) * 3 + 4
	}
	// `\u{10FFFF}` is 10 bytes -> 4 UTF-8 bytes; `\ddd` is 2-4 -> 1; `\xHH` is 4 -> 1.
	return int(t.n)
}

// Decodes a single Lua 5.4 escape sequence starting at `base[0] == '\\'` with `room` bytes left.
// Returns `(piece, out_n, consumed, is_raw_byte, is_cut, ok)`.
// For `\z`, `out_n == 0` and `consumed` skips all following Lua whitespace.
// For `\<nl>`, emits `"\n"` (1 byte).
// For `\ddd` / `\xHH`, sets `is_raw_byte = true` and places the byte in `piece[0]`.
// For `\u{...}`, encodes UTF-8 into `piece[:out_n]` (rejecting surrogates and > 0x10FFFF).
@(private, require_results)
decode_lua_escape :: proc "contextless" (base: [^]u8, room: int, buf: ^[4]u8) -> (out_n: int, step: int, is_raw_byte: bool, is_cut: bool, ok: bool) #no_bounds_check {
	if room < 2 {
		return 0, 0, false, true, false
	}
	c := base[1]
	switch c {
	case 'a':  buf[0] = 0x07; return 1, 2, false, false, true
	case 'b':  buf[0] = 0x08; return 1, 2, false, false, true
	case 'f':  buf[0] = 0x0C; return 1, 2, false, false, true
	case 'n':  buf[0] = '\n'; return 1, 2, false, false, true
	case 'r':  buf[0] = '\r'; return 1, 2, false, false, true
	case 't':  buf[0] = '\t'; return 1, 2, false, false, true
	case 'v':  buf[0] = 0x0B; return 1, 2, false, false, true
	case '\\': buf[0] = '\\'; return 1, 2, false, false, true
	case '"':  buf[0] = '"';  return 1, 2, false, false, true
	case '\'': buf[0] = '\''; return 1, 2, false, false, true
	case '\n':
		s := 3 if (room >= 3 && base[2] == '\r') else 2
		buf[0] = '\n'
		return 1, s, false, false, true
	case '\r':
		s := 3 if (room >= 3 && base[2] == '\n') else 2
		buf[0] = '\n'
		return 1, s, false, false, true
	case 'z':
		p := 2
		for p < room && is_lua_ws(base[p]) {
			p += 1
		}
		return 0, p, false, false, true
	case 'x':
		if room < 4 {
			if room == 2 || spell.HEX_NIBBLE[base[2]] < 16 {
				return 0, 0, false, true, false
			}
			return 0, 0, false, false, false
		}
		hi := spell.HEX_NIBBLE[base[2]]
		lo := spell.HEX_NIBBLE[base[3]]
		if (hi | lo) & 0xF0 != 0 {
			return 0, 0, false, false, false
		}
		buf[0] = (hi << 4) | lo
		return 1, 4, true, false, true
	case 'u':
		if room < 3 {
			return 0, 0, false, true, false
		}
		if base[2] != '{' {
			return 0, 0, false, false, false
		}
		p := 3
		cp := u32(0)
		digits := 0
		for p < room && base[p] != '}' {
			nib := spell.HEX_NIBBLE[base[p]]
			if nib >= 16 {
				return 0, 0, false, false, false
			}
			if digits == 0 && cp == 0 && nib == 0 {
				// Leading zeros allowed.
			}
			if cp > 0x10FFFF {
				return 0, 0, false, false, false
			}
			cp = (cp << 4) | u32(nib)
			digits += 1
			p += 1
		}
		if p >= room {
			return 0, 0, false, true, false
		}
		if digits == 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
			return 0, 0, false, false, false
		}
		enc, enc_n := utf8.encode_rune(rune(cp))
		buf^ = enc
		return enc_n, p + 1, false, false, true
	case '0' ..= '9':
		val := int(c - '0')
		p := 2
		if p < room && base[p] >= '0' && base[p] <= '9' {
			val = val * 10 + int(base[p] - '0')
			p += 1
			if p < room && base[p] >= '0' && base[p] <= '9' {
				val = val * 10 + int(base[p] - '0')
				p += 1
			}
		}
		if val > 255 {
			return 0, 0, false, false, false
		}
		buf[0] = u8(val)
		return 1, p, true, false, true
	}
	return 0, 0, false, false, false
}

// Streaming piece reader for Lua strings (quoted, long-bracket, and integer keys).
@(private)
Lua_Stream_Mode :: enum u8 {
	Raw,
	Quoted,
	Long,
	Int_Key,
}

@(private)
Lua_Stream :: struct {
	raw:    []u8,
	pos:    int,
	mode:   Lua_Stream_Mode,
	lax:    bool,
	bad:    bool,
	num:    [24]u8,
	num_n:  int,
	utf:    [4]u8,
}

@(private)
lua_stream_init :: proc "contextless" (src: []u8, t: tape.Token) -> Lua_Stream #no_bounds_check {
	if t.spelling & tape.SPELLING_PLACED != 0 && t.spelling & tape.SPELLING_DECODE != 0 && t.n == 0 {
		s := Lua_Stream{mode = .Int_Key}
		s.num_n = spell.put_u64(&s.num[0], t.lo)
		return s
	}
	if !tape.token_in_bounds(src, t) {
		return {}
	}
	raw := src[t.lo:][:t.n]
	if t.spelling & SPELLING_INT_KEY != 0 {
		s := Lua_Stream{mode = .Int_Key}
		num := lua_number(src, tape.Token{lo = t.lo, n = t.n, kind = .Number, spelling = (t.spelling & ~SPELLING_INT_KEY)})
		if num.kind == .Int {
			s.num_n = spell.put_i64(&s.num[0], i64(num.bits))
		} else if num.kind == .Uint {
			s.num_n = spell.put_u64(&s.num[0], num.bits)
		} else {
			n, ok := spell.put_f64(&s.num[0], transmute(f64)num.bits)
			s.num_n = n if ok else 0
			s.bad = !ok
		}
		return s
	}
	if t.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX) == 0 {
		return {raw = raw, mode = .Raw}
	}
	if t.spelling & SPELLING_LONG_BRACKET != 0 {
		pos := 0
		if len(raw) > 0 && (raw[0] == '\n' || raw[0] == '\r') {
			if raw[0] == '\r' && len(raw) > 1 && raw[1] == '\n' {
				pos = 2
			} else if raw[0] == '\n' && len(raw) > 1 && raw[1] == '\r' {
				pos = 2
			} else {
				pos = 1
			}
		}
		return {raw = raw, pos = pos, mode = .Long, lax = (t.spelling & tape.SPELLING_LAX) != 0}
	}
	return {raw = raw, mode = .Quoted, lax = (t.spelling & tape.SPELLING_LAX) != 0}
}

@(private, require_results)
lua_stream_next :: proc "contextless" (r: ^Lua_Stream) -> (piece: []u8, ok: bool) #no_bounds_check {
	switch r.mode {
	case .Int_Key:
		if r.pos >= r.num_n {
			return nil, false
		}
		r.pos = r.num_n
		return r.num[:r.num_n], true
	case .Raw:
		if r.pos >= len(r.raw) {
			return nil, false
		}
		r.pos = len(r.raw)
		return r.raw, true
	case .Long:
		raw := r.raw
		n := len(raw)
		i := r.pos
		if i >= n {
			return nil, false
		}
		base := raw_data(raw)
		end_p := base[n:]
		b := raw[i]
		if b == '\r' {
			if i + 1 < n && raw[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			r.pos = i
			r.utf[0] = '\n'
			return r.utf[:1], true
		}
		if b == '\n' && i + 1 < n && raw[i + 1] == '\r' {
			r.pos = i + 2
			r.utf[0] = '\n'
			return r.utf[:1], true
		}
		if r.lax && b >= 0x80 {
			q, st := kernel.utf8_step(base[i:], end_p)
			if st == .Ok {
				clen := intrinsics.ptr_sub(q, base[i:])
				r.pos = i + clen
				return raw[i : i + clen], true
			}
			r.pos = intrinsics.ptr_sub(q, base)
			return spell.REPLACEMENT[:], true
		}
		start := i
		i += 1
		for i < n && raw[i] != '\r' && !(raw[i] == '\n' && i + 1 < n && raw[i + 1] == '\r') && (!r.lax || raw[i] < 0x80) {
			i += 1
		}
		r.pos = i
		return raw[start:i], true
	case .Quoted:
		raw := r.raw
		n := len(raw)
		i := r.pos
		base := raw_data(raw)
		end_p := base[n:]
		for i < n {
			b := raw[i]
			if b == '\\' {
				out_n, step, _, _, eok := decode_lua_escape(base[i:], n - i, &r.utf)
				if !eok {
					r.bad = true
					r.pos = n
					return nil, false
				}
				i += step
				r.pos = i
				if out_n == 0 {
					continue // `\z`
				}
				return r.utf[:out_n], true
			}
			if r.lax && b >= 0x80 {
				q, st := kernel.utf8_step(base[i:], end_p)
				if st == .Ok {
					clen := intrinsics.ptr_sub(q, base[i:])
					r.pos = i + clen
					return raw[i : i + clen], true
				}
				r.pos = intrinsics.ptr_sub(q, base)
				return spell.REPLACEMENT[:], true
			}
			start := i
			i += 1
			for i < n && raw[i] != '\\' && (!r.lax || raw[i] < 0x80) {
				i += 1
			}
			r.pos = i
			return raw[start:i], true
		}
		r.pos = n
		return nil, false
	}
	return nil, false
}

@(private, require_results)
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if !tape.token_in_bounds(src, t) && (t.spelling & tape.SPELLING_PLACED == 0 || t.n != 0) {
		return "", false
	}
	if t.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX | SPELLING_INT_KEY | tape.SPELLING_PLACED) == 0 {
		return string(src[t.lo:][:t.n]), true
	}
	r := lua_stream_init(src, t)
	s, ok = tape.stream_text_decoded(&r, buf, lua_stream_next)
	if !ok || r.bad {
		return "", false
	}
	return s, true
}

@(private, require_results)
is_valid_placed :: #force_inline proc "contextless" (t: tape.Token) -> bool {
	return (t.spelling & tape.SPELLING_PLACED) != 0 && (t.spelling & tape.SPELLING_DECODE) != 0 && t.n == 0
}

@(private, require_results)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if (!tape.token_in_bounds(src, t) && !is_valid_placed(t)) || (!tape.token_in_bounds(other, o) && !is_valid_placed(o)) {
		return false
	}
	if (t.spelling | o.spelling) & (tape.SPELLING_DECODE | tape.SPELLING_LAX | SPELLING_INT_KEY | tape.SPELLING_PLACED) == 0 {
		return string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	return tape.stream_same_text(src, t, other, o, lua_stream_init, lua_stream_next)
}

@(private, require_results)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if !tape.token_in_bounds(src, t) && !is_valid_placed(t) {
		return tape.text_hash(nil, seed)
	}
	if t.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX | SPELLING_INT_KEY | tape.SPELLING_PLACED) == 0 {
		return tape.text_hash(src[t.lo:][:t.n], seed)
	}
	return tape.stream_key_hash(src, t, lua_stream_init, lua_stream_next, seed)
}
