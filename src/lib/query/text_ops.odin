package query

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// UTF-8 code-point, grapheme-cluster, case, slicing, repeat, split, and trim operations over strings.

// The code point at byte `i` of `s` and the bytes it takes, where `i < len(s)`, read as jq 1.8.2 reads ill-formed text:
// a lead byte announces its sequence (C2 to DF two bytes, E0 to EF three, F0 to F4 four, any other byte one) and takes the
// continuation bytes up to the first byte that is none, or every byte left when the text ends first. A sequence that is
// no well-formed code point is U+FFFD with `ok` false.
@(require_results)
utf8_sequence :: proc "contextless" (s: string, i: int) -> (r: rune, w: int, ok: bool) {
	if s[i] < 0x80 {
		return rune(s[i]), 1, true
	}
	if r, w = utf8.decode_rune_in_string(s[i:]); r != utf8.RUNE_ERROR || w != 1 {
		return r, w, true
	}
	announced := 1
	switch c := s[i]; {
	case 0xC2 <= c && c < 0xE0:
		announced = 2
	case 0xE0 <= c && c < 0xF0:
		announced = 3
	case 0xF0 <= c && c < 0xF5:
		announced = 4
	}
	w = min(announced, len(s) - i)
	if w == announced {
		for k in 1 ..< announced {
			if s[i + k] & 0xC0 != 0x80 {
				w = k
				break
			}
		}
	}
	return utf8.RUNE_ERROR, w, false
}

// The code points of `s`, each ill-formed sequence one as `utf8_sequence` reads it.
codepoint_count :: proc "contextless" (s: string) -> int {
	b := transmute([]u8)s
	if kernel.utf8_valid(b) {
		return kernel.count_chars(b)
	}
	n := 0
	i := 0
	for i < len(s) {
		_, w, _ := utf8_sequence(s, i)
		i += w
		n += 1
	}
	return n
}

// The spelling of string `v` when a document holds it, whose `SPELLING_LAX` bit says whether it may be ill-formed UTF-8.
@(private = "file")
tape_spelling :: #force_inline proc "contextless" (v: Value) -> (spelling: u16, held: bool) {
	u := v
	if v.kind == .Overlay {
		u = overlay_unwrap_scalar(v)
	}
	if u.kind == .Node && u.p != nil {
		return node_token(u).spelling, true
	}
	if u.kind == .String && u.held {
		if sb := (^Str_Block)(block_of(u)); sb.flags & BLOCK_HAS_DOC != 0 {
			return str_doc_slot(sb)^.doc.nodes[sb.node].spelling, true
		}
	}
	return 0, false
}

// The code points of string `v`. A string a document holds with no `SPELLING_LAX` is valid UTF-8, read in place or
// decoded, so its lead bytes are counted without validating it, and its length is the count when `SPELLING_ASCII` is set.
codepoint_count_of :: proc "contextless" (v: Value) -> int {
	if sp, held := tape_spelling(v); held && sp & tape.SPELLING_LAX == 0 {
		if sp & tape.SPELLING_ASCII != 0 {
			if u := overlay_unwrap_scalar(v) if v.kind == .Overlay else v; u.kind == .Node {
				return int(node_token(u).n)
			}
		}
		return kernel.count_chars(transmute([]u8)text_of(v))
	}
	return codepoint_count(text_of(v))
}

// The byte offset of code point `k` of `s`, `len(s)` past its last, counting as `codepoint_count` does.
codepoint_offset :: proc "contextless" (s: string, k: int) -> int {
	i := 0
	for _ in 0 ..< k {
		if i >= len(s) {
			return len(s)
		}
		_, w, _ := utf8_sequence(s, i)
		i += w
	}
	return i
}

// Whether every byte of `s` is printable ASCII (0x20..0x7E), where every byte is one grapheme cluster.
@(private = "file")
is_plain_ascii :: #force_inline proc "contextless" (s: string) -> bool {
	for b in transmute([]u8)s {
		if b < 0x20 || b >= 0x7F {
			return false
		}
	}
	return true
}

// The extended grapheme clusters of `s` per UAX #29.
grapheme_count :: proc(s: string) -> int {
	if len(s) == 0 {
		return 0
	}
	if is_plain_ascii(s) {
		return len(s)
	}
	it := utf8.decode_grapheme_iterator_make(s)
	n := 0
	for _, _ in utf8.decode_grapheme_iterate(&it) {
		n += 1
	}
	return n
}

// The substring of `s` from extended grapheme cluster `lo` up to before `hi`.
// Negative indices count back from the grapheme count; out-of-range bounds clamp to `[0, count]`,
// and `lo >= hi` yields `""`.
grapheme_slice :: proc(s: string, lo, hi: int) -> string {
	if len(s) == 0 {
		return ""
	}
	if is_plain_ascii(s) {
		n := len(s)
		a := (0 if lo <= -n else lo + n) if lo < 0 else min(lo, n)
		b := (0 if hi <= -n else hi + n) if hi < 0 else min(hi, n)
		return s[a:b] if a < b else ""
	}
	a, b := lo, hi
	if a < 0 || b < 0 {
		n := grapheme_count(s)
		if a < 0 {
			a = 0 if a <= -n else a + n
		}
		if b < 0 {
			b = 0 if b <= -n else b + n
		}
	}
	if b <= a {
		return ""
	}
	it := utf8.decode_grapheme_iterator_make(s)
	idx := 0
	start_byte := -1
	end_byte := len(s)
	for _, g in utf8.decode_grapheme_iterate(&it) {
		if idx == a {
			start_byte = g.byte_index
		}
		if idx == b {
			end_byte = g.byte_index
			break
		}
		idx += 1
	}
	if start_byte < 0 {
		return ""
	}
	return s[start_byte:end_byte]
}

// The extended grapheme clusters of `s` per UAX #29 as an array of strings.
// Returns `(NULL, false)` on allocation failure (recording `.Memory` on `h`).
@(require_results)
grapheme_split :: proc(h: ^Heap, s: string) -> (res: Value, ok: bool) {
	if len(s) == 0 {
		a, st := make_array(h, 0)
		if st != .Ok {
			return NULL, false
		}
		return a, true
	}
	if is_plain_ascii(s) {
		a, st := make_array(h, len(s))
		if st != .Ok {
			return NULL, false
		}
		for i in 0 ..< len(s) {
			part, pst := text_value(h, s[i:i + 1])
			if pst != .Ok {
				release(h, a)
				return NULL, false
			}
			if ast := append_owned(h, &a, part); ast != .Ok {
				release(h, a)
				return NULL, false
			}
		}
		return a, true
	}
	a, st := make_array(h, 0)
	if st != .Ok {
		return NULL, false
	}
	it := utf8.decode_grapheme_iterator_make(s)
	for cluster, _ in utf8.decode_grapheme_iterate(&it) {
		part, pst := text_value(h, cluster)
		if pst != .Ok {
			release(h, a)
			return NULL, false
		}
		if ast := append_owned(h, &a, part); ast != .Ok {
			release(h, a)
			return NULL, false
		}
	}
	return a, true
}

// The code points of `s`, each ill-formed sequence U+FFFD, as an array of integers.
@(require_results)
explode :: proc(h: ^Heap, s: string) -> (res: Value, status: Status) {
	a := make_array(h, codepoint_count(s)) or_return
	defer if status != .Ok {
		release(h, a)
	}
	for i := 0; i < len(s); {
		r, w, _ := utf8_sequence(s, i)
		append_owned(h, &a, int_value(i64(r))) or_return
		i += w
	}
	return a, .Ok
}

// The UTF-8 string of code points `cps`, each an integer in range that is no surrogate, which `bad` names otherwise.
@(require_results)
implode :: proc(h: ^Heap, cps: []i64) -> (v: Value, bad: int, s: Status) {
	n := 0
	for c, i in cps {
		if c < 0 || c > 0x10FFFF || c >= 0xD800 && c < 0xE000 {
			return NULL, i, .Ok
		}
		n += utf8.rune_size(rune(c))
	}
	p: [^]u8
	v, p, s = make_text(h, n)
	if s != .Ok {
		return
	}
	at := 0
	for c in cps {
		bytes, w := utf8.encode_rune(rune(c))
		copy(p[at:at + w], bytes[:w])
		at += w
	}
	return v, -1, .Ok
}

// `s` with ASCII letters made lower case, or upper with `upper`, other bytes as they are.
@(require_results)
ascii_case :: proc(h: ^Heap, v: Value, upper: bool) -> (res: Value, status: Status) {
	s := text_of(v)
	changes := false
	for c in transmute([]u8)s {
		if upper && c - 'a' < 26 || !upper && c - 'A' < 26 {
			changes = true
			break
		}
	}
	if !changes {
		return retain(v), .Ok
	}
	w, p, st := make_text(h, len(s))
	if st != .Ok {
		return NULL, st
	}
	for c, i in transmute([]u8)s {
		p[i] = c ~ 0x20 if upper && c - 'a' < 26 || !upper && c - 'A' < 26 else c
	}
	return w, .Ok
}

// The part of string `v` from code point `from` to before `to`, both clamped to it.
@(require_results)
text_slice :: proc(h: ^Heap, v: Value, from, to: int) -> (res: Value, status: Status) {
	s := text_of(v)
	if to <= from {
		return text_borrowed(""), .Ok
	}
	lo := codepoint_offset(s, from)
	hi := lo + codepoint_offset(s[lo:], to - from)
	if lo == 0 && hi == len(s) {
		return retain(v), .Ok
	}
	return text_value(h, s[lo:hi])
}

// Byte range `[lo_b, hi_b)` covering runes `[lo_r, hi_r)` of UTF-8 string `s`, clamped to `len(s)`.
rune_byte_range :: proc "contextless" (s: string, lo_r, hi_r: int) -> (lo_b, hi_b: int) {
	idx := 0
	lo_b = len(s)
	hi_b = len(s)
	for _, off in s {
		if idx == lo_r {
			lo_b = off
		}
		if idx == hi_r {
			hi_b = off
			return lo_b, hi_b
		}
		idx += 1
	}
	return lo_b, hi_b
}

// `s` repeated `n` times, `n` at least 1.
@(require_results)
text_repeat :: proc(h: ^Heap, v: Value, n: int) -> (res: Value, status: Status) {
	s := text_of(v)
	if n == 1 || len(s) == 0 {
		return retain(v), .Ok
	}
	total := len(s) * n
	if n != 0 && total / n != len(s) || u64(total) > u64(max(u32)) {
		return NULL, fail(h, .Range, .Repeat, v)
	}
	w, p, st := make_text(h, total)
	if st != .Ok {
		return NULL, st
	}
	for i in 0 ..< n {
		runtime.mem_copy_non_overlapping(p[i * len(s):], raw_data(s), len(s))
	}
	return w, .Ok
}

// The parts of string `v` between up to `max_splits` occurrences of `sep` (`max_splits < 0` splits all),
// as an array of strings, an empty `sep` splitting it into its code points. When `keep_empty` is false (jq),
// an empty `v` produces `[]`; when true (sq), empty `v` with non-empty `sep` produces `[v]`.
@(require_results)
text_split :: proc(h: ^Heap, v: Value, sep: string, max_splits := -1, keep_empty := false) -> (res: Value, status: Status) {
	s := text_of(v)
	if max_splits == 0 || (keep_empty && len(s) == 0 && len(sep) != 0) {
		a := make_array(h, 1) or_return
		defer if status != .Ok {
			release(h, a)
		}
		append_owned(h, &a, retain(v)) or_return
		return a, .Ok
	}
	if sp, held := tape_spelling(v); len(sep) != 0 && (!held || sp & tape.SPELLING_LAX != 0) && !kernel.utf8_valid(transmute([]u8)s) {
		// jq splits the text its ill-formed sequences are replaced in, so a separator never matches inside one.
		lossy := text_lossy(h, transmute([]u8)s) or_return
		defer release(h, lossy)
		return text_split(h, lossy, sep, max_splits)
	}
	if len(s) == 0 {
		return make_array(h, 0)
	}
	if len(sep) == 0 {
		total_cps := codepoint_count(s)
		cap_n := min(max_splits, total_cps - 1) + 1 if max_splits >= 0 else total_cps
		a := make_array(h, cap_n) or_return
		defer if status != .Ok {
			release(h, a)
		}
		replacement := spell.REPLACEMENT
		splits := 0
		for i := 0; i < len(s); {
			if max_splits >= 0 && splits >= max_splits {
				tail := text_lossy(h, transmute([]u8)s[i:]) or_return
				append_owned(h, &a, tail) or_return
				break
			}
			_, w, ok := utf8_sequence(s, i)
			part := text_value(h, s[i:i + w] if ok else string(replacement[:])) or_return
			append_owned(h, &a, part) or_return
			i += w
			splits += 1
		}
		return a, .Ok
	}
	raw := transmute([]u8)s
	sep0 := sep[0]
	if len(sep) == 1 {
		first := kernel.index_byte(raw, sep0)
		if first < 0 {
			a := make_array(h, 1) or_return
			defer if status != .Ok {
				release(h, a)
			}
			append_owned(h, &a, retain(v)) or_return
			return a, .Ok
		}
		a := make_array(h, 8 if max_splits < 0 else min(max_splits, 7) + 1) or_return
		defer if status != .Ok {
			release(h, a)
		}
		part := text_value(h, s[:first]) or_return
		append_owned(h, &a, part) or_return
		at := first + 1
		splits := 1
		for at < len(s) && (max_splits < 0 || splits < max_splits) {
			rel := kernel.index_byte(raw[at:], sep0)
			if rel < 0 {
				break
			}
			part = text_value(h, s[at:at + rel]) or_return
			append_owned(h, &a, part) or_return
			at += rel + 1
			splits += 1
		}
		part = text_value(h, s[at:]) or_return
		append_owned(h, &a, part) or_return
		return a, .Ok
	}
	a := make_array(h, 4) or_return
	defer if status != .Ok {
		release(h, a)
	}
	at := 0
	splits := 0
	for i := 0; i + len(sep) <= len(s) && (max_splits < 0 || splits < max_splits); {
		rel := kernel.index_byte(raw[i:len(s) - len(sep) + 1], sep0)
		if rel < 0 {
			break
		}
		i += rel
		if s[i:i + len(sep)] == sep {
			part := text_value(h, s[at:i]) or_return
			append_owned(h, &a, part) or_return
			i += len(sep)
			at = i
			splits += 1
		} else {
			i += 1
		}
	}
	part := text_value(h, s[at:]) or_return
	append_owned(h, &a, part) or_return
	return a, .Ok
}

// Whether code point `r` is white space by Unicode's White_Space property.
@(private = "file")
is_space :: proc "contextless" (r: rune) -> bool {
	switch r {
	case 0x09 ..= 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000 ..= 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
		return true
	}
	return false
}

// String `v` without white space at its start (`left`) and its end (`right`).
@(require_results)
text_trim :: proc(h: ^Heap, v: Value, left, right: bool) -> (res: Value, status: Status) {
	s := text_of(v)
	lo, hi := 0, len(s)
	if left {
		for lo < hi {
			r, w, _ := utf8_sequence(s, lo)
			if !is_space(r) {
				break
			}
			lo += w
		}
	}
	if right && hi > lo && (s[hi - 1] >= 0x80 || is_space(rune(s[hi - 1]))) {
		if kernel.utf8_valid(transmute([]u8)s[lo:hi]) {
			for hi > lo {
				r, w := utf8.decode_last_rune_in_string(s[lo:hi])
				if !is_space(r) {
					break
				}
				hi -= w
			}
		} else {
			// A sequence cut short swallows the bytes after it, so only a forward read finds where the last one starts.
			end := lo
			for i := lo; i < hi; {
				r, w, _ := utf8_sequence(s, i)
				i += w
				if !is_space(r) {
					end = i
				}
			}
			hi = end
		}
	}
	if lo == 0 && hi == len(s) {
		return retain(v), .Ok
	}
	return text_value(h, s[lo:hi])
}

// String `v` without leading (`left`) or trailing (`right`) runes present in `chars`.
@(require_results)
text_trim_chars :: proc(h: ^Heap, v: Value, chars: string, left, right: bool) -> (res: Value, status: Status) {
	s := text_of(v)
	trimmed := s
	if left {
		trimmed = strings.trim_left(trimmed, chars)
	}
	if right {
		trimmed = strings.trim_right(trimmed, chars)
	}
	if len(trimmed) == len(s) {
		return retain(v), .Ok
	}
	return text_value(h, trimmed)
}
