package css

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// CSS selectors over a markup document: the static part of Selectors Level 4, compiled once by `compile` and matched by
// `select`. A selector is held as flat runs: a list is a run of complex selectors, a complex selector a run of compounds
// from left to right, and a compound a run of tests, every one of which an element passes.

// A compiled selector list. Its runs index each other, and `text` holds every name and value with its escapes decoded.
// `destroy` frees it.
Selector :: struct {
	list:      Run,
	complexes: [dynamic]Complex,
	compounds: [dynamic]Compound,
	tests:     [dynamic]Test,
	text:      [dynamic]u8,
}

// A run of `n` entries of one of a selector's arrays, from `lo`.
@(private)
Run :: struct {
	lo, n: u32,
}

// How a compound relates to the one left of it, or for the first compound of a relative selector to the element
// `:has` tests.
@(private)
Combinator :: enum u8 {
	Descendant,
	Child,
	Next, // `+`
	Subsequent, // `~`
}

@(private)
Complex :: struct {
	compounds: Run,
	relative:  bool, // an argument of `:has`, whose first compound relates to the element tested
}

@(private)
Compound :: struct {
	tests:      Run,
	combinator: Combinator,
}

@(private)
Test_Kind :: enum u8 {
	Type,
	Attribute,
	Is, // `:is` and `:where`
	Not,
	Has,
	Root,
	Empty,
	Nth, // every `:nth-*` and the child and type positions, by `flags` and `list`
}

@(private)
Attribute_Op :: enum u8 {
	Exists,
	Equals,
	Includes, // `~=`
	Dash, // `|=`
	Prefix, // `^=`
	Suffix, // `$=`
	Substring, // `*=`
}

@(private)
Test_Flag :: enum u8 {
	Fold,    // the `i` flag: the value compares ASCII case-insensitively
	Last,    // counted from the last sibling
	Of_Type, // counted among the siblings of the element's name
}

@(private)
Test_Flags :: bit_set[Test_Flag; u8]

@(private)
Test_Payload :: struct #raw_union {
	match: struct {
		name, value: Run,
	},
	nth: struct {
		a, b: i64,
	},
	named: struct { // a `.Type`'s name, and its first eight bytes as `kernel.load8` reads them, zero past its end
		name: Run,
		word: u64,
	},
}

// One test of a compound. `payload.match` (`name` and `value`) are runs of `text` for `.Type`/`.Attribute`,
// `payload.nth` (`a`, `b`) holds `An+B` for `.Nth` (an element's position `p >= 1` passes when `p = a*n + b` for
// some `n >= 0`), and `list` is a run of `complexes`: the argument of `:is`, `:not` and `:has`, or the `of S` of
// `:nth-child`, empty for none.
@(private)
Test :: struct {
	payload: Test_Payload,
	list:    Run,
	kind:    Test_Kind,
	op:      Attribute_Op,
	flags:   Test_Flags,
}

#assert(size_of(Test) == 32)

// The details of a selector's faults, `Fault.detail` under `RULES`.
Detail :: enum u8 {
	None,
	Syntax,
	Pseudo_Class,
	Pseudo_Element,
	Namespace,
	Nesting,
}

// The fault table of a selector, which every fault `compile` returns points to.
@(rodata)
RULES := tape.Rules {
	"css",
	{
		{},
		{"syntax", "Invalid selector"},
		{"pseudo_class", "Unsupported pseudo-class"},
		{"pseudo_element", "Unsupported pseudo-element"},
		{"namespace", "Unsupported namespace prefix"},
		{"nesting", "Selector nested too deeply"},
	},
}

// The deepest nesting of `:is`, `:not`, `:has` and `:nth-child(of S)` a selector holds.
MAX_NESTING :: 32

// The most compounds along any chain of nested selectors. Matching recurses at most this many frames across
// complex selectors and nested `:is`/`:where`/`:not`/`:has`/`:nth-child(of S)`, bounding native stack use.
MAX_COMPOUNDS :: 256

@(private = "file")
Parser :: struct {
	src:            string,
	at:             int,
	sel:            ^Selector,
	depth:          int,
	compound_depth: int, // compounds already committed by enclosing complex selectors
	in_has:         bool,
	fault:          tape.Fault,
	no_memory:      bool, // an append the allocator refused
	scratch_cx:     [dynamic]Complex,
	scratch_cp:     [dynamic]Compound,
	scratch_tests:  [dynamic]Test,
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
		tests = make([dynamic]Test, allocator),
		text = make([dynamic]u8, allocator),
	}
	p := Parser {
		src           = text,
		sel           = &sel,
		scratch_cx    = make([dynamic]Complex, allocator),
		scratch_cp    = make([dynamic]Compound, allocator),
		scratch_tests = make([dynamic]Test, allocator),
	}
	defer {
		delete(p.scratch_cx)
		delete(p.scratch_cp)
		delete(p.scratch_tests)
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

// Frees what `compile` made.
destroy :: proc(sel: ^Selector) {
	delete(sel.complexes)
	delete(sel.compounds)
	delete(sel.tests)
	delete(sel.text)
	sel^ = {}
}

// Records a fault at byte `at`, `.Truncated` when it is the end of the text, and returns false.
@(private = "file")
refuse :: proc "contextless" (p: ^Parser, at: int, detail: Detail) -> bool {
	if at >= len(p.src) {
		p.fault = {at = u64(at), rules = &RULES, kind = .Truncated}
	} else {
		p.fault = {at = u64(at), rules = &RULES, kind = .Bad_Char, detail = u8(detail)}
	}
	return false
}

@(private = "file")
no_memory :: proc "contextless" (p: ^Parser) -> bool {
	p.no_memory = true
	return false
}

// Skips white space and returns whether there was any.
@(private = "file")
skip_spaces :: proc "contextless" (p: ^Parser) -> bool {
	from := p.at
	for p.at < len(p.src) && kernel.is_markup_ws(p.src[p.at]) {
		p.at += 1
	}
	return p.at > from
}

@(private = "file")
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
	base := len(p.scratch_cx)
	defer resize(&p.scratch_cx, base)
	for {
		c, cd := parse_complex(p, relative) or_return
		push(p, &p.scratch_cx, c) or_return
		if cd > max_depth {
			max_depth = cd
		}
		skip_spaces(p)
		if peek(p) != ',' {
			break
		}
		p.at += 1
	}
	list = put_run(p, &p.sel.complexes, p.scratch_cx[base:]) or_return
	return list, max_depth, true
}

@(private = "file")
push :: proc(p: ^Parser, into: ^[dynamic]$T, item: T) -> bool {
	if _, err := append(into, item); err != nil {
		return no_memory(p)
	}
	return true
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
	base := len(p.scratch_cp)
	defer resize(&p.scratch_cp, base)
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
		push(p, &p.scratch_cp, comp) or_return
		spaced := skip_spaces(p)
		switch peek(p) {
		case 0, ',', ')':
			c.compounds = put_run(p, &p.sel.compounds, p.scratch_cp[base:]) or_return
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
	base := len(p.scratch_tests)
	defer resize(&p.scratch_tests, base)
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
			push(p, &p.scratch_tests, t) or_return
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
			c.tests = put_run(p, &p.sel.tests, p.scratch_tests[base:]) or_return
			return c, sub_depth, true
		}
		push(p, &p.scratch_tests, t) or_return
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
			push(p, &p.scratch_tests, first) or_return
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

// The `An+B` of an `:nth-*` argument: `odd`, `even`, an integer, or `An` with an optional signed `B`, white space
// allowed around the sign of `B` and nowhere inside `An`.
@(private = "file")
parse_nth :: proc(p: ^Parser) -> (a, b: i64, ok: bool) {
	rest := p.src[p.at:]
	if len(rest) >= 3 && fold_equal(rest[:3], "odd") && !name_continues_at(p, 3) {
		p.at += 3
		return 2, 1, true
	}
	if len(rest) >= 4 && fold_equal(rest[:4], "even") && !name_continues_at(p, 4) {
		p.at += 4
		return 2, 0, true
	}
	neg1 := false
	if peek(p) == '+' || peek(p) == '-' {
		neg1 = peek(p) == '-'
		p.at += 1
	}
	d1, has_d1 := scan_digits(p)
	if peek(p) | 0x20 != 'n' {
		if !has_d1 {
			return 0, 0, refuse(p, p.at, .Syntax)
		}
		if len(d1) <= MAX_FAST_NTH_DIGITS {
			v := i64(parse_u64_digits(d1))
			return 0, -v if neg1 else v, true
		}
		return 0, 0, true
	}
	a_digits := d1 if has_d1 else "1"
	a_neg := neg1 && len(a_digits) > 0
	p.at += 1
	save := p.at
	skip_spaces(p)
	b_digits := ""
	b_neg := false
	if peek(p) == '+' || peek(p) == '-' {
		neg2 := peek(p) == '-'
		p.at += 1
		skip_spaces(p)
		d2, has_d2 := scan_digits(p)
		if !has_d2 {
			return 0, 0, refuse(p, p.at, .Syntax)
		}
		b_digits = d2
		b_neg = neg2 && len(b_digits) > 0
	} else {
		p.at = save
	}
	if len(a_digits) <= MAX_FAST_NTH_DIGITS && len(b_digits) <= MAX_FAST_NTH_DIGITS {
		av := i64(parse_u64_digits(a_digits))
		bv := i64(parse_u64_digits(b_digits))
		return -av if a_neg else av, -bv if b_neg else bv, true
	}
	return reduce_large_nth(p, a_neg, a_digits, b_neg, b_digits)
}

@(private = "file")
MAX_FAST_NTH_DIGITS :: 15
@(private = "file")
NTH_LIMB_BASE :: u64(1_000_000_000)
@(private = "file")
NTH_MAX_POS :: u64(max(u32))

// Scans decimal digits at the reader, returning the slice with leading `'0'`s stripped and whether any digit appeared.
@(private = "file")
scan_digits :: proc "contextless" (p: ^Parser) -> (digits: string, any: bool) {
	lo := p.at
	for p.at < len(p.src) && p.src[p.at] - '0' < 10 {
		p.at += 1
	}
	if p.at == lo {
		return "", false
	}
	nz := lo
	for nz < p.at && p.src[nz] == '0' {
		nz += 1
	}
	return p.src[nz:p.at], true
}

@(private = "file")
parse_u64_digits :: proc "contextless" (digits: string) -> u64 {
	v := u64(0)
	for i in 0 ..< len(digits) {
		v = v * 10 + u64(digits[i] - '0')
	}
	return v
}

// Reduces an `An+B` whose `|A|` or `|B|` exceeds `10^15` to an exact equivalent `(a, b)` over valid element
// positions `p in [1, max(u32)]`, avoiding independent coefficient saturation on cancelling formulas.
@(private = "file", cold)
reduce_large_nth :: proc(p: ^Parser, a_neg: bool, a_digits: string, b_neg: bool, b_digits: string) -> (a, b: i64, ok: bool) {
	if len(a_digits) == 0 {
		return 0, 0, true
	}
	// Same signs (or `B == 0`): at most `n = 0` (`p = B`) can lie in `[1, max(u32)]`.
	if len(b_digits) == 0 || a_neg == b_neg {
		if !a_neg && !b_neg && len(b_digits) > 0 && len(b_digits) <= 10 {
			if bv := parse_u64_digits(b_digits); bv <= NTH_MAX_POS {
				return 0, i64(bv), true
			}
		}
		return 0, 0, true
	}
	// Opposite signs with `|A| <= 10^15` (`|B| >= 10^15 >> max(u32)`): reduce `|B| mod |A|` in `u128`.
	if len(a_digits) <= MAX_FAST_NTH_DIGITS {
		abs_a := parse_u64_digits(a_digits)
		r := u128(0)
		for i in 0 ..< len(b_digits) {
			r = (r * 10 + u128(b_digits[i] - '0')) % u128(abs_a)
		}
		rem := u64(r)
		b_eff := (abs_a - rem if rem > 0 else abs_a) if !a_neg else (rem if rem > 0 else abs_a)
		if b_eff > NTH_MAX_POS {
			return 0, 0, true
		}
		return i64(abs_a), i64(b_eff), true
	}
	// Opposite signs with `|A| >= 10^15 >> max(u32)`: at most one `n >= 0` can hit `[1, max(u32)]`.
	n := (len(a_digits) + 8) / 9
	m := (len(b_digits) + 8) / 9
	u_cap := max(m, n) + 1
	total_limbs := 2 * n + u_cap
	stack_buf: [128]u32 = ---
	heap_buf: []u32
	defer delete(heap_buf, p.sel.text.allocator)
	buf: []u32
	if total_limbs <= len(stack_buf) {
		buf = stack_buf[:total_limbs]
	} else {
		var_buf, aerr := make([]u32, total_limbs, p.sel.text.allocator)
		if aerr != nil {
			return 0, 0, no_memory(p)
		}
		heap_buf = var_buf
		buf = heap_buf
	}
	a_limbs := buf[:n]
	v_norm := buf[n : 2 * n]
	u_norm := buf[2 * n : total_limbs]
	limbs_from_digits(a_limbs, a_digits)
	limbs_from_digits(u_norm[:m], b_digits)
	for i in m ..< u_cap {
		u_norm[i] = 0
	}
	if m > n || (m == n && big_cmp(u_norm[:n], a_limbs) >= 0) {
		big_mod_knuth(u_norm[:m + 1], a_limbs, v_norm)
	}
	rem := u_norm[:n]
	is_zero := true
	for x in rem {
		if x != 0 {
			is_zero = false
			break
		}
	}
	if is_zero {
		return 0, 0, true
	}
	hit_limbs := rem
	if !a_neg {
		// `A > 0, B < 0`: unique candidate in `[1, max(u32)]` is `|A| - rem`.
		borrow := u64(0)
		for i in 0 ..< n {
			ai := u64(a_limbs[i])
			ri := u64(rem[i]) + borrow
			if ai >= ri {
				a_limbs[i] = u32(ai - ri)
				borrow = 0
			} else {
				a_limbs[i] = u32(ai + NTH_LIMB_BASE - ri)
				borrow = 1
			}
		}
		hit_limbs = a_limbs
	}
	for i in 2 ..< n {
		if hit_limbs[i] != 0 {
			return 0, 0, true
		}
	}
	hit := u64(hit_limbs[0]) + (u64(hit_limbs[1]) * NTH_LIMB_BASE if n > 1 else 0)
	if hit >= 1 && hit <= NTH_MAX_POS {
		return 0, i64(hit), true
	}
	return 0, 0, true
}

@(private = "file")
limbs_from_digits :: proc "contextless" (out: []u32, digits: string) {
	pos := len(digits)
	for i in 0 ..< len(out) {
		lo := max(0, pos - 9)
		v := u32(0)
		for k in lo ..< pos {
			v = v * 10 + u32(digits[k] - '0')
		}
		out[i] = v
		pos = lo
	}
}

@(private = "file")
big_cmp :: proc "contextless" (a, b: []u32) -> int {
	for i := len(a) - 1; i >= 0; i -= 1 {
		if a[i] != b[i] {
			return 1 if a[i] > b[i] else -1
		}
	}
	return 0
}

// Replaces `u[:len(v)]` with `u[:len(u)-1] mod v` in base `10^9` using Knuth Algorithm D (`len(v) >= 2`).
@(private = "file")
big_mod_knuth :: proc "contextless" (u: []u32, v, vn: []u32) {
	n := len(v)
	m := len(u) - 1
	f := NTH_LIMB_BASE / (u64(v[n - 1]) + 1)
	carry := u64(0)
	for i in 0 ..< n {
		prod := u64(v[i]) * f + carry
		vn[i] = u32(prod % NTH_LIMB_BASE)
		carry = prod / NTH_LIMB_BASE
	}
	carry = 0
	for i in 0 ..< m {
		prod := u64(u[i]) * f + carry
		u[i] = u32(prod % NTH_LIMB_BASE)
		carry = prod / NTH_LIMB_BASE
	}
	u[m] = u32(carry)
	den := u64(vn[n - 1])
	for j := m - n; j >= 0; j -= 1 {
		num := u64(u[j + n]) * NTH_LIMB_BASE + u64(u[j + n - 1])
		q_hat := num / den
		r_hat := num % den
		for q_hat >= NTH_LIMB_BASE || q_hat * u64(vn[n - 2]) > r_hat * NTH_LIMB_BASE + u64(u[j + n - 2]) {
			q_hat -= 1
			r_hat += den
			if r_hat >= NTH_LIMB_BASE {
				break
			}
		}
		if q_hat == 0 {
			continue
		}
		sub_carry := u64(0)
		for i in 0 ..< n {
			prod := q_hat * u64(vn[i]) + sub_carry
			lo := prod % NTH_LIMB_BASE
			sub_carry = prod / NTH_LIMB_BASE
			if u64(u[j + i]) >= lo {
				u[j + i] = u32(u64(u[j + i]) - lo)
			} else {
				u[j + i] = u32(u64(u[j + i]) + NTH_LIMB_BASE - lo)
				sub_carry += 1
			}
		}
		if u64(u[j + n]) >= sub_carry {
			u[j + n] = u32(u64(u[j + n]) - sub_carry)
		} else {
			add_carry := u64(0)
			for i in 0 ..< n {
				sum := u64(u[j + i]) + u64(vn[i]) + add_carry
				if sum >= NTH_LIMB_BASE {
					u[j + i] = u32(sum - NTH_LIMB_BASE)
					add_carry = 1
				} else {
					u[j + i] = u32(sum)
					add_carry = 0
				}
			}
			u[j + n] = 0
		}
	}
	rem_c := u64(0)
	for i := n - 1; i >= 0; i -= 1 {
		cur := rem_c * NTH_LIMB_BASE + u64(u[i])
		u[i] = u32(cur / f)
		rem_c = cur % f
	}
}

@(private = "file")
is_name_byte :: #force_inline proc "contextless" (c: u8) -> bool {
	return c - 'a' < 26 || c - 'A' < 26 || c - '0' < 10 || c == '-' || c == '_' || c >= 0x80
}

// Whether an escape starts at byte `k` past the reader: a backslash not followed by a line end.
@(private = "file")
escape_at :: proc "contextless" (p: ^Parser, k: int) -> bool {
	return peek(p, k) == '\\' && peek(p, k + 1) != '\n' && peek(p, k + 1) != '\r' && peek(p, k + 1) != '\f'
}

// Whether an identifier starts at the reader.
@(private = "file")
ident_starts :: proc "contextless" (p: ^Parser) -> bool {
	k := 1 if peek(p) == '-' else 0
	c := peek(p, k)
	if k == 1 && c == '-' {
		return true
	}
	return c - 'a' < 26 || c - 'A' < 26 || c == '_' || c >= 0x80 || escape_at(p, k)
}

// Whether a name character or an escape sits `k` bytes past the reader.
@(private = "file")
name_continues_at :: #force_inline proc "contextless" (p: ^Parser, k: int) -> bool {
	return p.at + k < len(p.src) && is_name_byte(p.src[p.at + k]) || escape_at(p, k)
}

// Whether a name character or an escape is at the reader.
@(private = "file")
name_continues :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	return name_continues_at(p, 0)
}

// The name characters and escapes at the reader, decoded into the selector's text.
@(private = "file")
parse_name :: proc(p: ^Parser) -> (r: Run, ok: bool) {
	lo := len(p.sel.text)
	for name_continues(p) {
		if p.src[p.at] == '\\' {
			put_escape(p) or_return
			continue
		}
		push(p, &p.sel.text, p.src[p.at]) or_return
		p.at += 1
	}
	if u64(len(p.sel.text)) > u64(max(u32)) {
		return {}, no_memory(p)
	}
	return {u32(lo), u32(len(p.sel.text) - lo)}, true
}

// A quoted string, its escapes decoded and an escaped line end dropped. A line end in it is a fault.
@(private = "file")
parse_string :: proc(p: ^Parser) -> (r: Run, ok: bool) {
	quote := p.src[p.at]
	p.at += 1
	lo := len(p.sel.text)
	for {
		if p.at >= len(p.src) {
			return {}, refuse(p, p.at, .Syntax)
		}
		switch c := p.src[p.at]; {
		case c == quote:
			p.at += 1
			if u64(len(p.sel.text)) > u64(max(u32)) {
				return {}, no_memory(p)
			}
			return {u32(lo), u32(len(p.sel.text) - lo)}, true
		case c == '\n' || c == '\r' || c == '\f':
			return {}, refuse(p, p.at, .Syntax)
		case c == '\\':
			if next := peek(p, 1); next == '\n' || next == '\f' {
				p.at += 2
			} else if next == '\r' {
				p.at += 3 if peek(p, 2) == '\n' else 2
			} else if p.at + 1 < len(p.src) {
				put_escape(p) or_return
			} else {
				p.at += 1
			}
		case:
			push(p, &p.sel.text, c) or_return
			p.at += 1
		}
	}
}

// Decodes the escape at the reader into up to 4 UTF-8 bytes: up to six hex digits and one white space after them
// (U+FFFD for zero, a surrogate or past U+10FFFF), or the byte after the backslash as it stands.
@(private = "file")
scan_escape :: proc "contextless" (p: ^Parser) -> (bytes: [4]u8, n: int) {
	p.at += 1
	if p.at >= len(p.src) {
		return utf8.encode_rune(utf8.RUNE_ERROR)
	}
	cp: u32
	digits := 0
	for digits < 6 && p.at < len(p.src) {
		v := u32(spell.HEX_NIBBLE[p.src[p.at]])
		if v > 15 {
			break
		}
		cp = cp * 16 + v
		digits += 1
		p.at += 1
	}
	if digits == 0 {
		b := p.src[p.at]
		p.at += 1
		return {b, 0, 0, 0}, 1
	}
	if p.at + 1 < len(p.src) && p.src[p.at] == '\r' && p.src[p.at + 1] == '\n' {
		p.at += 2
	} else if p.at < len(p.src) && kernel.is_markup_ws(p.src[p.at]) {
		p.at += 1
	}
	if cp == 0 {
		cp = u32(utf8.RUNE_ERROR)
	}
	return utf8.encode_rune(rune(cp))
}

@(private = "file")
put_escape :: proc(p: ^Parser) -> bool {
	b, n := scan_escape(p)
	_, err := append(&p.sel.text, ..b[:n])
	return err == nil || no_memory(p)
}

// Whether `a` and `b` are the same text but for the case of ASCII letters.
@(private)
fold_equal :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x != y && !(x | 0x20 == y | 0x20 && (x | 0x20) - 'a' < 26) {
			return false
		}
	}
	return true
}
