package mock_tape

import "core:math"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Shared tape-only mock format callbacks and decoding/spelling utilities for Layer 2–4 test packages.
// Imports only `lib/base/spell` and `lib/core/tape` (zero `lib/schema/*`, `lib/ops/*`, or format imports).

@(rodata)
RULES := tape.Rules {
	format  = "mock",
	details = {
		{},
		{"bad_syntax", "Bad mock syntax"},
	},
}

// Bounds callback for formats where only quoted strings carry 1-byte delimiters.
bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (u8, u8) {
	if t.kind == .String {
		return bounds_quoted(src, t)
	}
	return 0, 0
}

// Bounds callback for formats where any token marked `SPELLING_QUOTED` carries 1-byte delimiters.
bounds_quoted :: proc "contextless" (_: []u8, t: tape.Token) -> (u8, u8) {
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

// Bounds callback for delimiter-free formats (e.g. markup).
bounds_none :: proc "contextless" (_: []u8, _: tape.Token) -> (u8, u8) {
	return 0, 0
}

// Conservative upper bound on node count for `build.read_build` / `build.read_scan`.
bound :: proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 2
}

// Parses one ASCII hex digit.
hex_val :: proc "contextless" (c: u8) -> (u32, bool) {
	switch c {
	case '0' ..= '9': return u32(c - '0'), true
	case 'a' ..= 'f': return u32(c - 'a' + 10), true
	case 'A' ..= 'F': return u32(c - 'A' + 10), true
	}
	return 0, false
}

// Encodes a BMP rune (`r < 0x10000`) into `b` as UTF-8 and returns the byte count written.
utf8_put :: proc "contextless" (b: []u8, r: rune) -> int {
	switch {
	case r < 0x80:
		b[0] = u8(r)
		return 1
	case r < 0x800:
		b[0], b[1] = 0xC0 | u8(r >> 6), 0x80 | u8(r & 0x3F)
		return 2
	}
	b[0], b[1], b[2] = 0xE0 | u8(r >> 12), 0x80 | u8(r >> 6 & 0x3F), 0x80 | u8(r & 0x3F)
	return 3
}

@(private = "file")
parse_hex4 :: proc "contextless" (s: []u8) -> (u32, bool) {
	if len(s) < 4 {
		return 0, false
	}
	r: u32
	for d in s[:4] {
		v, ok := hex_val(d)
		if !ok {
			return 0, false
		}
		r = (r << 4) | v
	}
	return r, true
}

// Decodes JSON-style backslash escapes (`\n`, `\t`, `\r`, `\b`, `\f`, `\"`, `\\`, `\uXXXX`, surrogate pairs, `\<c>`) into `buf`.
unescape_json :: proc "contextless" (raw: []u8, buf: []u8, allow_bmp := true) -> (string, bool) {
	w := 0
	for i := 0; i < len(raw); i += 1 {
		c := raw[i]
		if c == '\\' && i + 1 < len(raw) {
			i += 1
			if raw[i] == 'u' {
				u1, ok := parse_hex4(raw[i + 1:])
				if !ok {
					return "", false
				}
				i += 4
				r := rune(u1)
				if u1 >= 0xD800 && u1 <= 0xDBFF && i + 6 < len(raw) && raw[i + 1] == '\\' && raw[i + 2] == 'u' {
					if u2, ok2 := parse_hex4(raw[i + 3:]); ok2 && u2 >= 0xDC00 && u2 <= 0xDFFF {
						r = rune(0x10000 + ((u1 - 0xD800) << 10) | (u2 - 0xDC00))
						i += 6
					}
				}
				if !allow_bmp && r >= 0x80 {
					return "", false
				}
				enc, n := utf8.encode_rune(r)
				if w + n > len(buf) {
					return "", false
				}
				w += copy(buf[w:], enc[:n])
				continue
			}
			switch raw[i] {
			case 'n': c = '\n'
			case 't': c = '\t'
			case 'r': c = '\r'
			case 'b': c = '\b'
			case 'f': c = '\f'
			case:     c = raw[i]
			}
		}
		if w >= len(buf) {
			return "", false
		}
		buf[w] = c
		w += 1
	}
	return string(buf[:w]), true
}

// Formats a `SPELLING_PLACED` synthetic column index as `<prefix><decimal>` in `buf`.
decode_placed_prefixed :: proc "contextless" (v: u64, prefix: u8, buf: []u8) -> (string, bool) {
	if len(buf) < 24 {
		return "", false
	}
	buf[0] = prefix
	n := spell.put_u64(&buf[1], v)
	return string(buf[:1 + n]), true
}

// Room callback that reserves 24 bytes for `SPELLING_PLACED` synthetic keys and `int(t.n)` otherwise.
room_placed :: proc "contextless" (src: []u8, t: tape.Node, ext: ^tape.Format_Ext) -> int {
	if t.spelling & tape.SPELLING_PLACED != 0 {
		return 24
	}
	return room_raw(src, t, ext)
}

// Parses special floats plus optional leading `+` followed by strict decimal (`spell.number_strict`), else `.Wide`.
number_signed_special :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	raw := src[t.lo:][:t.n]
	if num, ok := parse_special_float(string(raw)); ok {
		return num
	}
	lo := t.lo + 1 if len(raw) > 0 && raw[0] == '+' else t.lo
	if n, ok := spell.number_strict(src, lo, t.lo + u64(t.n)); ok {
		return n
	}
	return {kind = .Wide}
}

// Formats a `SPELLING_PLACED` synthetic column index as a right-aligned decimal string in `buf`.
decode_placed_decimal :: proc "contextless" (v_in: u64, buf: []u8) -> (string, bool) {
	if len(buf) < 24 {
		return "", false
	}
	v := v_in
	at := len(buf)
	for {
		at -= 1
		buf[at] = '0' + u8(v % 10)
		v /= 10
		if v == 0 {
			break
		}
	}
	return string(buf[at:]), true
}

// Formats a decoded `spell.Number` into `buf` (returns `false` for `.Wide` or insufficient room).
format_number :: proc "contextless" (n: spell.Number, buf: []u8, min_room := 32) -> (string, bool) {
	if len(buf) < min_room {
		return "", false
	}
	switch n.kind {
	case .Int:   return string(buf[:spell.put_i64(&buf[0], i64(n.bits))]), true
	case .Uint:  return string(buf[:spell.put_u64(&buf[0], n.bits)]), true
	case .Float:
		k, ok := spell.put_f64(&buf[0], transmute(f64)n.bits)
		return string(buf[:k]), ok
	case .Wide:
		return "", false
	}
	return "", false
}

// Parses non-finite float spellings (`NaN`, `Infinity`, `-Infinity`, `Inf`, `+Inf`, `-Inf`).
parse_special_float :: proc "contextless" (s: string) -> (spell.Number, bool) {
	switch s {
	case "NaN":
		return {bits = transmute(u64)math.nan_f64(), kind = .Float}, true
	case "Infinity", "Inf", "+Inf":
		return {bits = transmute(u64)math.inf_f64(1), kind = .Float}, true
	case "-Infinity", "-Inf":
		return {bits = transmute(u64)math.inf_f64(-1), kind = .Float}, true
	}
	return {}, false
}

// Strict JSON number parser callback (`spell.number_strict`, returning `.Wide` on failure).
number_strict :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	if n, ok := spell.number_strict(src, t.lo, t.lo + u64(t.n)); ok {
		return n
	}
	return {kind = .Wide}
}

// Lax number parser callback: handles special floats, `_` separators, leading `+`, and leading `.` / `-.`.
number_lax :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	raw := string(src[t.lo:][:t.n])
	if num, ok := parse_special_float(raw); ok {
		return num
	}
	buf: [64]u8 = ---
	n := 0
	for c, i in transmute([]u8)raw {
		if c == '_' || (c == '+' && i == 0) {
			continue
		}
		need := 2 if c == '.' && (n == 0 || buf[n - 1] == '-') else 1
		if n + need >= len(buf) {
			return {kind = .Wide}
		}
		if need == 2 {
			buf[n] = '0'
			n += 1
		}
		buf[n] = c
		n += 1
	}
	if num, ok := spell.number_strict(buf[:n], 0, u64(n)); ok {
		return num
	}
	return {kind = .Wide}
}

// ---------------------------------------------------------------------------
// Generic decoded comparison & hashing helpers
// ---------------------------------------------------------------------------

@(private = "file")
decode_token :: proc "contextless" (
	src: []u8,
	t: tape.Token,
	buf: []u8,
	$dec: proc "contextless" ([]u8, tape.Node, []u8, ^tape.Format_Ext) -> (string, bool),
	raw_if_undecoded: bool,
) -> (string, bool) {
	if raw_if_undecoded && t.spelling & tape.SPELLING_DECODE == 0 {
		return string(src[t.lo:][:t.n]), true
	}
	return dec(src, t, buf, nil)
}

// Compares two tokens after decoding through `dec`.
same_text_with :: proc "contextless" (
	src: []u8,
	t: tape.Token,
	other: []u8,
	o: tape.Token,
	$dec: proc "contextless" ([]u8, tape.Node, []u8, ^tape.Format_Ext) -> (string, bool),
	raw_if_undecoded := false,
	fallback_raw := true,
) -> bool {
	ba, bb: [512]u8 = ---, ---
	sa, oka := decode_token(src, t, ba[:], dec, raw_if_undecoded)
	sb, okb := decode_token(other, o, bb[:], dec, raw_if_undecoded)
	if oka && okb {
		return sa == sb
	}
	return fallback_raw && t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

// Hashes a token after decoding through `dec`.
key_hash_with :: proc "contextless" (
	src: []u8,
	t: tape.Token,
	$dec: proc "contextless" ([]u8, tape.Node, []u8, ^tape.Format_Ext) -> (string, bool),
	raw_if_undecoded := false,
	seed: u64 = 0,
) -> u32 {
	buf: [512]u8 = ---
	if s, ok := decode_token(src, t, buf[:], dec, raw_if_undecoded); ok {
		return tape.text_hash(transmute([]u8)s, seed)
	}
	return tape.text_hash(src[t.lo:][:t.n], seed)
}

// ---------------------------------------------------------------------------
// Raw (identity) format callbacks
// ---------------------------------------------------------------------------

room_raw :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	return int(t.n)
}

decode_raw :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	n := int(t.n)
	if len(buf) < n {
		return "", false
	}
	copy(buf[:n], src[t.lo:][:n])
	return string(buf[:n]), true
}

same_text_raw :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

key_hash_raw :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return tape.text_hash(src[t.lo:][:t.n], seed)
}

// ---------------------------------------------------------------------------
// Standard JSON-like format callbacks
// ---------------------------------------------------------------------------

room_json :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	return int(t.n) + 4
}

decode_json :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, ext: ^tape.Format_Ext) -> (string, bool) {
	if t.kind == .Number || t.spelling & tape.SPELLING_DECODE == 0 {
		return decode_raw(src, t, buf, ext)
	}
	return unescape_json(src[t.lo:][:t.n], buf)
}

same_text_json :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return same_text_with(src, t, other, o, decode_json, false, false)
}

key_hash_json :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return key_hash_with(src, t, decode_json, false, seed)
}

// Locates the closing `}` or `]` byte offset (exclusive) for a JSON-like container node (skipping `//` comments).
close_end_json :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return 0, false
	}
	t := doc.nodes[at]
	if t.kind < .Array {
		return 0, false
	}
	want: u8 = '}' if t.kind == .Object else ']'
	pos := t.lo
	if t.n > 1 {
		last := doc.nodes[at + tape.Node_Index(t.n) - 1]
		if last.kind >= .Array {
			if sub_end, ok := close_end_json(doc, at + tape.Node_Index(t.n) - 1); ok {
				pos = sub_end
			}
		} else {
			_, tail := bounds_quoted(doc.src, last)
			pos = last.lo + u64(last.n) + u64(tail)
		}
	}
	for pos < u64(len(doc.src)) {
		c := doc.src[pos]
		if c == '/' && pos + 1 < u64(len(doc.src)) && doc.src[pos + 1] == '/' {
			for pos < u64(len(doc.src)) && doc.src[pos] != '\n' {
				pos += 1
			}
			continue
		}
		if c == want {
			return pos + 1, true
		}
		pos += 1
	}
	return 0, false
}

// ---------------------------------------------------------------------------
// Markup (`#text` key-aware) format callbacks
// ---------------------------------------------------------------------------

name_eq_ci :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca, cb := a[i], b[i]
		if ca >= 'A' && ca <= 'Z' { ca |= 0x20 }
		if cb >= 'A' && cb <= 'Z' { cb |= 0x20 }
		if ca != cb {
			return false
		}
	}
	return true
}

@(private = "file")
markup_text :: proc "contextless" (src: []u8, t: tape.Token) -> string {
	return tape.TEXT_KEY if tape.is_text_key(t) else string(src[t.lo:][:t.n])
}

room_markup :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	return len(tape.TEXT_KEY) if tape.is_text_key(t) else int(t.n)
}

decode_markup :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	raw := markup_text(src, t)
	if len(buf) < len(raw) {
		return "", false
	}
	return string(buf[:copy(buf, raw)]), true
}

same_text_markup :: proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
	return markup_text(src, a) == markup_text(other, b)
}

key_hash_markup :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return tape.text_hash(transmute([]u8)markup_text(src, t), seed)
}

same_text_markup_ci :: proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
	return name_eq_ci(markup_text(src, a), markup_text(other, b))
}

key_hash_markup_ci :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if tape.is_text_key(t) {
		return tape.text_hash(transmute([]u8)string(tape.TEXT_KEY), seed)
	}
	buf: [128]u8 = ---
	raw := src[t.lo:][:t.n]
	n := min(len(raw), len(buf))
	for i in 0 ..< n {
		c := raw[i]
		if c >= 'A' && c <= 'Z' { c |= 0x20 }
		buf[i] = c
	}
	return tape.text_hash(buf[:n], seed)
}
