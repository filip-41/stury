#+private
package regex

// Callouts, `(*NAME[tag]{args})`, parsed as Oniguruma parses them, their tags resolved once the whole pattern is
// read, and run by the matcher.

import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// A callout Oniguruma's builtins keep data for, with its arguments as they read them.
Callout :: struct {
	kind:  Assert_Kind, // 1 B
	cmp:   u8,          // 1 B: 1 less, 2 equal, 4 greater, 0 for none
	// COUNT/TOTAL_COUNT/MAX: '>', 'X', '<'; 0 for any other single rune (deferred runtime error).
	type:  byte,        // 1 B
	refs:  u8,          // 1 B: bit k set => sides[k] is a callout slot index in `counts`
	code:  i32,         // 4 B: ERROR's code
	sides: [2]i64,      // 16 B: literal value, or target slot index if bit set in `refs`
}
#assert(size_of(Callout) == 24)

Tag_Ref :: struct {
	callout: i32,
	side:    i32,
	tag:     string,
}

@(private = "file")
MAX_CALLOUT_ARG_BYTES :: 128

// A callout of name at `*`, `(*NAME[tag]{args})`, as Oniguruma parses one: up to 4 arguments split at each
// `,` not escaped by `\` (with `\,`, `\}`, `\\` unescaped for single-character type args), empty arguments
// dropped, fixed-kind arguments checked here and the rest when the callout is reached.
parse_callout :: proc(p: ^Parser) -> ^Node {
	p.i += 1
	if at_end(p) { return fail(p, "invalid callout pattern") }
	start := p.i
	for !at_end(p) && peek(p) != ')' && peek(p) != '[' && peek(p) != '{' { p.i += 1 }
	name := p.src[start:p.i]
	if at_end(p) { return fail(p, "end pattern in group") }
	if !callout_name(name) { return fail(p, "invalid callout name") }
	tag := ""
	if peek(p) == '[' {
		p.i += 1
		start = p.i
		for !at_end(p) && peek(p) != ']' { p.i += 1 }
		tag = p.src[start:p.i]
		if at_end(p) || !callout_name(tag) { return fail(p, "invalid callout tag name") }
		p.i += 1
	}
	args, nargs := [4]string{}, 0
	if peek(p) == '{' {
		p.i += 1
		start = p.i
		from := p.i
		for !at_end(p) {
			ch := peek(p)
			if ch == ',' || ch == '}' {
				if p.i > from {
					if nargs >= 4 { return fail(p, "invalid callout pattern") }
					args[nargs] = p.src[from:p.i]
					nargs += 1
				}
				if ch == '}' { break }
				if nargs >= 4 { return fail(p, "invalid callout pattern") }
				from = p.i + 1
			} else if ch == '\\' {
				p.i += 1
			}
			p.i = min(p.i + 1, len(p.src))
		}
		if at_end(p) { return fail(p, "invalid callout pattern" if p.i > start else "end pattern in group") }
		p.i += 1
		// Oniguruma looks the name up before it reads the `)`, and finds none when it is missing.
		if peek(p) != ')' { return fail(p, "undefined callout name") }
	}
	if at_end(p) { return fail(p, "end pattern in group") }
	if peek(p) != ')' { return fail(p, "invalid callout pattern") }
	p.i += 1
	slot := i32(len(p.callouts))
	c := Callout{code = -3, type = '>'} // ERROR's default is ONIG_ABORT
	switch name {
	case "FAIL":        c.kind = .Fail
	case "MISMATCH":    c.kind = .Mismatch
	case "SKIP":        c.kind = .Skip
	case "ERROR":       c.kind = .Error
	case "COUNT":       c.kind = .Count
	case "TOTAL_COUNT": c.kind = .Total_Count
	case "MAX":         c.kind = .Max
	case "CMP":         c.kind = .Cmp
	case:               return fail(p, "undefined callout name")
	}
	for a in args[:nargs] {
		if len(a) > MAX_CALLOUT_ARG_BYTES { return fail(p, "invalid callout arg") }
	}
	#partial switch c.kind {
	case .Fail, .Mismatch, .Skip:
		if nargs > 0 { return fail(p, "invalid callout arg") }
	case .Error:
		if nargs > 1 { return fail(p, "invalid callout arg") }
		if nargs == 1 {
			code, ok := callout_number(args[0])
			if !ok { return fail(p, "invalid callout arg") }
			c.code = i32(code) // Oniguruma's builtin takes it as an int
		}
	case .Count, .Total_Count, .Max:
		at := int(c.kind == .Max) // the argument that gives the type, after MAX's most
		if at > 0 {
			if nargs > 0 && !callout_operand(p, args[0], &c.sides[0], slot, 0) { return nil }
			c.type = 'X' // MAX gives back what a failed path counted, where COUNT keeps it
		}
		if nargs < at || nargs > at + 1 { return fail(p, "invalid callout arg") }
		if nargs == at + 1 {
			t := args[at]
			if t == `\,` || t == `\}` || t == `\\` { t = t[1:] }
			if utf8.rune_count(t) != 1 { return fail(p, "invalid callout arg") }
			c.type = t[0] if len(t) == 1 else 0
		}
	case .Cmp:
		if nargs > 0 && !callout_operand(p, args[0], &c.sides[0], slot, 0) || nargs > 2 && !callout_operand(p, args[2], &c.sides[1], slot, 1) {
			return nil
		}
		if nargs != 3 { return fail(p, "invalid callout arg") }
		k, _ := slice.linear_search([]string{"<", "==", "<=", ">", "!=", ">="}, args[1])
		c.cmp = u8(k + 1)
	}
	if tag != "" && tag in p.tags {
		return fail(p, strings.concatenate({"multiplex defined name <", tag, ">"}))
	}
	n := assert_node(p, c.kind)
	if n == nil { return nil }
	owner := i32(-1)
	if c.kind >= .Error {
		if !gate_append(&p.callouts, c) { return fail(p, MEMORY_ERROR) }
		n.group = int(slot)
		if c.kind == .Count || c.kind == .Total_Count || c.kind == .Max {
			owner = slot
		}
	}
	if tag != "" {
		p.tags[tag] = owner
		if !gate_ok() { return fail(p, MEMORY_ERROR) }
	}
	return n
}

// A MAX's or CMP's side `a`: a number, or else a tag, resolved once every tag is known (`resolve_tags`).
@(private = "file")
callout_operand :: proc(p: ^Parser, a: string, dst: ^i64, slot, side: i32) -> bool {
	ok: bool
	if dst^, ok = callout_number(a); ok {
		return true
	}
	if !callout_name(a) {
		fail(p, "invalid callout tag name")
		return false
	}
	if !gate_append(&p.tag_refs, Tag_Ref{slot, side, a}) {
		fail(p, MEMORY_ERROR)
		return false
	}
	return true
}

// Oniguruma's parse_long: an optional sign and decimal digits, none read as 0, of a size a long holds.
@(private = "file")
callout_number :: proc "contextless" (s: string) -> (i64, bool) {
	if s == "" {
		return 0, false
	}
	digits := s[1:] if s[0] == '-' || s[0] == '+' else s
	n := i64(0)
	for c in transmute([]byte)digits {
		if c < '0' || c > '9' || n > (max(i64) - i64(c - '0')) / 10 {
			return 0, false
		}
		n = 10 * n + i64(c - '0')
	}
	return -n if s[0] == '-' else n, true
}

// Oniguruma's callout names and tags: an ASCII letter or `_`, then letters, digits and `_`.
@(private = "file")
callout_name :: proc "contextless" (s: string) -> bool {
	for c, i in transmute([]byte)s {
		if !is_ascii_word(c) || (i == 0 && c >= '0' && c <= '9') {
			return false
		}
	}
	return s != ""
}

// Each tag a MAX or CMP reads, which a callout anywhere in the pattern must have.
resolve_tags :: proc(p: ^Parser) {
	for tr in p.tag_refs {
		owner, found := p.tags[tr.tag]
		if !found {
			fail(p, "invalid callout tag name")
			return
		}
		if owner >= 0 {
			c := &p.callouts[tr.callout]
			c.sides[tr.side] = i64(owner)
			c.refs |= 1 << u8(tr.side)
		}
	}
}

// The callout of data `i` run as the match passes it, as Oniguruma's builtin is: false to fail here, `end` when it
// ends the match at this start, or the search with its error in m.err.
callout :: proc(m: ^Matcher, i: int) -> (ok: bool, end: bool) {
	c := &m.re.callouts[i]
	count := &m.counts[i]
	#partial switch c.kind {
	case .Error:
		if c.code != -1 { // ONIG_MISMATCH
			m.err = {.Callout, error_message(int(c.code))}
		}
		return false, true
	case .Count, .Total_Count, .Max:
		if c.type != '>' && c.type != 'X' && c.type != '<' {
			m.err = {.Callout, "invalid callout arg"}
			return false, true
		}
		if c.type != '<' {
			if c.kind == .Max && count^ >= operand(m, c, 0) {
				return false, false
			}
			count^ += 1
		}
		if c.type != '>' {
			if !push(m, {kind = .Retract, a = i}, false) {
				return false, true
			}
		}
		return true, false
	case .Cmp:
		if c.cmp == 0 {
			m.err = {.Callout, "invalid callout arg"}
			return false, true
		}
		x, y := operand(m, c, 0), operand(m, c, 1)
		return c.cmp & (1 if x < y else 2 if x == y else 4) != 0, false
	}
	return true, false
}

// The callout of data `i` as the match backs past it: '<' counts up to its most, 'X' takes back its count.
retract :: proc "contextless" (m: ^Matcher, i: int) {
	c := &m.re.callouts[i]
	switch {
	case c.type == 'X':
		m.counts[i] -= 1
	case c.kind != .Max || m.counts[i] < operand(m, c, 0):
		m.counts[i] += 1
	}
}

@(private = "file")
operand :: #force_inline proc "contextless" (m: ^Matcher, c: ^Callout, k: u8) -> i64 {
	val := c.sides[k]
	return m.counts[val] if c.refs & (1 << k) != 0 else val
}

// Oniguruma's message for its error `code`, as onig_error_code_to_str gives it with no details: a code whose
// message names a detail is taken as one (*ERROR) may not give.
@(private = "file")
error_message :: proc(code: int) -> string {
	if code >= 0 {
		return "invalid callout body"
	}
	messages := ERROR_MESSAGES
	for each in strings.split_iterator(&messages, "\x00") {
		at := strings.index_byte(each, ' ')
		if at > 0 {
			if n, ok := callout_number(each[:at]); ok && n == i64(code) {
				return each[at + 1:]
			}
		}
	}
	return "undefined error code"
}
