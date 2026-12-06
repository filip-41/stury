// `simd` is unused when `kernel.NO_SIMD` is true, where clean-prefix scans run 8-byte SWAR loops.
#+vet !unused-imports
package toml

import "base:runtime"
import "core:simd"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Key quoting, string spelling, SIMD clean-prefix scanning, indentation, and comment emission for `toml.write`.

// Whether `s` is a valid TOML bare key (non-empty ASCII letters, digits, `_`, `-`).
@(private)
is_bare_key :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for c in transmute([]u8)s {
		if !bare_byte(c) {
			return false
		}
	}
	return true
}

// Makes the spelling of the key at `at` in `t.tmp`: bare when it is letters, digits, `_` and `-` and the key was not
// quoted, else a basic string, or a literal one when it was written as that.
@(private)
spell_key :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	if t.w.nodes[at].kind > .Plain {
		return refuse(t, at)
	}
	s, ok := write.text_of(&t.w, at)
	if !ok {
		return false
	}
	// A key of a TOML text that was not quoted is made of the bytes a bare key has.
	if t.toml && t.w.nodes[at].spelling & tape.SPELLING_QUOTED == 0 {
		t.key = transmute([]u8)s
		return true
	}
	st := tape.style(t.w.doc, at) if t.styled else .None
	if is_bare_key(s) && (st == .None || st == .Plain) {
		t.key = transmute([]u8)s
		return true
	}
	if st == .Single && is_literal(s, false, t.ascii) {
		if !literal_string(t, s, false) {
			return false
		}
	} else if !basic_string(t, s) {
		return false
	}
	t.key = t.tmp[:]
	return true
}

// Whether `s` can be written between single quotes: valid UTF-8, no single quote, and no control character but tab,
// and for a multi-line string a line feed too, but not three quotes in a row. Under `ascii`, non-ASCII bytes are
// rejected because literal strings cannot escape them.
@(private)
is_literal :: proc(s: string, multi: bool, ascii := false) -> bool {
	high: u8 = 0
	for c in transmute([]u8)s {
		high |= c
		if c < 0x20 && c != '\t' && !(multi && c == '\n') || c == 0x7F || c == '\'' && !multi {
			return false
		}
	}
	if high >= 0x80 && (ascii || !utf8.valid_string(s)) {
		return false
	}
	return !multi || !strings.contains(s, "'''")
}

// Makes the literal string of `s` in `t.tmp`.
@(private = "file")
literal_string :: proc(t: ^Writing, s: string, multi: bool) -> bool {
	clear(&t.tmp)
	quote := "'''\n" if multi else "'"
	return push_slice(t, &t.tmp, transmute([]u8)quote) &&
		push_slice(t, &t.tmp, transmute([]u8)s) &&
		push_slice(t, &t.tmp, transmute([]u8)(quote[:3] if multi else quote))
}

// Writes string `s` as TOML spells it by `style`, a basic string when `s` has no spelling in that one.
@(private)
put_string :: proc(t: ^Writing, s: string, style: tape.Style) -> bool {
	ok := true
	switch {
	case style == .Single && is_literal(s, false, t.ascii):                                    ok = literal_string(t, s, false)
	case (style == .Multiline_Single || style == .Literal || style == .Folded) && is_literal(s, true, t.ascii):
		ok = literal_string(t, s, true)
	case style == .Multiline_Double || style == .Multiline_Single || style == .Literal || style == .Folded:
		ok = basic_string(t, s, true)
	case:
		_ = spell_basic_out(t.out, nil, s, false, t.ascii, true)
		return true
	}
	if ok {
		write.put(t.out, t.tmp[:])
	}
	return ok
}

// Makes the basic string of `s` in `t.tmp`: a quote, a backslash and the control bytes escaped, each other character
// as itself (or `\uXXXX`/`\UXXXXXXXX` under `t.ascii`), and with `multi` between triple quotes with its line feeds as
// they are. A string of invalid UTF-8 has no TOML spelling, so each bad byte is a replacement character.
@(private = "file")
basic_string :: proc(t: ^Writing, s: string, multi := false) -> bool {
	clear(&t.tmp)
	if err := spell_basic_out(nil, &t.tmp, s, multi, t.ascii, false); err != nil {
		t.w.err = err
		return false
	}
	return true
}

// Spells `s` as a TOML basic string (or multiline basic string when `multi`), writing directly to `out` under `DIRECT`
// or appending to `dst` otherwise. Under `ascii`, non-ASCII code points are escaped with `\uXXXX` or `\UXXXXXXXX`.
// Shared by `toml.write`, `toml.marshal`, and `toml.edit`.
@(private)
spell_basic_out :: proc(out: ^write.Out, dst: ^[dynamic]u8, s: string, multi: bool, ascii: bool, $DIRECT: bool) -> runtime.Allocator_Error {
	emit :: #force_inline proc(out: ^write.Out, dst: ^[dynamic]u8, b: []u8, $DIRECT: bool) -> runtime.Allocator_Error {
		when DIRECT {
			write.put(out, b)
			return nil
		} else {
			_, err := append(dst, ..b)
			return err
		}
	}
	quote := transmute([]u8)string("\"\"\"\n" if multi else "\"")
	emit(out, dst, quote, DIRECT) or_return
	hex := "0123456789abcdef"
	run := 0
	for i := 0; i < len(s); {
		i += toml_clean_prefix(transmute([]u8)s[i:])
		if i == len(s) {
			break
		}
		c := s[i]
		if c >= 0x80 {
			r, width := utf8.decode_rune_in_string(s[i:])
			if !(r == utf8.RUNE_ERROR && width == 1) {
				if !ascii {
					i += width
					continue
				}
				emit(out, dst, transmute([]u8)s[run:i], DIRECT) or_return
				i += width
				run = i
				u := u32(r)
				esc: [10]u8
				if u <= 0xFFFF {
					esc = {'\\', 'u', hex[(u >> 12) & 15], hex[(u >> 8) & 15], hex[(u >> 4) & 15], hex[u & 15], 0, 0, 0, 0}
					emit(out, dst, esc[:6], DIRECT) or_return
				} else {
					esc = {
						'\\', 'U',
						hex[(u >> 28) & 15], hex[(u >> 24) & 15], hex[(u >> 20) & 15], hex[(u >> 16) & 15],
						hex[(u >> 12) & 15], hex[(u >> 8) & 15], hex[(u >> 4) & 15], hex[u & 15],
					}
					emit(out, dst, esc[:10], DIRECT) or_return
				}
				continue
			}
		}
		emit(out, dst, transmute([]u8)s[run:i], DIRECT) or_return
		i += 1
		run = i
		escape: [6]u8
		n := 2
		escape[0] = '\\'
		switch {
		case c == '"':              escape[1] = '"'
		case c == '\\':             escape[1] = '\\'
		case c == '\n' && multi:    escape[0], n = '\n', 1
		case c == '\n':             escape[1] = 'n'
		case c == '\t':             escape[1] = 't'
		case c == '\r':             escape[1] = 'r'
		case c == '\b':             escape[1] = 'b'
		case c == '\f':             escape[1] = 'f'
		case c < 0x20 || c == 0x7F: escape, n = {'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}, 6
		case ascii:                 escape, n = {'\\', 'u', 'f', 'f', 'f', 'd'}, 6
		case:                       escape, n = {0xEF, 0xBF, 0xBD, 0, 0, 0}, 3
		}
		emit(out, dst, escape[:n], DIRECT) or_return
	}
	emit(out, dst, transmute([]u8)s[run:], DIRECT) or_return
	return emit(out, dst, transmute([]u8)string("\"\"\"" if multi else "\""), DIRECT)
}

// TOML basic string escape table: control bytes, `"`, `\`, DEL, and non-ASCII bytes.
@(private = "file", rodata)
TOML_ESCAPED := [256]bool{0 ..< 32 = true, '"' = true, '\\' = true, 0x7F ..= 0xFF = true}

@(private)
toml_word_hits :: #force_inline proc "contextless" (x: u64) -> bool {
	ONES :: u64(0x0101010101010101)
	HIGH :: u64(0x8080808080808080)
	has_zero :: #force_inline proc "contextless" (x: u64) -> u64 {
		return (x - ONES) & ~x & HIGH
	}
	small := (x - 0x20 * ONES) & ~x & HIGH
	return small | has_zero(x ~ '"' * ONES) | has_zero(x ~ '\\' * ONES) | has_zero(x ~ 0x7F * ONES) | x & HIGH != 0
}

when !kernel.NO_SIMD {
	@(private)
	Toml_Lanes16 :: #simd[16]u8

	@(private)
	toml_dirty16 :: #force_inline proc "contextless" (v: Toml_Lanes16) -> Toml_Lanes16 {
		return kernel.control_or_high16(v, true) | simd.lanes_eq(v, Toml_Lanes16('"')) | simd.lanes_eq(v, Toml_Lanes16('\\'))
	}

	@(private = "file")
	toml_hits :: #force_inline proc "contextless" (v: Toml_Lanes16) -> bool {
		return kernel.any_lane16(toml_dirty16(v))
	}
}

// Longest prefix of `b` with no byte in `TOML_ESCAPED`. Invariant: all loads stay within `b[0 ..< len(b)]`.
@(private = "file", require_results)
toml_clean_prefix :: proc "contextless" (b: []u8) -> int #no_bounds_check {
	p := raw_data(b)
	i := 0
	when !kernel.NO_SIMD {
		for ; i + 16 <= len(b); i += 16 {
			if toml_hits(kernel.load16(p[i:])) {
				break
			}
		}
		if i < len(b) {
			if len(b) >= 16 {
				if i + 16 > len(b) && !toml_hits(kernel.load16(p[len(b) - 16:])) {
					return len(b)
				}
			} else if len(b) >= 8 {
				if !toml_word_hits(kernel.load8(p)) && !toml_word_hits(kernel.load8(p[len(b) - 8:])) {
					return len(b)
				}
			}
		}
	} else {
		for ; i + 8 <= len(b); i += 8 {
			if toml_word_hits(kernel.load8(p[i:])) {
				break
			}
		}
		if i < len(b) && len(b) >= 8 && i + 8 > len(b) && !toml_word_hits(kernel.load8(p[len(b) - 8:])) {
			return len(b)
		}
	}
	for ; i < len(b); i += 1 {
		if TOML_ESCAPED[p[i]] {
			break
		}
	}
	return i
}

// Writes the indent of `level` levels.
@(private)
put_indent :: #force_inline proc(t: ^Writing, level: int) {
	if len(t.unit) == 0 || level == 0 {
		return
	}
	put_indent_slow(t, level)
}

@(private = "file")
put_indent_slow :: #force_no_inline proc(t: ^Writing, level: int) {
	for _ in 0 ..< level {
		write.put(t.out, t.unit)
	}
}

// Whether the array or inline table at `at`, whose children are `members[lo:hi]`, holds a comment, between its brackets
// or on a child, which a broken layout can write.
@(private)
has_notes :: proc(t: ^Writing, at: tape.Node_Index, lo, hi: int) -> bool {
	if !t.comments {
		return false
	}
	for f in comments_of(t, at) {
		if f.kind == .Comment_Foot {
			return true
		}
	}
	for m in t.members[lo:hi] {
		for f in comments_of(t, m.value) {
			if f.kind in tape.COMMENTS {
				return true
			}
		}
	}
	return false
}

// The comments of the value at `at`, none for a document that holds no comment.
@(private)
comments_of :: proc(t: ^Writing, at: tape.Node_Index) -> []tape.Fact {
	return tape.facts_of(t.w.doc, at) if t.comments else nil
}

// Writes the comments of `kind` on `at` as lines at indent `level`, each line of a body after a `#`.
@(private)
put_comments :: proc(t: ^Writing, at: tape.Node_Index, kind: tape.Fact_Kind, level: int) -> (wrote: bool) {
	for f in comments_of(t, at) {
		if f.kind == kind {
			wrote = put_comment_lines(t, f, level) || wrote
		}
	}
	return
}

// Writes the comment on the line where the value at `at` ends, its body joined on one line.
@(private)
put_tail :: proc(t: ^Writing, at: tape.Node_Index) {
	done := false
	for f in comments_of(t, at) {
		if f.kind != .Comment_Inline {
			continue
		}
		body, _ := write.comment_body(t.w.doc, f)
		if done || !comment_holds(body) {
			t.skipped += {.Comment_Inline}
			continue
		}
		done = true
		put_str(t, " #")
		for c in body {
			write.put_byte(t.out, ' ' if c == '\n' || c == '\r' else c)
		}
	}
}

// Notes that the comments of the value at `at` are not written, as it stands where TOML holds none.
@(private)
skip_comments :: proc(t: ^Writing, at: tape.Node_Index) {
	for f in comments_of(t, at) {
		t.skipped += {f.kind}
	}
}

// Writes comment `f` as a line for each line of its body at indent `level`.
@(private = "file")
put_comment_lines :: proc(t: ^Writing, f: tape.Fact, level: int) -> bool {
	body, _ := write.comment_body(t.w.doc, f)
	if !comment_holds(body) {
		t.skipped += {f.kind}
		return false
	}
	rest := string(body)
	if len(rest) == 0 {
		put_indent(t, level)
		put_str(t, "#\n")
		return true
	}
	for line in strings.split_lines_iterator(&rest) {
		put_indent(t, level)
		write.put_byte(t.out, '#')
		put_str(t, line)
		write.put_byte(t.out, '\n')
	}
	return true
}

// Whether a comment of body `b` has a TOML spelling: valid UTF-8 and no control character but tab and the line ends.
@(private = "file")
comment_holds :: proc(b: []u8) -> bool {
	high: u8 = 0
	for c in b {
		high |= c
		if c < 0x20 && c != '\t' && c != '\n' && c != '\r' || c == 0x7F {
			return false
		}
	}
	return high < 0x80 || utf8.valid_string(string(b))
}
