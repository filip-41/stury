package css

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Recursive-descent parser for the static subset of Selectors Level 4 (`compile`), lowering selector text into the
// flat-run IR defined in `ir.odin`. Lexical primitives live in `lex.odin` and `An+B` parsing in `nth.odin`.

// Small stack-backed staging buffer for nested parser runs; spills to `heap` only past `N` live entries.
@(private = "file")
Scratch :: struct($T: typeid, $N: int) {
	buf:   [N]T,
	count: int,
	heap:  [dynamic]T,
}

@(private = "file")
scratch_len :: #force_inline proc "contextless" (s: ^Scratch($T, $N)) -> int {
	return len(s.heap) if cap(s.heap) > 0 else s.count
}

@(private = "file")
scratch_slice :: #force_inline proc "contextless" (s: ^Scratch($T, $N), base: int) -> []T {
	return s.heap[base:] if cap(s.heap) > 0 else s.buf[base:s.count]
}

@(private = "file")
scratch_shrink :: #force_inline proc "contextless" (s: ^Scratch($T, $N), base: int) {
	if cap(s.heap) > 0 {
		shrink_to(&s.heap, base)
	} else {
		s.count = base
	}
}

@(private = "file")
scratch_push :: proc(p: ^Parser, s: ^Scratch($T, $N), item: T) -> bool {
	if cap(s.heap) == 0 {
		if s.count < N {
			s.buf[s.count] = item
			s.count += 1
			return true
		}
		if err := non_zero_reserve(&s.heap, N * 2); err != nil {
			return no_memory(p)
		}
		_, _ = append(&s.heap, ..s.buf[:N])
	}
	if _, err := append(&s.heap, item); err != nil {
		return no_memory(p)
	}
	return true
}

@(private)
Parser :: struct {
	src:            string,
	at:             int,
	sel:            ^Selector,
	depth:          int,
	compound_depth: int, // compounds already committed by enclosing complex selectors
	in_has:         bool,
	fault:          tape.Fault,
	no_memory:      bool, // an append the allocator refused
	scratch_cx:     Scratch(Complex, 16),
	scratch_cp:     Scratch(Compound, 32),
	scratch_tests:  Scratch(Test, 32),
}

// Compiles the selector list `text` into a `Selector` in `allocator`. A text that is no selector list is a `Fault` under
// `RULES` at the byte that breaks it: `.Truncated` at the end of a text that stops inside a selector, else `.Bad_Char`
// with the detail, which for a pseudo-class, a pseudo-element or a namespace prefix out of scope is at its first byte,
// and for a nesting past `MAX_NESTING` or cumulative compounds past `MAX_COMPOUNDS` at the byte that opens it.
@(require_results)
compile :: proc(text: string, allocator := context.allocator) -> (sel: Selector, err: tape.Error) {
	sel = {
		complexes = make([dynamic]Complex, allocator),
		compounds = make([dynamic]Compound, allocator),
		tests     = make([dynamic]Test, allocator),
		text      = make([dynamic]u8, allocator),
	}
	if len(text) > 0 {
		if rerr := non_zero_reserve(&sel.text, min(len(text), 64)); rerr != nil {
			return {}, rerr
		}
	}
	p := Parser {
		src = text,
		sel = &sel,
	}
	p.scratch_cx.heap.allocator = allocator
	p.scratch_cp.heap.allocator = allocator
	p.scratch_tests.heap.allocator = allocator
	defer {
		delete(p.scratch_cx.heap)
		delete(p.scratch_cp.heap)
		delete(p.scratch_tests.heap)
	}
	list, _, ok := parse_list(&p, false)
	if ok && p.at < len(p.src) {
		ok = refuse(&p, p.at, .Syntax)
	}
	if !ok {
		destroy(&sel)
		if p.no_memory {
			return {}, runtime.Allocator_Error.Out_Of_Memory
		}
		return {}, p.fault
	}
	sel.list = list
	return sel, nil
}

// Records a fault at byte `at`, `.Truncated` when it is the end of the text, and returns false.
@(private)
refuse :: proc "contextless" (p: ^Parser, at: int, detail: Detail) -> bool {
	if at >= len(p.src) {
		p.fault = {at = u64(at), rules = &RULES, kind = .Truncated}
	} else {
		p.fault = {at = u64(at), rules = &RULES, kind = .Bad_Char, detail = u8(detail)}
	}
	return false
}

@(private)
no_memory :: proc "contextless" (p: ^Parser) -> bool {
	p.no_memory = true
	return false
}

// Skips white space and returns whether there was any.
@(private)
skip_spaces :: proc "contextless" (p: ^Parser) -> bool {
	from := p.at
	for p.at < len(p.src) && kernel.is_markup_ws(p.src[p.at]) {
		p.at += 1
	}
	return p.at > from
}

@(private)
peek :: #force_inline proc "contextless" (p: ^Parser, k := 0) -> u8 {
	return p.src[p.at + k] if p.at + k < len(p.src) else 0
}

// A list of complex selectors separated by commas, up to the end of the text or a `)`, appended to `complexes` as one
// run once every one is read, so the runs a nested list appends stand apart from it. Returns the maximum cumulative
// compound depth of any complex selector in the list.
@(private = "file")
parse_list :: proc(p: ^Parser, relative: bool) -> (list: Run, max_depth: int, ok: bool) {
	if p.depth >= MAX_NESTING {
		return {}, 0, refuse(p, p.at, .Nesting)
	}
	p.depth += 1
	defer p.depth -= 1
	base := scratch_len(&p.scratch_cx)
	defer scratch_shrink(&p.scratch_cx, base)
	for {
		c, cd := parse_complex(p, relative) or_return
		scratch_push(p, &p.scratch_cx, c) or_return
		if cd > max_depth {
			max_depth = cd
		}
		skip_spaces(p)
		if peek(p) != ',' {
			break
		}
		p.at += 1
	}
	list = put_run(p, &p.sel.complexes, scratch_slice(&p.scratch_cx, base)) or_return
	return list, max_depth, true
}

// Appends `items` to `into` and returns their run.
@(private = "file")
put_run :: proc(p: ^Parser, into: ^[dynamic]$T, items: []T) -> (Run, bool) {
	lo := len(into)
	if u64(lo) > u64(max(u32)) || u64(len(items)) > u64(max(u32)) - u64(lo) {
		return {}, no_memory(p)
	}
	if _, err := append(into, ..items); err != nil {
		return {}, no_memory(p)
	}
	return {u32(lo), u32(len(items))}, true
}

@(private = "file")
name_word :: proc "contextless" (name: []u8) -> (word: u64) {
	for c, i in name[:min(len(name), 8)] {
		word |= u64(c) << (8 * uint(i))
	}
	return
}

@(private = "file")
parse_complex :: proc(p: ^Parser, relative: bool) -> (c: Complex, depth: int, ok: bool) {
	base := scratch_len(&p.scratch_cp)
	defer scratch_shrink(&p.scratch_cp, base)
	saved := p.compound_depth
	defer p.compound_depth = saved
	skip_spaces(p)
	comb := Combinator.Descendant
	if relative {
		comb = parse_combinator(p)
	}
	count := 0
	sub_max := 0
	for {
		count += 1
		if saved + count + sub_max > MAX_COMPOUNDS {
			return {}, 0, refuse(p, p.at, .Nesting)
		}
		p.compound_depth = saved + count
		comp, comp_sub := parse_compound(p, comb) or_return
		if comp_sub > sub_max {
			sub_max = comp_sub
			if saved + count + sub_max > MAX_COMPOUNDS {
				return {}, 0, refuse(p, p.at, .Nesting)
			}
		}
		scratch_push(p, &p.scratch_cp, comp) or_return
		spaced := skip_spaces(p)
		switch peek(p) {
		case 0, ',', ')':
			c.compounds = put_run(p, &p.sel.compounds, scratch_slice(&p.scratch_cp, base)) or_return
			c.relative = relative
			return c, count + sub_max, true
		case '>', '+', '~':
			comb = parse_combinator(p)
		case:
			if !spaced {
				return {}, 0, refuse(p, p.at, .Syntax)
			}
			comb = .Descendant
		}
	}
}

// The combinator at the reader, and the white space after it, `Descendant` when there is none.
@(private = "file")
parse_combinator :: proc "contextless" (p: ^Parser) -> Combinator {
	comb := Combinator.Descendant
	switch peek(p) {
	case '>':
		comb = .Child
	case '+':
		comb = .Next
	case '~':
		comb = .Subsequent
	case:
		return comb
	}
	p.at += 1
	skip_spaces(p)
	return comb
}

@(private = "file")
parse_compound :: proc(p: ^Parser, comb: Combinator) -> (c: Compound, sub_depth: int, ok: bool) {
	base := scratch_len(&p.scratch_tests)
	defer scratch_shrink(&p.scratch_tests, base)
	start := p.at
	c.combinator = comb
	if peek(p) == '*' || (peek(p) == '|' && peek(p, 1) != '=') || ident_starts(p) {
		universal := peek(p) == '*'
		name: Run
		if universal {
			p.at += 1
		} else if peek(p) != '|' {
			name = parse_name(p) or_return
		}
		if peek(p) == '|' && peek(p, 1) != '=' {
			return {}, 0, refuse(p, start, .Namespace)
		}
		if !universal {
			t := Test{kind = .Type}
			t.payload.named = {name, name_word(p.sel.text[name.lo:][:name.n])}
			scratch_push(p, &p.scratch_tests, t) or_return
		}
	}
	for {
		t: Test
		switch peek(p) {
		case '#':
			p.at += 1
			if !ident_starts(p) {
				return {}, 0, refuse(p, p.at, .Syntax)
			}
			t = {kind = .Attribute, op = .Equals}
			t.payload.match.name = put_run(p, &p.sel.text, transmute([]u8)string("id")) or_return
			t.payload.match.value = parse_name(p) or_return
		case '.':
			p.at += 1
			if !ident_starts(p) {
				return {}, 0, refuse(p, p.at, .Syntax)
			}
			t = {kind = .Attribute, op = .Includes}
			t.payload.match.name = put_run(p, &p.sel.text, transmute([]u8)string("class")) or_return
			t.payload.match.value = parse_name(p) or_return
		case '[':
			t = parse_attribute(p) or_return
		case ':':
			td: int
			t, td = parse_pseudo(p) or_return
			if td > sub_depth {
				sub_depth = td
			}
		case:
			if p.at == start {
				return {}, 0, refuse(p, p.at, .Syntax)
			}
			c.tests = put_run(p, &p.sel.tests, scratch_slice(&p.scratch_tests, base)) or_return
			return c, sub_depth, true
		}
		scratch_push(p, &p.scratch_tests, t) or_return
	}
}

// `[name]`, or `[name op value flag]` with the value an identifier or a string and the flag `i` or `s`.
@(private = "file")
parse_attribute :: proc(p: ^Parser) -> (t: Test, ok: bool) {
	p.at += 1
	skip_spaces(p)
	name_start := p.at
	t.kind = .Attribute
	if (peek(p) == '|' && peek(p, 1) != '=') || (peek(p) == '*' && peek(p, 1) == '|') {
		return {}, refuse(p, name_start, .Namespace)
	}
	if !ident_starts(p) {
		return {}, refuse(p, name_start, .Syntax)
	}
	t.payload.match.name = parse_name(p) or_return
	if peek(p) == '|' && peek(p, 1) != '=' {
		return {}, refuse(p, name_start, .Namespace)
	}
	skip_spaces(p)
	switch peek(p) {
	case ']':
		p.at += 1
		return t, true
	case '=':
		t.op = .Equals
		p.at += 1
	case '~', '|', '^', '$', '*':
		if peek(p, 1) != '=' {
			return {}, refuse(p, p.at + 1, .Syntax)
		}
		switch peek(p) {
		case '~':
			t.op = .Includes
		case '|':
			t.op = .Dash
		case '^':
			t.op = .Prefix
		case '$':
			t.op = .Suffix
		case '*':
			t.op = .Substring
		}
		p.at += 2
	case:
		return {}, refuse(p, p.at, .Syntax)
	}
	skip_spaces(p)
	switch {
	case peek(p) == '"' || peek(p) == '\'':
		t.payload.match.value = parse_string(p) or_return
	case ident_starts(p):
		t.payload.match.value = parse_name(p) or_return
	case:
		return {}, refuse(p, p.at, .Syntax)
	}
	skip_spaces(p)
	if c := peek(p) | 0x20; (c == 'i' || c == 's') && !name_continues_at(p, 1) {
		if c == 'i' {
			t.flags += {.Fold}
		}
		p.at += 1
		skip_spaces(p)
	}
	if peek(p) != ']' {
		return {}, refuse(p, p.at, .Syntax)
	}
	p.at += 1
	return t, true
}

// A pseudo-class: a structural one, or `:is`, `:where`, `:not`, `:has` and the `:nth-*` functions with their argument.
// `:only-child` and `:only-of-type` are two tests, the first of which goes into `p.scratch_tests` here.
@(private = "file")
parse_pseudo :: proc(p: ^Parser) -> (t: Test, sub_depth: int, ok: bool) {
	start := p.at
	p.at += 1
	if peek(p) == ':' {
		return {}, 0, refuse(p, start, .Pseudo_Element)
	}
	if !ident_starts(p) {
		return {}, 0, refuse(p, p.at, .Syntax)
	}
	name_at := p.at
	for p.at < len(p.src) && is_name_byte(p.src[p.at]) {
		p.at += 1
	}
	name: string
	name_buf: [32]u8
	if escape_at(p, 0) {
		n := copy(name_buf[:], p.src[name_at:p.at])
		overflow := p.at - name_at > len(name_buf)
		for name_continues(p) {
			if p.src[p.at] == '\\' {
				b, k := scan_escape(p)
				if n + k <= len(name_buf) {
					copy(name_buf[n:], b[:k])
					n += k
				} else {
					overflow = true
				}
			} else {
				if n < len(name_buf) {
					name_buf[n] = p.src[p.at]
					n += 1
				} else {
					overflow = true
				}
				p.at += 1
			}
		}
		name = "" if overflow else string(name_buf[:n])
	} else {
		name = p.src[name_at:p.at]
	}
	if peek(p) != '(' {
		switch {
		case fold_equal(name, "root"):
			return {kind = .Root}, 0, true
		case fold_equal(name, "empty"):
			return {kind = .Empty}, 0, true
		case fold_equal(name, "first-child"):
			t = {kind = .Nth}
			t.payload.nth = {0, 1}
			return t, 0, true
		case fold_equal(name, "last-child"):
			t = {kind = .Nth, flags = {.Last}}
			t.payload.nth = {0, 1}
			return t, 0, true
		case fold_equal(name, "first-of-type"):
			t = {kind = .Nth, flags = {.Of_Type}}
			t.payload.nth = {0, 1}
			return t, 0, true
		case fold_equal(name, "last-of-type"):
			t = {kind = .Nth, flags = {.Last, .Of_Type}}
			t.payload.nth = {0, 1}
			return t, 0, true
		case fold_equal(name, "only-child"), fold_equal(name, "only-of-type"):
			flags := Test_Flags{.Of_Type} if len(name) > len("only-child") else {}
			first := Test{kind = .Nth, flags = flags}
			first.payload.nth = {0, 1}
			scratch_push(p, &p.scratch_tests, first) or_return
			t = {kind = .Nth, flags = flags + {.Last}}
			t.payload.nth = {0, 1}
			return t, 0, true
		case fold_equal(name, "before"), fold_equal(name, "after"), fold_equal(name, "first-line"), fold_equal(name, "first-letter"):
			return {}, 0, refuse(p, start, .Pseudo_Element)
		}
		return {}, 0, refuse(p, start, .Pseudo_Class)
	}
	p.at += 1
	skip_spaces(p)
	switch {
	case fold_equal(name, "is"), fold_equal(name, "where"):
		list, ld := parse_list(p, false) or_return
		t, sub_depth = {kind = .Is, list = list}, ld
	case fold_equal(name, "not"):
		list, ld := parse_list(p, false) or_return
		t, sub_depth = {kind = .Not, list = list}, ld
	case fold_equal(name, "has"):
		if p.in_has {
			return {}, 0, refuse(p, start, .Syntax)
		}
		p.in_has = true
		defer p.in_has = false
		list, ld := parse_list(p, true) or_return
		t, sub_depth = {kind = .Has, list = list}, ld
	case fold_equal(name, "nth-child"), fold_equal(name, "nth-last-child"), fold_equal(name, "nth-of-type"), fold_equal(name, "nth-last-of-type"):
		flags: Test_Flags
		if fold_equal(name[:min(8, len(name))], "nth-last") {
			flags += {.Last}
		}
		if fold_equal(name[len(name) - 7:], "of-type") {
			flags += {.Of_Type}
		}
		t = {kind = .Nth, flags = flags}
		t.payload.nth.a, t.payload.nth.b = parse_nth(p) or_return
		if .Of_Type not_in flags && skip_spaces(p) && fold_equal(p.src[p.at:min(p.at + 2, len(p.src))], "of") && !name_continues_at(p, 2) {
			p.at += 2
			list, ld := parse_list(p, false) or_return
			t.list, sub_depth = list, ld
		}
	case:
		return {}, 0, refuse(p, start, .Pseudo_Class)
	}
	skip_spaces(p)
	if peek(p) != ')' {
		return {}, 0, refuse(p, p.at, .Syntax)
	}
	p.at += 1
	return t, sub_depth, true
}
