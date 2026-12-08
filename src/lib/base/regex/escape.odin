#+private
package regex

// Parses escapes at `\` outside a class, and the single-character escapes that classes share.

import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"

// Parses the escape at `\` outside a class.
parse_escape :: proc(p: ^Parser) -> ^Node {
	esc := p.i
	p.i += 1
	if at_end(p) {
		return fail(p, "end pattern at escape")
	}
	c := peek(p)
	p.i += 1
	if p.flags.ecma {
		return ecma_escape(p, c)
	}
	switch c {
	case 'w', 'W', 'd', 'D', 's', 'S':
		return prop_node(p, escape_prop(c))
	case 'b', 'B', 'A', 'z', 'Z', 'G':
		kinds := [?]Assert_Kind{.Word_Boundary, .Not_Word_Boundary, .Begin_Buf, .End_Buf, .Semi_End_Buf, .Search_Start}
		return assert_node(p, kinds[strings.index_byte("bBAzZG", c)])
	case 'K':
		return make_node(p, .Keep)
	case 'R':
		return make_node(p, .Linebreak)
	case 'X':
		return make_node(p, .Grapheme)
	case 'N', 'O':
		n := make_node(p, .Any)
		if n != nil { n.dotall = c == 'O' }
		return n
	case 'p', 'P':
		if peek(p) == '{' {
			it, ok := parse_property(p, c == 'P')
			return prop_node(p, it) if ok else nil
		}
	case 'k':
		if peek(p) == '<' || peek(p) == '\'' { return parse_backref_name(p) }
	case 'g':
		if peek(p) == '<' || peek(p) == '\'' {
			p.i += 1
			return parse_call(p, '>' if p.src[p.i - 1] == '<' else '\'')
		}
	case 'Q':
		cat := make_node(p, .Cat)
		if cat == nil { return nil }
		end := strings.index(p.src[p.i:], `\E`)
		lit := p.src[p.i:] if end < 0 else p.src[p.i:][:end]
		for r in lit {
			if !gate_ok() { return fail(p, MEMORY_ERROR) }
			ch := char_node(p, r)
			if ch == nil { return nil }
			append(&cat.kids, ch)
		}
		p.i += len(lit) if end < 0 else end + 2
		return cat
	case '1' ..= '9':
		p.i -= 1
		num, _ := number(p.src, &p.i, MAX_BACKREF + 1)
		if num <= 9 || num < len(p.names) {
			if num > MAX_BACKREF { return fail(p, "too big backref number") }
			n := make_node(p, .Backref)
			if n == nil { return nil }
			n.fold = p.flags.fold
			if !gate_append(&n.refs, num) { return fail(p, MEMORY_ERROR) }
			add_ref(p, n)
			return n
		}
		if c == '8' || c == '9' {
			p.i = esc + 2
			return char_node(p, rune(c))
		}
	}
	p.i = esc
	r, _, ok := parse_char_escape(p, false)
	return char_node(p, r) if ok else nil
}

// Parses the escape after `\` and its letter `c` outside a class, under ECMA.
@(private = "file")
ecma_escape :: proc(p: ^Parser, c: byte) -> ^Node {
	switch c {
	case 'b':
		return assert_node(p, .Ascii_Boundary)
	case 'B':
		return assert_node(p, .Not_Ascii_Boundary)
	case 'd', 'D', 'w', 'W', 's', 'S':
		set, negated := escape_set(c)
		return class_node(p, set, negated)
	case 'p', 'P':
		it, ok := parse_property(p, c == 'P')
		return prop_node(p, it) if ok else nil
	case 'k', '1' ..= '9':
		// `resolve_refs` checks at the end that the reference names a group, before or after it.
		n := make_node(p, .Backref)
		if n == nil { return nil }
		if c != 'k' {
			p.i -= 1
			num, _ := number(p.src, &p.i, MAX_CAPTURES + 1)
			if !gate_append(&n.refs, num) { return fail(p, MEMORY_ERROR) }
		} else if peek(p) != '<' {
			return fail(p, "invalid named reference")
		} else {
			p.i += 1
			ok: bool
			if n.name, ok = read_name(p, '>'); !ok { return nil }
			if !ecma_identifier(n.name) { return fail(p, "invalid named reference") }
		}
		if !gate_append(&p.refs, n) { return fail(p, MEMORY_ERROR) }
		return n
	}
	r, ok := ecma_char(p, c)
	return char_node(p, r) if ok else nil
}

// Returns the character of an ECMA escape after `\` and its letter `c`: \t \n \v \f \r \0 \cX \xHH, \uHHHH or a pair
// of them for a surrogate pair, \u{H...}, `/`, or an escaped syntax character. A lone surrogate is returned as a
// character that no text holds.
@(require_results)
ecma_char :: proc(p: ^Parser, c: byte) -> (r: rune, ok: bool) {
	if k := strings.index_byte("tnvfr", c); k >= 0 {
		controls := "\t\n\v\f\r"
		return rune(controls[k]), true
	}
	switch c {
	case '0':
		if spell.HEX_NIBBLE[peek(p)] >= 10 {
			return 0, true
		}
	case 'c':
		if x := peek(p) | 0x20; x >= 'a' && x <= 'z' {
			p.i += 1
			return rune(x - 0x60), true
		}
	case 'x':
		if v, n := number(p.src, &p.i, 0xFF, 16, 2); n == 2 {
			return rune(v), true
		}
	case 'u':
		if peek(p) == '{' {
			p.i += 1
			v, n := number(p.src, &p.i, utf8.MAX_RUNE + 1, 16)
			if n > 0 && v <= utf8.MAX_RUNE && peek(p) == '}' {
				p.i += 1
				return rune(v), true
			}
		} else if v, n := number(p.src, &p.i, 0xFFFF, 16, 4); n == 4 {
			if spell.high_surrogate(u32(v)) && peek(p) == '\\' && peek(p, 1) == 'u' {
				j := p.i + 2
				if low, m := number(p.src, &j, 0xFFFF, 16, 4); m == 4 && spell.low_surrogate(u32(low)) {
					p.i = j
					v = int(spell.surrogate_pair(u32(v), u32(low)))
				}
			}
			return rune(v), true
		}
	case:
		if escaped_punctuation(c, true) {
			return rune(c), true
		}
		_, w := utf8.decode_rune_in_string(p.src[p.i - 1:])
		buf: [24]byte = ---
		n := spell.put_i64(raw_data(buf[:]), i64(p.i - 2))
		fail(p, strings.concatenate({"invalid escape \\", p.src[p.i - 1:][:w], " at offset ", string(buf[:n])}))
		return
	}
	fail(p, "invalid escape")
	return
}

// Parses a single character or escape (`\t \n \r \f \a \e`, `\xHH`, `\x{H...}`, `\ooo`, `\o{o...}`, `\cX`, or the
// character itself). `\x` and octal produce raw bytes; a lead byte of a UTF-8 sequence is completed by the following
// byte escapes. A lone non-UTF-8 byte returns `lone = true` (its byte value in a class, or `utf8.MAX_RUNE + 1` outside).
@(require_results)
parse_char_escape :: proc(p: ^Parser, in_class: bool) -> (r: rune, lone: bool, ok: bool) {
	b, is_byte, b_ok := escape_unit(p, in_class)
	if !b_ok || !is_byte || b < 0x80 {
		return b, false, b_ok
	}
	if b < 0xC0 && !in_class {
		fail(p, "invalid code point value")
		return 0, false, false
	}
	if b < 0xC0 || b > 0xF7 {
		return b if in_class else utf8.MAX_RUNE + 1, true, true
	}
	need := 1 if b < 0xE0 else 2 if b < 0xF0 else 3
	buf: [4]byte
	buf[0] = byte(b)
	for k in 1 ..= need {
		if peek(p) != '\\' {
			fail(p, "too short multibyte code string")
			return 0, false, false
		}
		next, next_byte, next_ok := escape_unit(p, in_class)
		if !next_ok {
			return 0, false, false
		}
		if !next_byte || next < 0x80 || next > 0xBF {
			fail(p, "invalid code point value" if next_byte else "too short multibyte code string")
			return 0, false, false
		}
		buf[k] = byte(next)
	}
	w: int
	if r, w = utf8.decode_rune(buf[:need + 1]); w != need + 1 {
		if b > 0xF4 && !in_class {
			fail(p, "invalid code point value")
			return 0, false, false
		}
		return utf8.MAX_RUNE + 1, false, true
	}
	return r, false, true
}

// Reads one escape at `\`, or one character. Returns its value, and whether it is a raw byte.
@(private = "file", require_results)
escape_unit :: proc(p: ^Parser, in_class: bool) -> (r: rune, is_byte: bool, ok: bool) {
	if peek(p) != '\\' {
		return next_rune(p), false, true
	}
	p.i += 1
	if at_end(p) {
		fail(p, "end pattern at escape")
		return 0, false, false
	}
	c := peek(p)
	p.i += 1
	if k := strings.index_byte("tnrfae", c); k >= 0 {
		values := "\t\n\r\f\a\x1b"
		return rune(values[k]), false, true
	}
	switch c {
	case 'x':
		if peek(p) == '{' && spell.HEX_NIBBLE[peek(p, 1)] < 16 {
			p.i += 1
			start := p.i
			v, n := number(p.src, &p.i, max(int), 16)
			if n > 8 {
				fail(p, "too long wide-char value")
				return 0, false, false
			}
			if v > int(max(i32)) || size_of(int) < 8 && n == 8 && p.src[start] >= '8' {
				fail(p, "too big wide-char value")
				return 0, false, false
			}
			if peek(p) != '}' {
				fail(p, "invalid code point value")
				return 0, false, false
			}
			p.i += 1
			return rune(v), false, true
		}
		if at_end(p) || peek(p) == '{' {
			break
		}
		v, _ := number(p.src, &p.i, 0xFF, 16, 2)
		return rune(v), true, true
	case 'o':
		if peek(p) == '{' && spell.HEX_NIBBLE[peek(p, 1)] < 8 {
			p.i += 1
			start := p.i
			v, n := number(p.src, &p.i, max(int), 8)
			if n > 11 || v > int(max(i32)) || size_of(int) < 8 && n == 11 && p.src[start] >= '2' {
				fail(p, "too big number")
				return 0, false, false
			}
			if peek(p) != '}' {
				fail(p, "invalid code point value")
				return 0, false, false
			}
			p.i += 1
			return rune(v), false, true
		}
	case '0' ..= '7':
		p.i -= 1
		v, _ := number(p.src, &p.i, 0x1FF, 8, 3)
		if in_class && v > 0xFF {
			fail(p, "too big number")
			return 0, false, false
		}
		return rune(v & 0xFF), true, true
	case 'c':
		// Unwrap chained `\c` prefixes and single-character escapes iteratively (no recursion).
		depth, escaped, x := 1, false, rune(0)
		for {
			if at_end(p) {
				fail(p, "end pattern at control")
				return 0, false, false
			}
			if peek(p) != '\\' {
				x = next_rune(p)
				break
			}
			p.i += 1
			if at_end(p) {
				fail(p, "end pattern at escape")
				return 0, false, false
			}
			if peek(p) == 'c' {
				p.i += 1
				depth += 1
				continue
			}
			escaped = true
			if k := strings.index_byte("tnrfaeb", peek(p)); k >= 0 {
				values := "\t\n\r\f\a\x1b\b"
				p.i += 1
				x = rune(values[k])
			} else {
				x = next_rune(p)
			}
			break
		}
		return 0x7F if x == '?' && depth == 1 && !escaped else rune(x & 0x9F), false, true
	}
	p.i -= 1
	return next_rune(p), false, true
}

// Builds a class node of one property item. \w and \W (TABLE_WORD) keep their negation in the item, as Oniguruma's word
// type. For any other item (\d \s \p{...}) the class itself is negated as a whole, which shows at a lone continuation
// byte.
@(private = "file")
prop_node :: proc(p: ^Parser, it: Prop_Item) -> ^Node {
	n := class_node(p, nil, false)
	if n == nil { return nil }
	item := it
	if it.table != TABLE_WORD { item.neg, n.class.negated = false, it.neg }
	if !gate_append(&n.class.props, item) { return fail(p, MEMORY_ERROR) }
	return n
}
