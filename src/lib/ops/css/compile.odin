package css

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Recursive-descent parser for the static subset of Selectors Level 4 (`compile`), lowering selector text into the
// flat-run IR.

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
scratch_push :: #force_inline proc(p: ^Parser, s: ^Scratch($T, $N), item: T) -> bool {
	if intrinsics.expect(cap(s.heap) == 0 && s.count < N, true) {
		s.buf[s.count] = item
		s.count += 1
		return true
	}
	return scratch_push_slow(p, s, item)
}

@(private = "file", cold)
scratch_push_slow :: #force_no_inline proc(p: ^Parser, s: ^Scratch($T, $N), item: T) -> bool {
	if cap(s.heap) == 0 {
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
// with the detail, which for a pseudo-class or a pseudo-element out of scope is at its first byte,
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

// Consumes one `/* ... */` comment at `p.at`. Returns `ok` when closed, or `unterminated` leaving `p.at` unchanged.
@(private = "file", cold)
skip_comment_one :: #force_no_inline proc "contextless" (p: ^Parser) -> (ok: bool, unterminated: bool) {
	if p.at + 1 >= len(p.src) || p.src[p.at] != '/' || p.src[p.at + 1] != '*' {
		return false, false
	}
	end := p.at + 2
	for end + 1 < len(p.src) && !(p.src[end] == '*' && p.src[end + 1] == '/') {
		end += 1
	}
	if end + 1 >= len(p.src) {
		return false, true
	}
	p.at = end + 2
	return true, false
}

// Skips white space and `/* ... */` comments, returning true only when at least one whitespace byte was consumed.
@(private)
skip_spaces :: proc "contextless" (p: ^Parser) -> (had_ws: bool) {
	for p.at < len(p.src) {
		c := p.src[p.at]
		if kernel.is_markup_ws(c) {
			had_ws = true
			p.at += 1
			continue
		}
		if intrinsics.expect(c == '/', false) {
			if ok, unterminated := skip_comment_one(p); ok {
				continue
			} else if unterminated {
				p.at = len(p.src)
				break
			}
		}
		break
	}
	return had_ws
}

// Skips balanced CSS tokens in a forgiving selector branch until a top-level `,`, `)`, or EOF.
@(private = "file")
skip_forgiving_branch :: proc "contextless" (p: ^Parser) {
	parens := 0
	brackets := 0
	for p.at < len(p.src) {
		c := p.src[p.at]
		if c == '/' {
			if ok, unterminated := skip_comment_one(p); ok {
				continue
			} else if unterminated {
				p.at = len(p.src)
				return
			}
		}
		if c == '\\' {
			p.at += 2 if p.at + 1 < len(p.src) else 1
			continue
		}
		if c == '"' || c == '\'' {
			quote := c
			p.at += 1
			for p.at < len(p.src) {
				sc := p.src[p.at]
				if sc == '\n' || sc == '\r' || sc == '\f' {
					break
				}
				if sc == '\\' {
					if peek(p, 1) == '\r' && peek(p, 2) == '\n' {
						p.at += 3
					} else {
						p.at += 2 if p.at + 1 < len(p.src) else 1
					}
					continue
				}
				p.at += 1
				if sc == quote {
					break
				}
			}
			continue
		}
		switch c {
		case '(':
			parens += 1
		case ')':
			if parens == 0 && brackets == 0 {
				return
			}
			if parens > 0 {
				parens -= 1
			}
		case '[':
			brackets += 1
		case ']':
			if brackets > 0 {
				brackets -= 1
			}
		case ',':
			if parens == 0 && brackets == 0 {
				return
			}
		}
		p.at += 1
	}
}

@(private)
peek :: #force_inline proc "contextless" (p: ^Parser, k := 0) -> u8 {
	return p.src[p.at + k] if p.at + k < len(p.src) else 0
}

// A list of complex selectors separated by commas, up to the end of the text or a `)`, appended to `complexes` as one
// run once every one is read, so the runs a nested list appends stand apart from it. Returns the maximum cumulative
// compound depth of any complex selector in the list. (`parse_list_forgiving` drops empty/invalid branches for
// `:is()`/`:where()` while still failing on OOM and `.Nesting` limits.)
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

@(private = "file", cold)
parse_list_forgiving :: #force_no_inline proc(p: ^Parser, relative: bool) -> (list: Run, max_depth: int, ok: bool) {
	if p.depth >= MAX_NESTING {
		return {}, 0, refuse(p, p.at, .Nesting)
	}
	p.depth += 1
	defer p.depth -= 1
	base := scratch_len(&p.scratch_cx)
	defer scratch_shrink(&p.scratch_cx, base)
	for {
		skip_spaces(p)
		if peek(p) == ')' {
			break
		}
		if peek(p) == ',' {
			p.at += 1
			continue
		}
		if p.at >= len(p.src) {
			return {}, 0, refuse(p, p.at, .Syntax)
		}
		branch_start := p.at
		saved_cx := scratch_len(&p.scratch_cx)
		saved_cp := scratch_len(&p.scratch_cp)
		saved_tests := scratch_len(&p.scratch_tests)
		saved_sel_cx := len(p.sel.complexes)
		saved_sel_cp := len(p.sel.compounds)
		saved_sel_tests := len(p.sel.tests)
		saved_sel_text := len(p.sel.text)
		saved_fault := p.fault

		c, cd, cok := parse_complex(p, relative)
		if p.no_memory {
			return {}, 0, false
		}
		if !cok && p.fault.detail == u8(Detail.Nesting) {
			return {}, 0, false
		}
		if cok {
			skip_spaces(p)
			if peek(p) == ',' || peek(p) == ')' {
				scratch_push(p, &p.scratch_cx, c) or_return
				if cd > max_depth {
					max_depth = cd
				}
			} else {
				cok = false
			}
		}
		if !cok {
			scratch_shrink(&p.scratch_cx, saved_cx)
			scratch_shrink(&p.scratch_cp, saved_cp)
			scratch_shrink(&p.scratch_tests, saved_tests)
			shrink_to(&p.sel.complexes, saved_sel_cx)
			shrink_to(&p.sel.compounds, saved_sel_cp)
			shrink_to(&p.sel.tests, saved_sel_tests)
			shrink_to(&p.sel.text, saved_sel_text)
			p.fault = saved_fault
			p.at = branch_start
			skip_forgiving_branch(p)
		}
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
		if p.at >= len(p.src) || p.src[p.at] == ',' || p.src[p.at] == ')' {
			c.compounds = put_run(p, &p.sel.compounds, scratch_slice(&p.scratch_cp, base)) or_return
			c.relative = relative
			return c, count + sub_max, true
		}
		switch p.src[p.at] {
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
parse_combinator :: #force_inline proc "contextless" (p: ^Parser) -> Combinator {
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

// Parses an optional CSS namespace prefix (`*|`, `|`, `ident|`) followed by a local name (or `*` when `allow_star`).
@(private = "file")
parse_qname :: #force_inline proc(p: ^Parser, allow_star: bool) -> (name, ns_run: Run, ns_flags: Test_Flags, universal, ok: bool) {
	c := peek(p)
	if intrinsics.expect(c == '*' || c == '|', false) {
		return parse_qname_special(p, allow_star)
	}
	if !ident_starts(p) {
		return {}, {}, {}, false, refuse(p, p.at, .Syntax)
	}
	first := parse_name(p) or_return
	if intrinsics.expect(peek(p) == '|' && peek(p, 1) != '=', false) {
		return parse_qname_after_prefix(p, allow_star, first)
	}
	return first, {}, {}, false, true
}

@(private = "file", cold)
parse_qname_local :: proc(p: ^Parser, allow_star: bool, ns_run: Run, ns_flags: Test_Flags) -> (name, out_ns_run: Run, out_ns_flags: Test_Flags, universal, ok: bool) {
	if allow_star && peek(p) == '*' {
		p.at += 1
		return {}, ns_run, ns_flags, true, true
	}
	if !ident_starts(p) {
		return {}, {}, {}, false, refuse(p, p.at, .Syntax)
	}
	name = parse_name(p) or_return
	return name, ns_run, ns_flags, false, true
}

@(private = "file", cold)
parse_qname_special :: #force_no_inline proc(p: ^Parser, allow_star: bool) -> (name, ns_run: Run, ns_flags: Test_Flags, universal, ok: bool) {
	if peek(p) == '*' && peek(p, 1) == '|' {
		p.at += 2
		ns_flags = {.Ns_Any}
	} else if peek(p) == '|' && peek(p, 1) != '=' {
		p.at += 1
		ns_flags = {.Ns_None}
	} else if allow_star && peek(p) == '*' {
		p.at += 1
		return {}, {}, {}, true, true
	} else {
		return {}, {}, {}, false, refuse(p, p.at, .Syntax)
	}
	return parse_qname_local(p, allow_star, ns_run, ns_flags)
}

@(private = "file", cold)
parse_qname_after_prefix :: #force_no_inline proc(p: ^Parser, allow_star: bool, first: Run) -> (name, ns_run: Run, ns_flags: Test_Flags, universal, ok: bool) {
	p.at += 1
	return parse_qname_local(p, allow_star, first, {.Ns_Prefix})
}

@(private = "file")
parse_compound :: proc(p: ^Parser, comb: Combinator) -> (c: Compound, sub_depth: int, ok: bool) {
	base := scratch_len(&p.scratch_tests)
	defer scratch_shrink(&p.scratch_tests, base)
	start := p.at
	c.combinator = comb
	if c0 := peek(p); intrinsics.expect(c0 == '*' || (c0 == '|' && peek(p, 1) != '='), false) {
		name, ns_run, ns_flags, universal := parse_qname_special(p, true) or_return
		if !universal || (ns_flags != {} && .Ns_Any not_in ns_flags) {
			t := Test{kind = .Type_Ns, list = ns_run, flags = ns_flags}
			if !universal {
				t.payload.named.name = name
			}
			scratch_push(p, &p.scratch_tests, t) or_return
		}
	} else if ident_starts(p) {
		first := parse_name(p) or_return
		if intrinsics.expect(peek(p) == '|' && peek(p, 1) != '=', false) {
			name, ns_run, ns_flags, universal := parse_qname_after_prefix(p, true, first) or_return
			t := Test{kind = .Type_Ns, list = ns_run, flags = ns_flags}
			if !universal {
				t.payload.named.name = name
			}
			scratch_push(p, &p.scratch_tests, t) or_return
		} else {
			t := Test{kind = .Type}
			t.payload.named = {first, name_word(p.sel.text[first.lo:][:first.n])}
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
		case '/':
			if ok_c, unterminated := skip_comment_one(p); ok_c {
				continue
			} else if unterminated {
				p.at = len(p.src)
				continue
			}
			return {}, 0, refuse(p, p.at, .Syntax)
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
	name, ns_run, ns_flags, _ := parse_qname(p, false) or_return
	t.kind = .Attribute_Ns if ns_flags != {} else .Attribute
	t.flags = ns_flags
	t.list = ns_run
	t.payload.match.name = name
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
		} else {
			t.flags += {.Sensitive}
		}
		p.at += 1
		skip_spaces(p)
	}
	if peek(p) != ']' {
		return {}, refuse(p, p.at, .Syntax)
	}
	if t.flags & {.Ns_Prefix, .Fold, .Sensitive} == {} && is_html_ci_attr(string(p.sel.text[name.lo:][:name.n])) {
		t.flags += {.Html_Ci_Attr}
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
	if intrinsics.expect(escape_at(p, 0) || (p.at < len(p.src) && p.src[p.at] == 0), false) {
		p.at = name_at
		r := parse_name(p) or_return
		if r.n <= len(name_buf) {
			copy(name_buf[:], p.sel.text[r.lo:][:r.n])
			name = string(name_buf[:r.n])
		}
		shrink_to(&p.sel.text, int(r.lo))
	} else {
		name = p.src[name_at:p.at]
	}
	if peek(p) != '(' {
		switch {
		case spell.ascii_eq_fold(name, "root"):
			return {kind = .Root}, 0, true
		case spell.ascii_eq_fold(name, "empty"):
			return {kind = .Empty}, 0, true
		case spell.ascii_eq_fold(name, "first-child"):
			t = {kind = .Nth}
			t.payload.nth = {0, 1}
			return t, 0, true
		case spell.ascii_eq_fold(name, "last-child"):
			t = {kind = .Nth, flags = {.Last}}
			t.payload.nth = {0, 1}
			return t, 0, true
		case spell.ascii_eq_fold(name, "first-of-type"):
			t = {kind = .Nth, flags = {.Of_Type}}
			t.payload.nth = {0, 1}
			return t, 0, true
		case spell.ascii_eq_fold(name, "last-of-type"):
			t = {kind = .Nth, flags = {.Last, .Of_Type}}
			t.payload.nth = {0, 1}
			return t, 0, true
		case spell.ascii_eq_fold(name, "only-child"), spell.ascii_eq_fold(name, "only-of-type"):
			flags := Test_Flags{.Of_Type} if len(name) > len("only-child") else {}
			first := Test{kind = .Nth, flags = flags}
			first.payload.nth = {0, 1}
			scratch_push(p, &p.scratch_tests, first) or_return
			t = {kind = .Nth, flags = flags + {.Last}}
			t.payload.nth = {0, 1}
			return t, 0, true
		case spell.ascii_eq_fold(name, "before"), spell.ascii_eq_fold(name, "after"), spell.ascii_eq_fold(name, "first-line"), spell.ascii_eq_fold(name, "first-letter"):
			return {}, 0, refuse(p, start, .Pseudo_Element)
		}
		return {}, 0, refuse(p, start, .Pseudo_Class)
	}
	p.at += 1
	skip_spaces(p)
	switch {
	case spell.ascii_eq_fold(name, "is"), spell.ascii_eq_fold(name, "where"):
		list, ld := parse_list_forgiving(p, false) or_return
		t, sub_depth = {kind = .Is, list = list}, ld
	case spell.ascii_eq_fold(name, "not"):
		list, ld := parse_list(p, false) or_return
		t, sub_depth = {kind = .Not, list = list}, ld
	case spell.ascii_eq_fold(name, "has"):
		if p.in_has {
			return {}, 0, refuse(p, start, .Syntax)
		}
		p.in_has = true
		defer p.in_has = false
		list, ld := parse_list(p, true) or_return
		t, sub_depth = {kind = .Has, list = list}, ld
	case spell.ascii_eq_fold(name, "nth-child"), spell.ascii_eq_fold(name, "nth-last-child"), spell.ascii_eq_fold(name, "nth-of-type"), spell.ascii_eq_fold(name, "nth-last-of-type"):
		flags: Test_Flags
		if spell.ascii_eq_fold(name[:min(8, len(name))], "nth-last") {
			flags += {.Last}
		}
		if spell.ascii_eq_fold(name[len(name) - 7:], "of-type") {
			flags += {.Of_Type}
		}
		t = {kind = .Nth, flags = flags}
		t.payload.nth.a, t.payload.nth.b = parse_nth(p) or_return
		before_of := p.at
		skip_spaces(p)
		if .Of_Type not_in flags && p.at > before_of && spell.ascii_eq_fold(p.src[p.at:min(p.at + 2, len(p.src))], "of") && !name_continues_at(p, 2) {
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
