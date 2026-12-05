// `simd` is unused when `kernel.NO_SIMD` is true, where clean-prefix scans run 8-byte SWAR loops.
#+vet !unused-imports
package toml

import "base:runtime"
import "core:math"
import "core:simd"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Scalar spelling, key quoting, duplicate checks, and comment emission for `toml.write`.

// Refuses duplicate keys among `t.members[lo:hi]` of a non-TOML object at `at`.
@(private)
check_no_dups :: proc(t: ^Writing, at: tape.Node_Index, lo, hi: int) -> bool {
	Key_Entry :: struct {
		name:  string,
		key:   tape.Node_Index,
		owned: bool,
	}
	n := hi - lo
	inline_buf: [16]Key_Entry
	entries := inline_buf[:n] if n <= len(inline_buf) else nil
	if entries == nil {
		aerr: runtime.Allocator_Error
		if entries, aerr = make([]Key_Entry, n, t.w.allocator); aerr != nil {
			t.w.err = aerr
			return false
		}
	}
	defer {
		for e in entries {
			if e.owned {
				delete(e.name, t.w.allocator)
			}
		}
		if n > len(inline_buf) {
			delete(entries, t.w.allocator)
		}
	}
	for m, i in t.members[lo:hi] {
		k := m.key
		if k == tape.NO_NODE || t.w.nodes[k].kind > .Plain {
			return refuse(t, k if k != tape.NO_NODE else at)
		}
		s, ok := write.text_of(&t.w, k)
		if !ok {
			return false
		}
		owned := write.in_scratch(&t.w, s)
		if owned {
			cloned, aerr := strings.clone(s, t.w.allocator)
			if aerr != nil {
				t.w.err = aerr
				return false
			}
			s = cloned
		}
		entries[i] = {name = s, key = k, owned = owned}
	}
	if n <= 12 {
		for i in 0 ..< n {
			for j in i + 1 ..< n {
				if entries[i].name == entries[j].name {
					return refuse(t, entries[j].key)
				}
			}
		}
		return true
	}
	slice.sort_by(entries, proc(a, b: Key_Entry) -> bool {return a.name < b.name})
	for i in 1 ..< n {
		if entries[i].name == entries[i - 1].name {
			return refuse(t, entries[i].key)
		}
	}
	return true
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

// Writes a TOML date/time span, inserting `:00` for TOML 1.1 no-seconds times when targeting TOML 1.0.
@(private)
put_datetime :: proc(t: ^Writing, span: []u8, dk: tape.Date_Kind) {
	if !t.v11 {
		if (dk == .Local_Time && len(span) == 5) || (dk == .Local_Datetime && len(span) == 16) {
			write.put(t.out, span)
			write.put(t.out, transmute([]u8)string(":00"))
			return
		}
		if dk == .Datetime && len(span) > 16 && span[16] != ':' {
			write.put(t.out, span[:16])
			write.put(t.out, transmute([]u8)string(":00"))
			write.put(t.out, span[16:])
			return
		}
	}
	write.put(t.out, span)
}

// Matches a `.Tag` fact name against TOML datetime tag names and aliases.
@(private)
tag_date_kind :: proc "contextless" (tag: string) -> tape.Date_Kind {
	switch tag {
	case "datetime", "date-time", "offset-date-time":          return .Datetime
	case "datetime-local", "local-date-time", "local-datetime": return .Local_Datetime
	case "date-local", "local-date", "date":                   return .Local_Date
	case "time-local", "local-time", "time":                   return .Local_Time
	}
	return .None
}

// Whether `tag` is a YAML `!!timestamp` tag spelling.
@(private = "file")
is_yaml_timestamp_tag :: proc "contextless" (tag: string) -> bool {
	switch tag {
	case "!!timestamp", "!<tag:yaml.org,2002:timestamp>", "tag:yaml.org,2002:timestamp":
		return true
	}
	return false
}

// Checks explicit `.Tag` / `.Tag_Number` facts on node `at` (e.g. from materialized reflow docs, YAML `!!timestamp`,
// or CBOR tags 0 / 1004) for a valid TOML date-time tag and payload. Returns the parsed `tape.Date_Kind` and true if
// `s` should be emitted unquoted.
@(private = "file")
fact_datetime :: proc(t: ^Writing, at: tape.Node_Index, s: string) -> (dk: tape.Date_Kind, ok: bool) {
	if !t.has_fact_tags {
		return .None, false
	}
	b := transmute([]u8)s
	for f in tape.facts_of(t.w.doc, at) {
		#partial switch f.kind {
		case .Tag:
			tag := string(tape.span_bytes(t.w.doc, f.lo, f.n))
			if want := tag_date_kind(tag); want != .None {
				if datetime_starts(b, 0) {
					end, got, v := scan_datetime(b, 0, true)
					if v == 0 && end == len(b) && got == want {
						t.tag_used += 1
						return got, true
					}
				}
			} else if is_yaml_timestamp_tag(tag) {
				if datetime_starts(b, 0) {
					end, got, v := scan_datetime(b, 0, true)
					if v == 0 && end == len(b) && got != .Local_Time {
						t.tag_used += 1
						return got, true
					}
				}
			}
		case .Tag_Number:
			num, nok := tape.fact_number(t.w.doc, f)
			if !nok || (num.kind != .Uint && (num.kind != .Int || i64(num.bits) < 0)) {
				continue
			}
			want: tape.Date_Kind
			switch num.bits {
			case 0:    want = .Datetime
			case 1004: want = .Local_Date
			case:      continue
			}
			if datetime_starts(b, 0) {
				end, got, v := scan_datetime(b, 0, true)
				if v == 0 && end == len(b) && got == want {
					t.tag_num_used += 1
					return got, true
				}
			}
		}
	}
	return .None, false
}

// Emits a CBOR Tag 1 epoch number as a TOML UTC offset date-time (`YYYY-MM-DDTHH:MM:SS[.frac]Z`).
@(private = "file")
put_epoch_datetime :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	for f in tape.facts_of(t.w.doc, at) {
		if f.kind != .Tag_Number {
			continue
		}
		num, nok := tape.fact_number(t.w.doc, f)
		if !nok || (num.kind != .Uint && (num.kind != .Int || i64(num.bits) < 0)) || num.bits != 1 {
			continue
		}
		nv, vok := tape.node_number(t.w.doc, at)
		if !vok {
			return false
		}
		sec, nsec, eok := spell.epoch_to_sec_nsec(nv)
		if !eok {
			return false
		}
		buf: [32]u8 = ---
		n, fok := spell.put_rfc3339_utc_sec(buf[:], sec, nsec)
		if !fok {
			return false
		}
		t.tag_num_used += 1
		put_datetime(t, buf[:n], .Datetime)
		return true
	}
	return false
}

// Writes the scalar at `at`. False with `w.err` set when TOML has no spelling for it.
@(private)
put_scalar :: proc(t: ^Writing, at: tape.Node_Index) -> bool #no_bounds_check {
	n := t.w.nodes[at]
	#partial switch n.kind {
	case .True:
		write.put(t.out, transmute([]u8)string("true"))
	case .False:
		write.put(t.out, transmute([]u8)string("false"))
	case .Number:
		if t.toml && (n.spelling & tape.NUMBER_KIND) == u16(Number_Spelling.Plain) && !t.has_fact_tags && .Held not_in t.w.doc.flags {
			write.put(t.out, t.w.doc.src[n.lo:][:n.n])
			return t.w.err == nil
		}
		if t.has_fact_tags && put_epoch_datetime(t, at) {
			return t.w.err == nil
		}
		return put_number(t, at)
	case .Bytes:
		encoded, ok := write.bytes_base64(&t.w, at)
		if !ok {
			return false
		}
		_ = spell_basic_out(t.out, nil, encoded, false, false, true)
	case .String, .Plain:
		if t.toml && (n.spelling & SPELLING_CLEAN_QUOTED) == SPELLING_CLEAN_QUOTED && !t.has_fact_tags && .Held not_in t.w.doc.flags {
			write.put(t.out, t.w.doc.src[n.lo - 1 : n.lo + u64(n.n) + 1])
			return t.w.err == nil
		}
		if dk := tape.date_kind(t.w.doc, at); dk != .None {
			s, ok := write.text_of(&t.w, at)
			if !ok {
				return false
			}
			b := transmute([]u8)s
			if t.toml {
				put_datetime(t, b, dk)
				return t.w.err == nil
			}
			out_b := b
			norm_buf: [128]u8 = ---
			valid := false
			if datetime_starts(b, 0) {
				end, got, v := scan_datetime(b, 0, true)
				valid = v == 0 && end == len(b) && got == dk
			}
			if !valid {
				if nn, ht, ho, nok := spell.normalize_yaml_timestamp(norm_buf[:], s); nok {
					got := tape.Date_Kind.Local_Date if !ht else (.Datetime if ho else .Local_Datetime)
					if got == dk {
						out_b = norm_buf[:nn]
						valid = true
					}
				}
			}
			if valid {
				if t.has_fact_tags {
					for f in tape.facts_of(t.w.doc, at) {
						if f.kind == .Tag_Number {
							if num, nok := tape.fact_number(t.w.doc, f); nok && num.kind == .Int && i64(num.bits) == -1 {
								t.tag_num_used += 1
							}
						} else if f.kind == .Tag && is_yaml_timestamp_tag(string(tape.span_bytes(t.w.doc, f.lo, f.n))) {
							t.tag_used += 1
						}
					}
				}
				put_datetime(t, out_b, dk)
				return t.w.err == nil
			}
			t.skipped += {.Tag}
			return put_string(t, s, tape.style(t.w.doc, at) if t.styled else .None)
		}
		s, ok := write.text_of(&t.w, at)
		if !ok {
			return false
		}
		if t.has_fact_tags {
			if dk, is_dt := fact_datetime(t, at, s); is_dt {
				put_datetime(t, transmute([]u8)s, dk)
				return true
			}
		}
		return put_string(t, s, tape.style(t.w.doc, at) if t.styled else .None)
	case:
		return refuse(t, at)
	}
	return t.w.err == nil
}

// Writes the number at `at`: in the base a TOML document wrote it in, and an infinite or not-a-number float as `inf`
// and `nan`.
@(private)
put_number :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	buf: [write.NUMBER_ROOM]u8 = ---
	base := 0
	value: spell.Number
	if t.toml {
		#partial switch Number_Spelling(t.w.nodes[at].spelling & tape.NUMBER_KIND) {
		case .Plain, .Decimal:
		case .Hex:    base = 16
		case .Octal:  base = 8
		case .Binary: base = 2
		case:         value, _ = tape.node_number(t.w.doc, at)
		}
		if base != 0 {
			value, _ = tape.node_number(t.w.doc, at)
		}
	} else {
		st := tape.style(t.w.doc, at) if t.styled else .None
		base = 16 if st == .Hex else 8 if st == .Octal else 2 if st == .Binary else 0
		value, _ = tape.node_number(t.w.doc, at)
	}
	if value.kind == .Float {
		if f := transmute(f64)value.bits; math.is_nan(f) || math.is_inf(f) {
			if !t.toml && math.is_inf(f, 0) {
				if s, ok := write.number_text(&t.w, at, &buf); ok {
					// A foreign integer whose f64 overflowed to +/-Inf (e.g. >308-digit YAML integer) must be refused
					// rather than corrupted to `inf`/`-inf`; only float spellings (`1e400`) may write verbatim.
					if !strings.contains_any(s, ".eE") {
						return refuse(t, at)
					}
					put_str(t, s)
					return true
				}
			}
			put_str(t, "nan" if math.is_nan(f) else "inf" if f > 0 else "-inf")
			return true
		}
	}
	if base != 0 && (value.kind == .Uint && value.bits <= u64(max(i64)) || value.kind == .Int && i64(value.bits) >= 0) {
		put_str(t, "0x" if base == 16 else "0o" if base == 8 else "0b")
		put_str(t, strconv.write_bits(buf[:], value.bits, base, false, 64, "0123456789abcdef", {}))
		return true
	}
	s, ok := write.number_text(&t.w, at, &buf)
	if !ok || !t.toml && (!tape.is_json_number(transmute([]u8)s) || value.kind != .Int && !strings.contains_any(s, ".eE")) {
		return refuse(t, at)
	}
	put_str(t, s)
	return true
}

@(private)
refuse :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	if t.w.err == nil {
		t.w.err = write.Refused{at, .No_Spelling}
	}
	return false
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
@(private)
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
@(private)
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
@(private)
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
@(private)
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
