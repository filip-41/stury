package dotenv

import "base:intrinsics"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/tape"

// Key validation, quote bounds, and allocation-free value decoding for dotenv.

// Lookup table for valid first byte of a dotenv key (`[A-Za-z_]`).
@(private, rodata)
KEY_START: [256]bool = {
	'A' ..= 'Z' = true,
	'a' ..= 'z' = true,
	'_'         = true,
}

// Lookup table for valid continuation byte of a dotenv key (`[A-Za-z0-9_.-]`).
@(private, rodata)
KEY_CONT: [256]bool = {
	'A' ..= 'Z' = true,
	'a' ..= 'z' = true,
	'0' ..= '9' = true,
	'_'         = true,
	'.'         = true,
	'-'         = true,
}

// Reports whether `key` is a valid dotenv variable name (`[A-Za-z_][A-Za-z0-9_.-]*`).
@(private, require_results)
is_valid_key :: proc "contextless" (key: string) -> bool #no_bounds_check {
	if len(key) == 0 || !KEY_START[key[0]] {
		return false
	}
	for i in 1 ..< len(key) {
		if !KEY_CONT[key[i]] {
			return false
		}
	}
	return true
}

// Reports whether `s` can be written unquoted (bare) in dotenv without changing its parsed value.
@(private, require_results)
is_safe_bare_value :: proc "contextless" (s: string, ascii: bool) -> bool #no_bounds_check {
	n := len(s)
	if n == 0 {
		return true
	}
	first := s[0]
	if config.is_hws(first) || config.is_hws(s[n - 1]) {
		return false
	}
	if first == '"' || first == '\'' || first == '`' || first == '#' {
		return false
	}
	for i in 0 ..< n {
		b := s[i]
		if b < 0x20 || b == 0x7F {
			return false
		}
		if ascii && b >= 0x80 {
			return false
		}
		if b == '#' && i > 0 && config.is_hws(s[i - 1]) {
			return false
		}
	}
	return true
}

// Leading and trailing delimiter lengths around scalar token `t` (`1, 1` for quoted values, `0, 0` for bare/keys).
@(private, require_results)
bounds :: proc "contextless" (_: []u8, t: tape.Token) -> (head, tail: u8) {
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

// Upper bound in bytes required to decode scalar `t`.
@(private, require_results)
decode_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.spelling & tape.SPELLING_LAX != 0 {
		if u64(t.n) > u64(max(int) / 3) {
			return -1
		}
		return int(t.n) * 3
	}
	if u64(t.n) > u64(max(int)) {
		return -1
	}
	return int(t.n)
}

// Decodes scalar token `t` from `src` into `buf` without allocating.
// Handles double-quoted backslash escapes via `config.decode_quoted_into` and tolerated invalid UTF-8 (`SPELLING_LAX`).
@(private, require_results)
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return "", false
	}
	raw := src[t.lo:][:t.n]
	if t.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX) == 0 {
		return string(raw), true
	}
	if is_double_quoted(t) && t.spelling & tape.SPELLING_DECODE != 0 {
		if t.spelling & tape.SPELLING_LAX == 0 {
			return config.decode_quoted_into(raw, buf, .Dotenv)
		}
		r := Dotenv_Stream{raw = raw, mode = .Double_Lax}
		return tape.stream_text_decoded(&r, buf, dotenv_stream_next)
	}
	return tape.lax_text_decode(src, t, buf)
}

@(private = "file", rodata)
REPLACEMENT_BYTES := spell.REPLACEMENT

@(private = "file")
is_double_quoted :: #force_inline proc "contextless" (t: tape.Token) -> bool {
	return t.spelling & tape.SPELLING_QUOTED != 0 && (t.spelling & tape.TEXT_STYLE) == tape.text_style_bits(.Double)
}

@(private = "file")
Dotenv_Stream_Mode :: enum u8 {
	Raw,
	Quoted,
	Plain_Lax,
	Double_Lax,
}

@(private = "file")
Dotenv_Stream :: struct {
	raw:    []u8,
	pos:    int,
	mode:   Dotenv_Stream_Mode,
	quoted: config.Quoted_Stream,
	utf:    [4]u8,
}

@(private = "file")
dotenv_stream_init :: proc "contextless" (src: []u8, t: tape.Token) -> Dotenv_Stream {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {}
	}
	raw := src[t.lo:][:t.n]
	if t.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX) == 0 {
		return {raw = raw, mode = .Raw}
	}
	if is_double_quoted(t) && t.spelling & tape.SPELLING_DECODE != 0 {
		if t.spelling & tape.SPELLING_LAX == 0 {
			return {mode = .Quoted, quoted = config.quoted_stream_init(src, t, .Dotenv)}
		}
		return {raw = raw, mode = .Double_Lax}
	}
	if t.spelling & tape.SPELLING_LAX != 0 {
		return {raw = raw, mode = .Plain_Lax}
	}
	return {raw = raw, mode = .Raw}
}

@(private = "file", require_results)
dotenv_stream_next :: proc "contextless" (r: ^Dotenv_Stream) -> ([]u8, bool) #no_bounds_check {
	switch r.mode {
	case .Raw:
		if r.pos >= len(r.raw) {
			return nil, false
		}
		r.pos = len(r.raw)
		return r.raw, true
	case .Quoted:
		return config.quoted_stream_next(&r.quoted)
	case .Plain_Lax:
		if r.pos >= len(r.raw) {
			return nil, false
		}
		p := u64(r.pos)
		piece := tape.lax_utf8_piece(r.raw, &p, u64(len(r.raw)))
		r.pos = int(p)
		return piece, true
	case .Double_Lax:
		raw := r.raw
		n := len(raw)
		i := r.pos
		if i >= n {
			return nil, false
		}
		base := raw_data(raw)
		end_p := base[n:]
		c := raw[i]
		if c == '\\' {
			ch, step := config.decode_escape(base[i:], n - i, .Dotenv)
			if step > 0 {
				enc, enc_n := utf8.encode_rune(ch)
				r.utf = enc
				r.pos = i + step
				return r.utf[:enc_n], true
			}
			if i + 1 >= n {
				r.pos = n
				return nil, false
			}
			q, st := kernel.utf8_step(base[i + 1:], end_p)
			if st == .Ok {
				clen := intrinsics.ptr_sub(q, base[i + 1:])
				r.pos = i + 1 + clen
				return raw[i + 1 : i + 1 + clen], true
			}
			r.pos = intrinsics.ptr_sub(q, base)
			return REPLACEMENT_BYTES[:], true
		}
		if c >= 0x80 {
			q, st := kernel.utf8_step(base[i:], end_p)
			if st == .Ok {
				clen := intrinsics.ptr_sub(q, base[i:])
				r.pos = i + clen
				return raw[i : i + clen], true
			}
			r.pos = intrinsics.ptr_sub(q, base)
			return REPLACEMENT_BYTES[:], true
		}
		start := i
		i += 1
		for i < n && raw[i] < 0x80 && raw[i] != '\\' {
			i += 1
		}
		r.pos = i
		return raw[start:i], true
	}
	return nil, false
}

@(private, require_results)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo || o.lo > u64(len(other)) || u64(o.n) > u64(len(other)) - o.lo {
		return false
	}
	if (t.spelling | o.spelling) & (tape.SPELLING_DECODE | tape.SPELLING_LAX) == 0 {
		return string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	if (t.spelling | o.spelling) & tape.SPELLING_LAX != 0 {
		t_dbl := is_double_quoted(t) && t.spelling & tape.SPELLING_DECODE != 0
		o_dbl := is_double_quoted(o) && o.spelling & tape.SPELLING_DECODE != 0
		if !t_dbl && !o_dbl {
			return tape.lax_same_text(src, t, other, o)
		}
		t_s, o_s := t, o
		if t_s.spelling & tape.SPELLING_LAX != 0 && t_s.spelling & tape.SPELLING_DECODE == 0 {
			t_s = {lo = t.lo, n = t.n, kind = .String, spelling = tape.SPELLING_DECODE | tape.SPELLING_LAX}
		}
		if o_s.spelling & tape.SPELLING_LAX != 0 && o_s.spelling & tape.SPELLING_DECODE == 0 {
			o_s = {lo = o.lo, n = o.n, kind = .String, spelling = tape.SPELLING_DECODE | tape.SPELLING_LAX}
		}
		return tape.stream_same_text(src, t_s, other, o_s, dotenv_stream_init, dotenv_stream_next)
	}
	t_dbl := t.spelling & tape.SPELLING_DECODE != 0 && is_double_quoted(t)
	o_dbl := o.spelling & tape.SPELLING_DECODE != 0 && is_double_quoted(o)
	if !t_dbl && !o_dbl {
		return string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	if (t.spelling & tape.SPELLING_DECODE != 0 && !t_dbl) || (o.spelling & tape.SPELLING_DECODE != 0 && !o_dbl) {
		return tape.stream_same_text(src, t, other, o, dotenv_stream_init, dotenv_stream_next)
	}
	return config.stream_quoted_same_text(src, t, other, o, .Dotenv)
}

@(private, require_results)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return 0
	}
	if t.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX) == 0 {
		return tape.text_hash(src[t.lo:][:t.n], seed)
	}
	if t.spelling & tape.SPELLING_LAX != 0 {
		if !is_double_quoted(t) || t.spelling & tape.SPELLING_DECODE == 0 {
			return tape.lax_key_hash(src, t, seed)
		}
		return tape.stream_key_hash(src, t, dotenv_stream_init, dotenv_stream_next, seed)
	}
	if !is_double_quoted(t) {
		return tape.text_hash(src[t.lo:][:t.n], seed)
	}
	return config.stream_quoted_key_hash(src, t, .Dotenv, seed)
}
