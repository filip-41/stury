package toml

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Key quoting, string spelling, SIMD clean-prefix scanning, indentation, and comment emission for `toml.write`.

// Appends `name` as a TOML key segment (bare when valid ASCII bare key, otherwise basic-quoted).
// Returns `bad_utf8 = true` without appending when `name` contains invalid UTF-8.
@(private, require_results)
append_key_segment :: proc(dst: ^[dynamic]u8, name: string, ascii: bool) -> (bad_utf8: bool, err: runtime.Allocator_Error) {
	if is_bare_key(name) {
		append(dst, name) or_return
		return false, nil
	}
	if !utf8.valid_string(name) {
		return true, nil
	}
	return false, spell_basic_out(nil, dst, name, false, ascii, false)
}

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

// Spells `s` in the requested TOML `style`, writing directly to `out` under `$DIRECT` or appending to `dst`.
// When `allow_yaml_block` is true, `.Literal`/`.Folded` are accepted and unspellable multiline styles fall back to
// multiline basic strings. When `no_trailing_apos` is true, multiline literal strings ending in `'` are rejected.
@(private)
spell_styled_string_out :: proc(out: ^write.Out, dst: ^[dynamic]u8, s: string, style: tape.Style, ascii, allow_yaml_block, no_trailing_apos: bool, $DIRECT: bool) -> (wrote: bool, err: runtime.Allocator_Error) {
	emit_lit :: proc(out: ^write.Out, dst: ^[dynamic]u8, s: string, multi: bool, $DIRECT: bool) -> runtime.Allocator_Error {
		open := "'''\n" if multi else "'"
		close := open[:3] if multi else open
		when DIRECT {
			write.put(out, transmute([]u8)open)
			write.put(out, transmute([]u8)s)
			write.put(out, transmute([]u8)close)
			return nil
		} else {
			append(dst, open) or_return
			append(dst, s) or_return
			append(dst, close) or_return
			return nil
		}
	}
	#partial switch style {
	case .Single:
		if is_literal(s, false, ascii) {
			emit_lit(out, dst, s, false, DIRECT) or_return
			return true, nil
		}
	case .Multiline_Single, .Literal, .Folded:
		if style != .Multiline_Single && !allow_yaml_block {
			return false, nil
		}
		if is_literal(s, true, ascii) && (!no_trailing_apos || len(s) == 0 || s[len(s) - 1] != '\'') {
			emit_lit(out, dst, s, true, DIRECT) or_return
			return true, nil
		}
		if allow_yaml_block {
			spell_basic_out(out, dst, s, true, ascii, DIRECT) or_return
			return true, nil
		}
	case .Multiline_Double:
		spell_basic_out(out, dst, s, true, ascii, DIRECT) or_return
		return true, nil
	}
	return false, nil
}

// Writes string `s` as TOML spells it by `style`, a basic string when `s` has no spelling in that one.
@(private)
put_string :: proc(t: ^Writing, s: string, style: tape.Style) -> bool {
	wrote, err := spell_styled_string_out(t.out, nil, s, style, t.ascii, true, false, true)
	_ = err
	if !wrote {
		_ = spell_basic_out(t.out, nil, s, false, t.ascii, true)
	}
	return t.out.err == nil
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
	run := 0
	for i := 0; i < len(s); {
		i += config.clean_quoted_ascii(transmute([]u8)s[i:])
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
					esc = {'\\', 'u', spell.HEX_LOWER[(u >> 12) & 15], spell.HEX_LOWER[(u >> 8) & 15], spell.HEX_LOWER[(u >> 4) & 15], spell.HEX_LOWER[u & 15], 0, 0, 0, 0}
					emit(out, dst, esc[:6], DIRECT) or_return
				} else {
					esc = {
						'\\', 'U',
						spell.HEX_LOWER[(u >> 28) & 15], spell.HEX_LOWER[(u >> 24) & 15], spell.HEX_LOWER[(u >> 20) & 15], spell.HEX_LOWER[(u >> 16) & 15],
						spell.HEX_LOWER[(u >> 12) & 15], spell.HEX_LOWER[(u >> 8) & 15], spell.HEX_LOWER[(u >> 4) & 15], spell.HEX_LOWER[u & 15],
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
		case c < 0x20 || c == 0x7F: escape, n = {'\\', 'u', '0', '0', spell.HEX_LOWER[c >> 4], spell.HEX_LOWER[c & 15]}, 6
		case ascii:                 escape, n = {'\\', 'u', 'f', 'f', 'f', 'd'}, 6
		case:                       escape, n = {spell.REPLACEMENT[0], spell.REPLACEMENT[1], spell.REPLACEMENT[2], 0, 0, 0}, 3
		}
		emit(out, dst, escape[:n], DIRECT) or_return
	}
	emit(out, dst, transmute([]u8)s[run:], DIRECT) or_return
	return emit(out, dst, transmute([]u8)string("\"\"\"" if multi else "\""), DIRECT)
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
		for rest, first := string(body), true; len(rest) > 0; first = false {
			line := strings.split_lines_iterator(&rest) or_break
			if !first {
				write.put_byte(t.out, ' ')
			}
			put_str(t, line)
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

// Notes that comments of `kinds` on the value at `at` are not written.
@(private)
skip_comment_kinds :: proc(t: ^Writing, at: tape.Node_Index, kinds: tape.Facts) {
	for f in comments_of(t, at) {
		if f.kind in kinds {
			t.skipped += {f.kind}
		}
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

// Whether a comment of body `b` has a TOML spelling: valid UTF-8 and no control character except tab and, when
// `multiline` is true, LF/CRLF line breaks (lone `\r` is always rejected).
@(private)
comment_holds :: proc(b: []u8, multiline := true) -> bool {
	high: u8 = 0
	for c, i in b {
		high |= c
		if c == '\r' && multiline && i + 1 < len(b) && b[i + 1] == '\n' || c == '\n' && multiline {
			continue
		}
		if c < 0x20 && c != '\t' || c == 0x7F {
			return false
		}
	}
	return high < 0x80 || utf8.valid_string(string(b))
}
