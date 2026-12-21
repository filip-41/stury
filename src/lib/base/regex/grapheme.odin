#+private
package regex

// \X's extended grapheme clusters, which the matcher steps over.

import "stury:lib/base/spell"

// \X: an extended grapheme cluster under Oniguruma 6.9.10's UAX #29 rule set (no GB9c),
// backed by the Unicode 17.0 GCB tables in unicode_tables.odin.
@(require_results)
grapheme :: proc(s: string, pos: int, behind: ^Grapheme_Behind) -> int {
	if pos >= len(s) {
		return -1
	}
	prev, w := decode(s, pos)
	p := pos + w
	// When `pos` is a continuation byte (e.g. after an empty match in global search), `start` is the
	// enclosing character's lead byte so GB4, Prepend, Hangul, and lookbehind state read the whole rune.
	start := pos
	if spell.is_continuation(s[pos]) {
		start = spell.char_start(s, pos)
		prev, _ = decode(s, start)
	}
	if in_table(TABLE_GCB_ALONE, prev) { // GB3, GB4
		return p + 1 if start == pos && prev == '\r' && p < len(s) && s[p] == '\n' else p
	}
	before_emoji, before_regional: bool
	if in_table(TABLE_REGIONAL, prev) || prev == 0x200D || is_gcb_extend(prev) {
		before_emoji, before_regional = grapheme_behind(behind, s, start)
	}
	// An odd count of regional indicators so far, Extended_Pictographic Extend* so far, and a ZWJ after them.
	regional := !before_regional && in_table(TABLE_REGIONAL, prev)
	emoji := in_table(TABLE_PICTOGRAPHIC, prev) || before_emoji && is_gcb_extend(prev)
	zwj := before_emoji && prev == 0x200D
	for p < len(s) {
		r, rw := decode(s, p)
		joins: bool
		switch {
		case in_table(TABLE_GCB_ALONE, r): // GB5
		case hangul_joins(prev, r), in_table(TABLE_GCB_JOIN, r), in_table(TABLE_GCB_PREPEND, prev): // GB6-GB9b
			joins = true
		case zwj:
			joins = in_table(TABLE_PICTOGRAPHIC, r) // GB11
		case regional:
			joins = in_table(TABLE_REGIONAL, r) // GB12, GB13
		}
		if !joins {
			break
		}
		zwj = emoji && r == 0x200D
		emoji = in_table(TABLE_PICTOGRAPHIC, r) || emoji && is_gcb_extend(r)
		regional = !regional && in_table(TABLE_REGIONAL, r)
		if !spell.is_continuation(s[p]) {
			prev = r
		}
		p += rw
	}
	return p
}

// Grapheme_Cluster_Break=Extend: Grapheme_Extend plus emoji skin-tone modifiers (U+1F3FB..=U+1F3FF).
@(private = "file", require_results)
is_gcb_extend :: #force_inline proc "contextless" (r: rune) -> bool {
	return in_table(TABLE_GRAPHEME_EXTEND, r) || r >= 0x1F3FB && r <= 0x1F3FF
}

// Lookbehind cache for \X (GB11, GB12/13): whether the complete characters before `pos` end in
// Extended_Pictographic Extend* and in an odd run of Regional_Indicator. `pos` is always a character
// boundary (or 0), so advancing queries scan each character at most once.
Grapheme_Behind :: struct {
	pos:             int, // 0 for none kept
	emoji, regional: bool,
}

@(private = "file", require_results)
grapheme_behind :: proc(b: ^Grapheme_Behind, s: string, pos: int) -> (emoji, regional: bool) {
	// `pos` and `stop` are character boundaries (or 0), so the walk reads complete characters in `s[stop:pos]`
	// and falls back to `b` for everything strictly before `stop`.
	stop := b.pos if 0 < b.pos && b.pos <= pos else 0
	r, _, found := run_back(s, pos, stop, true)
	emoji = in_table(TABLE_PICTOGRAPHIC, r) if found else stop > 0 && b.emoji
	_, n, ended := run_back(s, pos, stop, false)
	regional = (n & 1 == 1) != (!ended && stop > 0 && b.regional)
	b^ = {pos, emoji, regional}
	return
}

// \y / \Y: reports whether `pos` lies on an extended grapheme cluster boundary (UAX #29, no GB9c).
@(require_results)
text_segment_boundary :: proc "contextless" (s: string, pos: int) -> bool {
	if pos == 0 || pos == len(s) {
		return true
	}
	if spell.is_continuation(s[pos]) {
		return false
	}
	start := spell.char_start(s, pos - 1)
	prev, _ := decode(s, start)
	r, _ := decode(s, pos)
	if prev == '\r' && r == '\n' { // GB3
		return false
	}
	if in_table(TABLE_GCB_ALONE, prev) || in_table(TABLE_GCB_ALONE, r) { // GB4, GB5
		return true
	}
	if hangul_joins(prev, r) || in_table(TABLE_GCB_JOIN, r) || in_table(TABLE_GCB_PREPEND, prev) { // GB6-GB9b
		return false
	}
	if prev == 0x200D && in_table(TABLE_PICTOGRAPHIC, r) { // GB11
		before, _, found := run_back(s, start, 0, true)
		if found && in_table(TABLE_PICTOGRAPHIC, before) {
			return false
		}
	}
	if in_table(TABLE_REGIONAL, prev) && in_table(TABLE_REGIONAL, r) { // GB12, GB13
		_, n, _ := run_back(s, start, 0, false)
		return n & 1 == 1
	}
	return true
}

// Counts Extend (when `$EXTEND`) or Regional_Indicator runes ending `s[stop:pos]`, and returns the
// rune immediately preceding them when the walk `found` one at or after `stop`.
@(private = "file", require_results)
run_back :: proc "contextless" (s: string, pos, stop: int, $EXTEND: bool) -> (r: rune, n: int, found: bool) {
	for q := pos; q > stop; n += 1 {
		if q = spell.char_start(s, q - 1); q < stop {
			return
		}
		r, _ = decode(s, q)
		match := is_gcb_extend(r) when EXTEND else in_table(TABLE_REGIONAL, r)
		if !match {
			return r, n, true
		}
	}
	return
}

// GB6-GB8: L × (L | V | LV | LVT), (LV | V) × (V | T), (LVT | T) × T.
@(private = "file", require_results)
hangul_joins :: proc "contextless" (prev, r: rune) -> bool {
	leading :: proc "contextless" (c: rune) -> bool {
		return 0x1100 <= c && c <= 0x115F || 0xA960 <= c && c <= 0xA97C
	}
	// GCB=V includes Hangul Vowel_Jamo plus Kirat Rai vowel signs (Unicode 16/17).
	vowel :: proc "contextless" (c: rune) -> bool {
		return 0x1160 <= c && c <= 0x11A7 || 0xD7B0 <= c && c <= 0xD7C6 || c == 0x16D63 || 0x16D67 <= c && c <= 0x16D6A
	}
	trailing :: proc "contextless" (c: rune) -> bool {
		return 0x11A8 <= c && c <= 0x11FF || 0xD7CB <= c && c <= 0xD7FB
	}
	if leading(prev) {
		return leading(r) || vowel(r) || (0xAC00 <= r && r <= 0xD7A3)
	}
	syll := 0xAC00 <= prev && prev <= 0xD7A3
	if vowel(prev) || syll && (prev - 0xAC00) % 28 == 0 {
		return vowel(r) || trailing(r)
	}
	return (trailing(prev) || syll) && trailing(r)
}
