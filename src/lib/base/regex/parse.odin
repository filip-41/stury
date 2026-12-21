#+private
package regex

// Parses Oniguruma's pattern syntax as jq compiles it (ONIG_SYNTAX_PERL_NT, UTF-8, ONIG_OPTION_CAPTURE_GROUP) into a
// tree. A syntax error is Oniguruma's own message, which jq prints after "Regex failure: ". Under `Options.ecma` the
// grammar is ECMA-262's with the `u` flag, as a JSON Schema `pattern` uses it.

import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"

MAX_REPEAT :: 100000 // ONIG_MAX_REPEAT_NUM
MAX_BACKREF :: 1000 // ONIG_MAX_BACKREF_NUM
MAX_CAPTURES :: 32767 // ONIG_MAX_CAPTURE_NUM
// The deepest nesting jq's Oniguruma accepts. The whole pattern and each group count two, each quantifier on an atom
// one. It bounds the tree's depth, which compiling and analysing recurse over. Clamped on Wasm32 targets whose native
// call stacks are smaller.
MAX_PARSE_DEPTH :: 128 when ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32 else 1024

Name_Span :: struct {
	first, last: i32,
}

Parser :: struct {
	src:          string,
	i:            int,
	flags:        Options, // flags in force in the current group, which (?i) changes until the group's end
	names:        [dynamic]string, // group n's name at index n, "" for none. Index 0 is the whole match
	name_set:     map[string]struct{}, // lazily populated under ECMA once len(names) > 32
	name_index:   map[string]Name_Span, // lazy: populated on first named ref or call
	name_next:    [dynamic]i32, // next group index with same name (0 = end), parallel to p.names
	name_indexed: int, // next group index to index (starts at 1 when active)
	groups:       [dynamic]^Node,
	open:         [dynamic]int, // numbers of the groups being parsed, innermost last
	refs:         [dynamic]^Node, // backreferences and conditions, resolved once every group is known
	calls:        [dynamic]^Node, // calls, resolved the same way
	tags:         map[string]i32, // tag -> callout slot index (-1 for non-counting callouts)
	tag_refs:     [dynamic]Tag_Ref, // operands referencing tags, resolved in resolve_tags
	callouts:     [dynamic]Callout,
	err:          string,
	depth:        int, // nesting of the groups being parsed, 2 per group, checked against MAX_PARSE_DEPTH
	head:         bool, // at the first atom of an absent or condition branch, where `(?:...)` stays a group (group_head)
}

// Returns the pattern's tree, or Oniguruma's message when it does not compile.
parse :: proc(src: string, flags: Options) -> (pat: Pattern, err: string) {
	p := Parser{src = src, flags = flags}
	append(&p.names, "")
	append(&p.groups, nil)
	root := parse_alt(&p)
	if !gate_ok() {
		return {}, MEMORY_ERROR
	}
	if p.err == "" && p.i < len(src) {
		fail(&p, "unmatched close parenthesis")
	}
	if p.err != "" {
		return {}, p.err
	}
	referenced, ok := gate_make([]bool, len(p.names))
	if !ok {
		return {}, MEMORY_ERROR
	}
	if resolve_refs(&p, referenced); p.err == "" {
		if resolve_tags(&p); p.err == "" {
			resolve_calls(&p)
		}
	}
	if p.err == "" {
		if zero := p.groups[0]; zero != nil {
			append(&zero.kids, root)
			root = zero
		}
	}
	if !gate_ok() { return {}, MEMORY_ERROR }
	return {root, p.names[:], p.groups[:], referenced, p.callouts[:], len(p.calls) > 0}, p.err
}

fail :: proc(p: ^Parser, msg: string) -> ^Node {
	if p.err == "" { p.err = msg if msg != "" else MEMORY_ERROR }
	return nil
}

peek :: proc "contextless" (p: ^Parser, off := 0) -> byte {
	return p.src[p.i + off] if p.i + off < len(p.src) else 0
}

at_end :: proc "contextless" (p: ^Parser) -> bool {
	return p.i >= len(p.src)
}

// Returns the rune at `p.i` and moves `p.i` past it.
next_rune :: proc "contextless" (p: ^Parser) -> rune {
	r, w := utf8.decode_rune_in_string(p.src[p.i:])
	p.i += w
	return r
}

// Reads at most `most` digits of `base` at s[j^:] and advances `j^` past them. Returns their value capped at `limit`,
// how many digits were read, and whether the value overflowed `limit`.
number :: proc "contextless" (s: string, j: ^int, limit: int, base := 10, most := max(int)) -> (n, digits: int, overflow: bool) {
	for ; digits < most && j^ < len(s); digits += 1 {
		digit := int(spell.HEX_NIBBLE[s[j^]])
		if digit >= base { break }
		if overflow || limit < digit || n > (limit - digit) / base {
			n, overflow = limit, true
		} else {
			n = n * base + digit
		}
		j^ += 1
	}
	return
}

make_node :: proc(p: ^Parser, kind: Node_Kind, kids: ..^Node) -> ^Node {
	n := new_node(kind, ..kids)
	if n == nil { return fail(p, MEMORY_ERROR) }
	return n
}

char_node :: proc(p: ^Parser, r: rune) -> ^Node {
	n := make_node(p, .Char)
	if n != nil { n.r, n.fold = r, p.flags.fold }
	return n
}

assert_node :: proc(p: ^Parser, kind: Assert_Kind) -> ^Node {
	n := make_node(p, .Assert)
	if n != nil { n.assert = kind }
	return n
}

// Whether `\c` is the character c itself: an escaped ASCII character other than a letter or digit, and under ECMA's
// `u` flag only a syntax character or `/`. Outside a class no other escape uses these characters. `-` is escaped only
// in a class, whose parse handles it first.
escaped_punctuation :: proc "contextless" (c: byte, ecma: bool) -> bool {
	if ecma { return c == '/' || strings.index_byte("^$\\.*+?()[]{}|", c) >= 0 }
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
		return false
	}
	return c < 0x80
}

// Parses alternatives up to the group's `)` or the pattern's end. A (?i) lasts to the group's end, across `|`.
parse_alt :: proc(p: ^Parser) -> ^Node {
	saved := p.flags
	defer p.flags = saved
	p.depth += 2
	defer p.depth -= 2
	if p.depth > MAX_PARSE_DEPTH { return fail(p, "parse depth limit over") }
	first := parse_cat(p)
	if p.err != "" || at_end(p) || peek(p) != '|' { return first }
	alt := make_node(p, .Alt, first)
	if alt == nil { return nil }
	for !at_end(p) && peek(p) == '|' {
		if !gate_ok() { return fail(p, MEMORY_ERROR) }
		p.i += 1
		kid := parse_cat(p)
		if p.err != "" { return nil }
		append(&alt.kids, kid)
	}
	return alt
}

@(private = "file")
parse_cat :: proc(p: ^Parser) -> ^Node {
	// A Cat node is made at the second element, so a single element has no Cat around it.
	defer p.head = false
	first, cat: ^Node
	add :: proc(p: ^Parser, first, cat: ^^Node, n: ^Node) -> bool {
		switch {
		case first^ == nil:
			first^ = n
		case cat^ == nil:
			cat^ = make_node(p, .Cat, first^, n)
			return cat^ != nil
		case:
			append(&cat^.kids, n)
		}
		return true
	}
	for {
		skip_ignored(p)
		if !gate_ok() { return fail(p, MEMORY_ERROR) }
		if at_end(p) || peek(p) == '|' || peek(p) == ')' { break }
		if run := plain_run(p); run != nil {
			p.head = false
			if !add(p, &first, &cat, run) { return nil }
			continue
		}
		if p.err != "" { return nil }
		// Under ECMA any `(?:...)` group may be repeated, whatever it holds; at `p.head` it also stays unsplit.
		was_head := p.head
		head := (was_head || p.flags.ecma) && strings.has_prefix(p.src[p.i:], "(?:")
		quoted := !p.flags.ecma && strings.has_prefix(p.src[p.i:], `\Q`)
		p.head = false
		atom := parse_atom(p)
		if p.err != "" { return nil }
		if atom == nil { // an inline option change
			p.head = was_head
			continue
		}
		if quoted && len(atom.kids) > 1 { // a quantifier after \Q...\E repeats its last character
			for k in atom.kids[:len(atom.kids) - 1] {
				if !add(p, &first, &cat, k) { return nil }
			}
			atom = atom.kids[len(atom.kids) - 1]
		}
		if head { atom.bag = true } // makes a repeat of it valid, whatever it holds
		atom = parse_quantifiers(p, atom)
		if p.err != "" || !add(p, &first, &cat, atom) { return nil }
	}
	if cat != nil { return cat }
	return first if first != nil else make_node(p, .Empty)
}

// Takes the plain characters from here and the escaped ASCII punctuation as a Str node, stopping short of a character
// that a quantifier follows, which repeats it alone. Returns nil for fewer than two characters, and under (?i) or (?x),
// where each character is its own node. The text is a slice of the pattern until an escape is met, then a copy.
@(private = "file")
plain_run :: proc(p: ^Parser) -> (n: ^Node) {
	if p.flags.fold || p.flags.extend { return nil }
	copied: [dynamic]byte
	defer if n == nil { delete(copied) }
	seg, end, runes := p.i, p.i, 0
	last, last_len := p.i, 0 // pattern offset where the last character starts, and the length of the text before it
	scan: for end < len(p.src) {
		w := 0
		switch c := p.src[end]; c {
		case '\\':
			if end + 1 >= len(p.src) || !escaped_punctuation(p.src[end + 1], p.flags.ecma) { break scan }
			w = 2
		case '(', ')', '[', '.', '^', '$', '|', '*', '+', '?', '{':
			break scan
		case ']', '}':
			if p.flags.ecma { break scan }
			fallthrough
		case:
			r: rune
			if r, w = utf8.decode_rune_in_string(p.src[end:]); r == utf8.RUNE_ERROR { break scan }
		}
		last, last_len = end, len(copied) + end - seg
		if p.src[end] == '\\' {
			append(&copied, p.src[seg:end])
			append(&copied, p.src[end + 1])
			if !gate_ok() { return fail(p, MEMORY_ERROR) }
			seg = end + 2
		}
		end += w
		runes += 1
	}
	after := end
	if !p.flags.ecma && after < len(p.src) && p.src[after] == '(' {
		after = skip_comments(p.src, after)
	}
	repeated := false
	if after < len(p.src) {
		switch p.src[after] {
		case '*', '+', '?', '{':
			repeated = true
			runes -= 1
		}
	}
	if runes < 2 { return nil }
	if n = make_node(p, .Str); n == nil { return nil }
	stop := last if repeated else end
	if len(copied) > 0 {
		if stop > seg {
			if _, err := append(&copied, p.src[seg:stop]); err != nil || !gate_ok() {
				n = nil
				return fail(p, MEMORY_ERROR)
			}
		} else if repeated {
			resize(&copied, last_len)
		}
		n.text = string(copied[:])
	} else {
		n.text = p.src[p.i:stop]
	}
	p.i = stop
	n.r, _ = utf8.decode_rune_in_string(n.text)
	return n
}

// Returns the byte index past the closing `)` of the `(?#...)` comment at `at`, or -1 if unclosed.
// Backslash escapes the next byte (`\)` stays inside the comment, `\\)` closes it).
@(private = "file")
comment_end :: proc "contextless" (src: string, at: int) -> int {
	for i := at + 3; i < len(src); i += 1 {
		if src[i] == '\\' {
			i += 1
		} else if src[i] == ')' {
			return i + 1
		}
	}
	return -1
}

// Advances past consecutive closed `(?#...)` comments starting at `at`.
@(private = "file")
skip_comments :: proc(src: string, at: int) -> int {
	p := at
	for strings.has_prefix(src[p:], "(?#") {
		next := comment_end(src, p)
		if next < 0 { break }
		p = next
	}
	return p
}

// Skips what lies between tokens: `(?#...)` comments, which leave a quantifier after them to the atom before, and
// under (?x) white space and `#` comments. An unclosed `(?#` is left to parse_group to refuse.
@(private = "file")
skip_ignored :: proc(p: ^Parser) {
	for !at_end(p) {
		if !p.flags.ecma && strings.has_prefix(p.src[p.i:], "(?#") {
			next := skip_comments(p.src, p.i)
			if next == p.i { return }
			p.i = next
			continue
		}
		if !p.flags.extend { return }
		switch peek(p) {
		case ' ', '\t', '\n', '\r', '\f':
			p.i += 1
		case '#':
			for !at_end(p) && peek(p) != '\n' { p.i += 1 }
		case:
			return
		}
	}
}

@(private = "file")
parse_atom :: proc(p: ^Parser) -> ^Node {
	c := peek(p)
	switch c {
	case '(':
		return parse_group(p)
	case '[':
		return parse_class(p)
	case '.':
		p.i += 1
		if p.flags.ecma { return class_node(p, LINE_TERMINATORS[:], true) }
		n := make_node(p, .Any)
		if n != nil { n.dotall = p.flags.dotall }
		return n
	case '^':
		p.i += 1
		return assert_node(p, .Begin_Line if p.flags.multiline else .Begin_Buf)
	case '$':
		p.i += 1
		return assert_node(p, .End_Line if p.flags.multiline else .End_Buf if p.flags.ecma else .Semi_End_Buf)
	case '\\':
		return parse_escape(p)
	case '*', '+', '?':
		return fail(p, "target of repeat operator is not specified")
	case '{':
		if _, _, ok := parse_interval(p); ok { return fail(p, "target of repeat operator is not specified") }
		if p.flags.ecma { return fail(p, "invalid pattern character") }
	case '}', ']':
		if p.flags.ecma { return fail(p, "invalid pattern character") }
	}
	return char_node(p, next_rune(p))
}

@(private = "file")
parse_quantifiers :: proc(p: ^Parser, atom: ^Node) -> ^Node {
	atom := atom
	quantifiers := 0
	for {
		skip_ignored(p)
		if at_end(p) { return atom }
		c := peek(p)
		lo, hi: int
		switch c {
		case '*', '+', '?':
			lo, hi = int(c == '+'), 1 if c == '?' else -1
			p.i += 1
		case '{':
			ok: bool
			if lo, hi, ok = parse_interval(p); !ok { return atom }
			if p.err != "" { return nil }
		case:
			return atom
		}
		if invalid_repeat_target(atom) { return fail(p, "target of repeat operator is invalid") }
		if quantifiers += 1; p.depth + quantifiers > MAX_PARSE_DEPTH { return fail(p, "parse depth limit over") }
		if !gate_ok() { return fail(p, MEMORY_ERROR) }
		rep := make_node(p, .Repeat, atom)
		if rep == nil { return nil }
		rep.min, rep.max, rep.greedy = lo, hi, true
		if peek(p) == '?' {
			rep.greedy = false
			p.i += 1
		} else if !p.flags.ecma && peek(p) == '+' { // also after an interval: `a{1,2}+` (PLUS_POSSESSIVE_INTERVAL)
			rep.possessive = true
			p.i += 1
		}
		if p.flags.ecma { return rep } // ECMA takes one quantifier per atom, a second one is not a repeat of the first
		if atom.kind == .Repeat && !atom.bag && !atom.possessive { reduce_nested(rep) }
		atom = rep
	}
}

@(private = "file")
Nested :: enum u8 {
	// The outer repeat becomes a repeat of the inner repeat's body, keeping simple_repeat's 0..5 ordinals.
	A    = 1, // *
	P    = 2, // +
	QQ   = 3, // ??
	AQ   = 4, // *?
	Asis, // both repeats stay as written
	Del, // the inner repeat replaces the outer one
	P_QQ, // kept as `(?:a+)??`
}

// Oniguruma's ReduceTypeTable, indexed [inner][outer] by the numbers of ? * + ?? *? +?. `(?:a+?)*` and `(?:a+?)+`
// reduce to `a*` and `a+`, as jq 1.8.2 matches them, in linear time.
@(private = "file", rodata)
REDUCE_NESTED := [6][6]Nested {
	{.Del, .A, .A, .QQ, .AQ, .Asis},
	{.Del, .Del, .Del, .P_QQ, .P_QQ, .Del},
	{.A, .A, .Del, .Asis, .P_QQ, .Del},
	{.Del, .AQ, .AQ, .Del, .AQ, .AQ},
	{.Del, .Del, .Del, .Del, .Del, .Del},
	{.Asis, .A, .P, .AQ, .AQ, .Del},
}

// Oniguruma's onig_reduce_nested_quantifier. Replaces a repeat of a repeat by the single repeat that matches the same,
// so `(?:a+)+$` backtracks as `a+$` does. Also cuts the maximum of a greedy counted repeat of `a*` or `a+` to
// max(min, 1).
@(private = "file")
reduce_nested :: proc(outer: ^Node) {
	inner := outer.kids[0]
	o, i := simple_repeat(outer), simple_repeat(inner)
	if o < 0 || i < 0 {
		if (i == 1 || i == 2) && outer.greedy && outer.max > 1 {
			outer.max = max(outer.min, 1)
		}
		return
	}
	switch r := REDUCE_NESTED[i][o]; r {
	case .Asis:
	case .Del:
		outer.kids[0] = inner.kids[0]
		outer.min, outer.max, outer.greedy = inner.min, inner.max, inner.greedy
	case .A, .P, .QQ, .AQ:
		s := int(r)
		outer.kids[0] = inner.kids[0]
		outer.min, outer.max, outer.greedy = int(s % 3 == 2), 1 if s % 3 == 0 else -1, s < 3
	case .P_QQ:
		outer.min, outer.max, outer.greedy = 0, 1, false
		inner.min, inner.max, inner.greedy = 1, -1, true
	}
}

// Oniguruma's quantifier_type_num: returns 0-5 for ? * + ?? *? +?, -1 for any other repeat.
@(private = "file")
simple_repeat :: proc "contextless" (n: ^Node) -> int {
	lazy := 0 if n.greedy else 3
	switch {
	case n.min == 0 && n.max == 1:
		return lazy
	case n.min == 0 && n.max < 0:
		return lazy + 1
	case n.min == 1 && n.max < 0:
		return lazy + 2
	}
	return -1
}

// Oniguruma's is_invalid_quantifier_target: whether `n` is an anchor, a look-around other than an atomic group, \K, or
// alternatives one of which is. A group other than `(?:...)` or a sequence is a valid target whatever it holds.
@(private = "file")
invalid_repeat_target :: proc "contextless" (n: ^Node) -> bool {
	if n.bag {
		return false
	}
	#partial switch n.kind {
	case .Assert, .Keep:
		return true
	case .Look:
		return n.look != .Atomic
	case .Alt:
		for k in n.kids {
			if invalid_repeat_target(k) {
				return true
			}
		}
	}
	return false
}

// Reads `{n}`, `{n,}` or `{n,m}` at `{` and moves past it. Anything else returns ok false, and `{` is a literal, or an
// error under ECMA. Oniguruma limits counts to MAX_REPEAT. ECMA counts have no limit, and one past an i32 is read as
// the largest i32.
@(private = "file")
parse_interval :: proc(p: ^Parser) -> (lo, hi: int, ok: bool) {
	j := p.i + 1
	digits: int
	most := int(max(i32)) if p.flags.ecma else MAX_REPEAT + 1
	lo_start := j
	if lo, digits, _ = number(p.src, &j, most); digits == 0 {
		return
	}
	lo_s := p.src[lo_start:j]
	hi = lo
	hi_s := ""
	if j < len(p.src) && p.src[j] == ',' {
		j += 1
		hi_start := j
		if hi, digits, _ = number(p.src, &j, most); digits == 0 {
			hi = -1
		} else {
			hi_s = p.src[hi_start:j]
		}
	}
	if j >= len(p.src) || p.src[j] != '}' {
		return
	}
	p.i = j + 1
	smaller := hi >= 0 && hi < lo
	if p.flags.ecma && hi_s != "" && lo == most && hi == most {
		a, b := strings.trim_left(lo_s, "0"), strings.trim_left(hi_s, "0")
		smaller = len(b) < len(a) || len(b) == len(a) && b < a
	}
	switch {
	case !p.flags.ecma && (lo > MAX_REPEAT || hi > MAX_REPEAT):
		fail(p, "too big number for repeat range")
	case smaller:
		fail(p, "upper is smaller than lower in repeat range")
	}
	return lo, hi, true
}
