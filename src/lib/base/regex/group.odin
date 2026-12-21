#+private
package regex

// Group syntax at `(`: captures, look-arounds, group names, inline options, absent operators, and conditionals.

import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

@(private = "file")
expect_close :: proc(p: ^Parser, body: ^Node) -> ^Node {
	if p.err != "" {
		return nil
	}
	if at_end(p) {
		return fail(p, "end pattern with unmatched parenthesis")
	}
	p.i += 1
	return body
}

@(private = "file")
look_node :: proc(p: ^Parser, kind: Look_Kind) -> ^Node {
	body := parse_alt(p)
	if p.err != "" || body == nil { return nil }
	n := make_node(p, .Look, body)
	if n == nil { return nil }
	n.look = kind
	return expect_close(p, n)
}

@(private = "file")
capture_node :: proc(p: ^Parser, name: string) -> ^Node {
	if len(p.names) > MAX_CAPTURES { return fail(p, "too many captures") }
	n := make_node(p, .Group)
	if n == nil { return nil }
	group := len(p.names)
	stored := name
	if stored != "" {
		clone_err: mem.Allocator_Error
		if stored, clone_err = strings.clone(stored); clone_err != nil || !gate_ok() {
			return fail(p, MEMORY_ERROR)
		}
		if p.flags.ecma && p.name_set != nil {
			p.name_set[stored] = {}
			if !gate_ok() { return fail(p, MEMORY_ERROR) }
		}
	}
	if !gate_append(&p.names, stored) || !gate_append(&p.groups, n) || !gate_append(&p.open, group) {
		return fail(p, MEMORY_ERROR)
	}
	n.group = group
	body := parse_alt(p)
	pop(&p.open)
	if p.err != "" || body == nil { return nil }
	if !gate_append(&n.kids, body) { return fail(p, MEMORY_ERROR) }
	return expect_close(p, n)
}

// Parses the group at `(`, of any form. Returns nil for an inline option change.
parse_group :: proc(p: ^Parser) -> ^Node {
	p.i += 1
	if peek(p) == '*' && !p.flags.ecma {
		return parse_callout(p)
	}
	if peek(p) != '?' {
		return capture_node(p, "")
	}
	p.i += 1
	if at_end(p) {
		return fail(p, "end pattern in group")
	}
	c := peek(p)
	p.i += 1
	if p.flags.ecma && strings.index_byte(":=!<", c) < 0 {
		return fail(p, "inline flags are not supported" if strings.index_byte("imsxu-", c) >= 0 else "invalid group")
	}
	switch c {
	case ':':
		return expect_close(p, parse_alt(p))
	case '=':
		return look_node(p, .Ahead)
	case '!':
		return look_node(p, .Not_Ahead)
	case '>':
		return look_node(p, .Atomic)
	case '<', '\'':
		if c == '<' && (peek(p) == '=' || peek(p) == '!') {
			p.i += 1
			return look_node(p, .Behind if p.src[p.i - 1] == '=' else .Not_Behind)
		}
		name, ok := group_name(p, '>' if c == '<' else '\'')
		return capture_node(p, name) if ok else nil
	case '#': // skip_ignored took every closed comment
		return fail(p, "end pattern in group")
	case '(':
		return parse_cond(p)
	case '~':
		return parse_absent(p)
	case '&':
		if c = peek(p); c >= '0' && c <= '9' || c == '-' || c == '+' {
			return refuse_name(p, p.i, ')', "invalid group name <")
		}
		return parse_call(p, ')')
	case 'R':
		// Oniguruma leaves the `)` of (?R) unread, so it closes an outer group or is unmatched.
		if peek(p) == ')' {
			n := make_node(p, .Call)
			if n == nil { return nil }
			if !gate_append(&p.calls, n) { return fail(p, MEMORY_ERROR) }
			return n
		}
	case '0' ..= '9', '-', '+':
		if c != '-' && c != '+' || peek(p) >= '0' && peek(p) <= '9' {
			p.i -= 1
			return parse_call(p, ')')
		}
	}
	p.i -= 1
	return parse_options(p)
}

// Reads a group's name up to `close`. Under Oniguruma it must not be empty, start with a digit, `-`, or `+`, or start
// with a character that is not a word character, and a backslash in it is literal. Under ECMA it must be an identifier
// that no other group has, whose characters may be written as `\uXXXX` or `\u{...}`.
@(private = "file")
group_name :: proc(p: ^Parser, close: byte) -> (name: string, ok: bool) {
	message := "invalid group name <"
	name = read_name(p, close) or_return
	if p.flags.ecma {
		ok = ecma_identifier(name)
		if ok {
			if len(p.names) <= 32 {
				ok = !slice.contains(p.names[:], name)
			} else {
				if p.name_set == nil {
					if err := reserve(&p.name_set, len(p.names)); err != nil {
						fail(p, MEMORY_ERROR)
						return "", false
					}
					for existing in p.names[1:] {
						if existing != "" { p.name_set[existing] = {} }
					}
					if !gate_ok() {
						fail(p, MEMORY_ERROR)
						return "", false
					}
				}
				ok = name not_in p.name_set
			}
		}
	} else {
		first, _ := utf8.decode_rune_in_string(name)
		numbered := first >= '0' && first <= '9' || first == '-' || first == '+'
		ok = !numbered && is_word(first)
		if !numbered {
			message = "invalid char in group name <"
		}
	}
	if !ok {
		fail(p, strings.concatenate({message, name, ">"}))
		return "", false
	}
	return
}

// Reads a name up to `close`. An empty name is an error. Under ECMA its `\u` escapes are decoded.
read_name :: proc(p: ^Parser, close: byte) -> (name: string, ok: bool) {
	start := p.i
	b: strings.Builder
	defer if !ok { strings.builder_destroy(&b) }
	for !at_end(p) && peek(p) != close && (p.flags.ecma || peek(p) != ')') {
		if !p.flags.ecma || p.src[p.i] != '\\' {
			if len(b.buf) > 0 { strings.write_byte(&b, p.src[p.i]) }
			p.i += 1
		} else if peek(p, 1) != 'u' {
			fail(p, "invalid group name")
			return
		} else {
			if len(b.buf) == 0 { strings.write_string(&b, p.src[start:p.i]) }
			p.i += 2
			r := ecma_char(p, 'u') or_return
			if !utf8.valid_rune(r) {
				fail(p, "invalid group name")
				return
			}
			strings.write_rune(&b, r)
		}
		if !gate_ok() {
			fail(p, MEMORY_ERROR)
			return
		}
	}
	name = strings.to_string(b) if len(b.buf) > 0 else p.src[start:p.i]
	if peek(p) != close {
		fail(p, "invalid group name" if p.flags.ecma else strings.concatenate({"invalid group name <", name, ">"}))
		return "", false
	}
	p.i += 1
	if name == "" {
		fail(p, "group name is empty")
		return "", false
	}
	return name, true
}

// Parses past `(?~`. `(?~absent)` is the absent repeater, the same as `(?~|absent|\O*)`. `(?~|absent|exp)` is the
// absent expression, which matches exp short of where absent first matches from here. `(?~|absent)` is the stopper,
// which ends the text there for what follows, and `(?~|)` ends a stopper.
@(private = "file")
parse_absent :: proc(p: ^Parser) -> ^Node {
	if at_end(p) { return fail(p, "end pattern in group") }
	n := make_node(p, .Absent)
	if n == nil { return nil }
	if peek(p) != '|' {
		any := make_node(p, .Any)
		if any == nil { return nil }
		any.dotall = true
		rest := make_node(p, .Repeat, any)
		if rest == nil { return nil }
		rest.min, rest.max, rest.greedy = 0, -1, true
		p.head = true
		body := parse_alt(p)
		p.head = false
		if p.err != "" || body == nil { return nil }
		if !gate_append(&n.kids, body) || !gate_append(&n.kids, rest) { return fail(p, MEMORY_ERROR) }
		return expect_close(p, n)
	}
	p.i += 1
	if at_end(p) { return fail(p, "end pattern in group") }
	if peek(p) == ')' {
		p.i += 1
		return n
	}
	first, rest := parse_split(p)
	if first == nil { return nil }
	if !gate_append(&n.kids, first) || rest != nil && !gate_append(&n.kids, rest) { return fail(p, MEMORY_ERROR) }
	return expect_close(p, n)
}

// Parses `(?imsx-imsx)`, whose flags last to the group's end, or `(?imsx-imsx:...)`.
@(private = "file")
parse_options :: proc(p: ^Parser) -> ^Node {
	flags := p.flags
	neg := false
	opened := p.i
	for {
		if at_end(p) {
			return fail(p, "end pattern in group")
		}
		c := peek(p)
		p.i += 1
		switch c {
		case '-':
			neg = true
		case 'i':
			flags.fold = !neg
		case 'x':
			flags.extend = !neg
		case 's':
			flags.dotall = !neg
		case 'm':
			flags.multiline = !neg
		case ')':
			if p.i - 1 == opened {
				return fail(p, "undefined group option")
			}
			p.flags = flags
			return nil
		case ':':
			saved := p.flags
			p.flags = flags
			body := parse_alt(p)
			p.flags = saved
			if body != nil {
				body.bag = true
			}
			return expect_close(p, body)
		case:
			return fail(p, "undefined group option")
		}
	}
}

// Parses the condition at `(?(`: `(?(n)yes|no)`, `(?(-n)yes|no)`, `(?(+n)yes|no)`, `(?(<name>)yes|no)`,
// `(?('name')yes|no)`, or an expression condition `(?(cond)yes|no)`.
@(private = "file")
parse_cond :: proc(p: ^Parser) -> ^Node {
	c := peek(p)
	n: ^Node
	if c == '<' || c == '\'' {
		if n = make_node(p, .Cond); n == nil { return nil }
		p.i += 1
		if !read_ref_target(p, n, '>' if c == '<' else '\'') { return nil }
		if peek(p) != ')' { return fail(p, "end pattern in group") }
		p.i += 1
	} else if c >= '0' && c <= '9' || c == '-' || c == '+' {
		sign := c == '-' || c == '+'
		j := p.i + int(sign)
		num, digits, overflow := number(p.src, &j, int(max(i32)))
		// Fall back to expression condition when digits don't end at `)`, overflow i32, or sign is ±0.
		if digits == 0 || j >= len(p.src) || p.src[j] != ')' || overflow || sign && num == 0 {
			return parse_cond_expr(p)
		}
		group := relative_group(len(p.names) - 1, c, num)
		if group <= 0 { return fail(p, "invalid backref number/name") }
		if n = make_node(p, .Cond); n == nil { return nil }
		if !gate_append(&n.refs, group) { return fail(p, MEMORY_ERROR) }
		p.i = j + 1
	} else {
		return parse_cond_expr(p)
	}
	if at_end(p) { return fail(p, "end pattern in group") }
	add_ref(p, n)
	if peek(p) == ')' {
		// Empty-body group conditional `(?(1))`: 1 kid `[.Empty]` so unset groups fail.
		empty := make_node(p, .Empty)
		if empty == nil || !gate_append(&n.kids, empty) { return fail(p, MEMORY_ERROR) }
		p.i += 1
		return n
	}
	yes, no, ok := parse_cond_branches(p)
	if !ok || !gate_append(&n.kids, yes) || !gate_append(&n.kids, no) {
		return fail(p, MEMORY_ERROR) if ok else nil
	}
	return expect_close(p, n)
}

@(private = "file")
parse_cond_branches :: proc(p: ^Parser) -> (yes, no: ^Node, ok: bool) {
	yes, no = parse_split(p)
	if yes == nil { return nil, nil, false }
	if no == nil {
		if no = make_node(p, .Empty); no == nil { return nil, nil, false }
	}
	return yes, no, true
}

// Parses `(?(cond)yes|no)` where `cond` is an expression. Stored as `.Cond` with `len(refs) == 0`
// and `kids = [cond, yes, no]` so `cond` is evaluated once without duplicating it in the AST.
@(private = "file")
parse_cond_expr :: proc(p: ^Parser) -> ^Node {
	cond := parse_alt(p)
	if p.err != "" || cond == nil { return nil }
	if at_end(p) {
		return fail(p, "end pattern with unmatched parenthesis" if cond.kind == .Alt else "end pattern in group")
	}
	p.i += 1
	if at_end(p) { return fail(p, "end pattern in group") }
	if peek(p) == ')' { return fail(p, "invalid if-else syntax") }
	yes, no, ok := parse_cond_branches(p)
	if !ok { return nil }
	n := make_node(p, .Cond, cond, yes, no)
	return expect_close(p, n) if n != nil else nil
}

// Parses an absent or condition body and splits its first alternative from the rest (`rest` nil when none). The
// alternatives of a group, `(?(1)(?i:x|y))` or `(?(1)(?:x|y))`, belong to the group, which is the first branch.
@(private = "file")
parse_split :: proc(p: ^Parser) -> (first, rest: ^Node) {
	p.head = true
	defer p.head = false
	body := parse_alt(p)
	if p.err != "" || body == nil { return nil, nil }
	if body.kind == .Alt && !body.bag {
		if len(body.kids) == 2 { return body.kids[0], body.kids[1] }
		rest = make_node(p, .Alt, ..body.kids[1:])
		return body.kids[0] if rest != nil else nil, rest
	}
	return body, nil
}
