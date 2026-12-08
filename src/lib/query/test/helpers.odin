package query_test

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/query"

// Format-free mock formats over a JSON-like text, built and scanned through `build`, and the heap the tests share.
//
// Mock grammar:
//   value   := facts? (object | array | string | bytes | number | "true" | "false" | "null") inline?
//   object  := "{" (member ("," member)*)? facts? "}"
//   member  := facts? string ":" value
//   array   := "[" (value ("," value)*)? facts? "]"
//   string  := '"' ... '"' with RFC 8259 escapes, which mark it `SPELLING_DECODE`
//   bytes   := 'b"' hex '"', decoded by the format, or 'r"' ... '"', whose bytes are its value
//   number  := RFC 8259 number, spelled as the JSON walk spells it
//   facts   := ("/*" ... "*/" -> .Comment | "@" ident -> .Tag | "&" ident -> .Anchor | "%" ident -> .Directive
//               | "*" ident -> .Alias | "?" ident -> .Instruction | "$" ident -> .Doctype | "!" ... "!" -> .Comment_Foot
//               | "|" ... "|" -> .Instruction_Foot | "#" digits -> .Tag_Number | "~" ident "=\"" ... "\"" -> .Attribute
//               | "^" ident -> .Namespace, one of `html`, `svg` or `math`)
//   inline  := "//" [^\n]* -> .Comment_Inline
// A key `"#text"` is a text key, as a markup read gives an element's text among its children.

@(rodata)
MOCK_RULES := tape.Rules {
	format  = "mock",
	details = {{}, {"bad_syntax", "Bad mock syntax"}},
}

MOCK_FACTS :: tape.COMMENTS + {.Tag, .Tag_Number, .Anchor, .Alias, .Directive, .Instruction, .Instruction_Foot, .Doctype}

// The JSON-like text: duplicate keys resolve to the last, as JSON's do.
@(rodata)
MOCK := tape.Format {
	name      = "mock",
	id        = tape.Format_Id(200),
	facts     = MOCK_FACTS,
	caps      = {.Rewalk, .Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	number    = mock_number,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

// A markup-like text: it reads attributes and namespaces, and a repeated member name reads as one array in document
// order.
@(rodata)
MOCK_MARKUP := tape.Format {
	name      = "mock-markup",
	id        = tape.Format_Id(201),
	facts     = MOCK_FACTS + {.Attribute, .Namespace},
	caps      = {.Rewalk},
	dups      = .Group,
	bounds    = mock_bounds,
	decode    = mock_decode,
	number    = mock_number,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

// A binary-like text, whose numbers all go through `Format.number`.
@(rodata)
MOCK_BINARY := tape.Format {
	name      = "mock-binary",
	id        = tape.Format_Id(202),
	facts     = MOCK_FACTS,
	caps      = {.Rewalk, .Binary},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	number    = mock_number,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

// The kind bit a bytes token's spelling holds when the format decodes its hex text.
@(private)
BYTES_HEX :: u16(1 << 12)

@(private)
mock_bounds :: proc "contextless" (_: []u8, t: tape.Token) -> (head, tail: u8) {
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

@(private)
mock_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	return int(t.n)
}

@(private)
mock_hex :: proc "contextless" (c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9':
		return c - '0', true
	case 'a' ..= 'f':
		return c - 'a' + 10, true
	case 'A' ..= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

@(private)
mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	raw := src[t.lo:][:t.n]
	if len(buf) < len(raw) {
		return "", false
	}
	if t.kind == .Bytes {
		if len(raw) % 2 != 0 {
			return "", false
		}
		for i := 0; i < len(raw); i += 2 {
			hi, ok1 := mock_hex(raw[i])
			lo, ok2 := mock_hex(raw[i + 1])
			if !ok1 || !ok2 {
				return "", false
			}
			buf[i / 2] = hi << 4 | lo
		}
		return string(buf[:len(raw) / 2]), true
	}
	out := 0
	for i := 0; i < len(raw); {
		if raw[i] != '\\' {
			buf[out] = raw[i]
			out += 1
			i += 1
			continue
		}
		r, n := spell.string_escape(([^]u8)(raw_data(raw))[i:], len(raw) - i)
		if n == 0 {
			return "", false
		}
		bytes, w := utf8.encode_rune(r)
		copy(buf[out:], bytes[:w])
		out += w
		i += n
	}
	return string(buf[:out]), true
}

// A number's value, or a tag number's past its `#`.
@(private)
mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	lo := t.lo + 1 if t.role == .Tag_Number else t.lo
	num, _ := spell.number_strict(src, lo, t.lo + u64(t.n))
	return num
}

// The decoded text of key `t`, in `buf` when it holds an escape.
@(private)
mock_key_text :: proc "contextless" (src: []u8, t: tape.Token, buf: []u8) -> ([]u8, bool) {
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return src[t.lo:][:t.n], true
	}
	s, ok := mock_decode(src, t, buf, nil)
	return transmute([]u8)s, ok
}

@(private)
mock_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	a_buf, b_buf: [MOCK_KEY_ROOM]u8
	return string(mock_key_or_trap(src, t, a_buf[:])) == string(mock_key_or_trap(other, o, b_buf[:]))
}

// The most bytes a decoded mock key holds when it has an escape. A longer one traps rather than compare or hash wrong.
@(private)
MOCK_KEY_ROOM :: 4096

@(private)
mock_key_or_trap :: proc "contextless" (src: []u8, t: tape.Token, buf: []u8) -> []u8 {
	text, ok := mock_key_text(src, t, buf)
	if !ok {
		intrinsics.trap()
	}
	return text
}

@(private)
mock_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	buf: [MOCK_KEY_ROOM]u8
	return tape.text_hash(mock_key_or_trap(src, t, buf[:]))
}

@(private)
mock_bound :: proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 2
}

// ---------------------------------------------------------------------------
// Walk
// ---------------------------------------------------------------------------

@(private)
Mock_Parser :: struct($H: typeid) {
	src:        []u8,
	pos, end:   u64,
	h:          ^H,
	regs:       ^hook.Regs,
	depth:      u64,
	max_depth:  u64,
	steps_left: u64,
	nest:       hook.Nest,
	nest_open:  int,
	res:        hook.Walk_Result,
}

@(private)
mock_ws :: proc "contextless" (p: ^Mock_Parser($H)) {
	for p.pos < p.end && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t' || p.src[p.pos] == '\n' || p.src[p.pos] == '\r') {
		p.pos += 1
	}
}

@(private)
mock_fail :: proc "contextless" (p: ^Mock_Parser($H), kind: tape.Fault_Kind) -> bool {
	p.res = hook.walk_result(p.pos, u8(kind))
	return false
}

@(private)
mock_stop :: proc "contextless" (p: ^Mock_Parser($H), t: tape.Token) -> bool {
	p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
	return false
}

// Gives `t` to the hook, honouring the skip, rest, pass and keep regions the hook's actions open.
@(private)
mock_emit :: proc "contextless" (
	p: ^Mock_Parser($H),
	t: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	act: hook.Action
	if p.nest != .None {
		switch p.nest {
		case .None:
		case .Rest:
			return true
		case .Pass:
			if t.role > .Key {
				if p.nest_open == 0 {
					if p.regs^, act = on(p.h, p.regs^, t); act == .Stop {
						return mock_stop(p, t)
					}
				}
				return true
			}
			if t.kind == .End {
				p.nest_open -= 1
			} else if opens {
				p.nest_open += 1
			}
			if p.nest_open == 0 {
				p.nest = .None
			}
			return true
		case .Skip, .Keep, .Keep_Stubs:
			if t.kind == .End && p.nest_open == 0 {
				when .Keeps in C {
					prev := p.nest
					p.nest = .None
					if prev != .Skip && !mock_keep_emit(p, t, prev == .Keep_Stubs) {
						return false
					}
				} else {
					p.nest = .None
				}
				if p.regs^, act = on(p.h, p.regs^, t); act == .Stop {
					return mock_stop(p, t)
				}
				return true
			}
			if t.kind == .End {
				p.nest_open -= 1
			} else if opens {
				p.nest_open += 1
			}
			when .Keeps in C {
				if p.nest != .Skip {
					return mock_keep_emit(p, t, p.nest == .Keep_Stubs)
				}
			}
			return true
		}
	}
	when .Levels in C {
		if opens && int(p.regs.c) >= hook.levels_held(p.h) && !hook.levels_grow(p.h, int(p.regs.c) + 1, p.regs, t.lo) {
			return mock_stop(p, t)
		}
	}
	when .Rooms in C {
		if t.role <= .Key && t.kind != .End && uintptr(p.regs.a) >= hook.rooms_end(p.h) && !hook.rooms_grow(p.h, p.regs, t.lo) {
			return mock_stop(p, t)
		}
	}
	p.regs^, act = on(p.h, p.regs^, t)
	#partial switch act {
	case .Stop:
		return mock_stop(p, t)
	case .Skip:
		when .Skips in C {
			if opens {
				p.nest, p.nest_open = .Skip, 0
			} else if t.role == .Key {
				p.nest, p.nest_open = .Pass, 0
			}
		}
	case .Rest:
		when .Skips in C {
			if opens {
				p.nest, p.nest_open = .Rest, 0
			}
		}
	case .Keep, .Keep_Stubs:
		when .Keeps in C {
			if opens {
				stubs := act == .Keep_Stubs
				p.nest, p.nest_open = .Keep_Stubs if stubs else .Keep, 0
				return mock_keep_emit(p, t, stubs)
			}
		}
	}
	return true
}

@(private)
mock_keep_emit :: proc "contextless" (p: ^Mock_Parser($H), t: tape.Token, stubs: bool) -> bool {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	inner := (^Inner)(hook.keeps_inner(p.h))
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	when .Levels in IC {
		if opens && int(p.regs.c) >= hook.levels_held(inner) && !hook.levels_grow(inner, int(p.regs.c) + 1, p.regs, t.lo) {
			return mock_stop(p, t)
		}
	}
	when .Rooms in IC {
		if t.role <= .Key && t.kind != .End && uintptr(p.regs.a) >= hook.rooms_end(inner) && !hook.rooms_grow(inner, p.regs, t.lo) {
			return mock_stop(p, t)
		}
	}
	act: hook.Action
	if stubs {
		p.regs^, act = hook.keeps_give(p.h, p.regs^, t, true)
	} else {
		p.regs^, act = hook.keeps_give(p.h, p.regs^, t, false)
	}
	return act != .Stop || mock_stop(p, t)
}

@(private)
mock_is_ident :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == ':'
}

@(private)
mock_ident :: proc "contextless" (p: ^Mock_Parser($H)) -> (lo: u64) {
	lo = p.pos
	for p.pos < p.end && mock_is_ident(p.src[p.pos]) {
		p.pos += 1
	}
	return
}

@(private)
mock_facts :: proc "contextless" (p: ^Mock_Parser($H), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> bool {
	for {
		mock_ws(p)
		if p.pos >= p.end {
			return true
		}
		tok: tape.Token
		switch c := p.src[p.pos]; c {
		case '/':
			if p.pos + 1 >= p.end || p.src[p.pos + 1] != '*' {
				return true
			}
			lo := p.pos
			p.pos += 2
			for p.pos + 1 < p.end && !(p.src[p.pos] == '*' && p.src[p.pos + 1] == '/') {
				p.pos += 1
			}
			if p.pos + 1 >= p.end {
				return mock_fail(p, .Truncated)
			}
			p.pos += 2
			tok = {lo = lo, n = u32(p.pos - lo), kind = .Plain, role = .Comment, spelling = tape.fact_spelling(2, 2)}
		case '@', '&', '%', '*', '?', '$':
			p.pos += 1
			lo := mock_ident(p)
			role := tape.Role.Tag if c == '@' else .Anchor if c == '&' else .Directive if c == '%' else .Alias if c == '*' else .Instruction if c == '?' else .Doctype
			tok = {lo = lo, n = u32(p.pos - lo), kind = .Plain, role = role}
		case '#':
			lo := p.pos
			p.pos += 1
			for p.pos < p.end && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
				p.pos += 1
			}
			tok = {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Tag_Number}
		case '~':
			p.pos += 1
			lo := mock_ident(p)
			name_n := int(p.pos - lo)
			if p.pos + 1 >= p.end || p.src[p.pos] != '=' || p.src[p.pos + 1] != '"' {
				return mock_fail(p, .Bad_Char)
			}
			marks: tape.Fact_Marks
			for p.pos += 2; p.pos < p.end && p.src[p.pos] != '"'; p.pos += 1 {
				if p.src[p.pos] == '\\' {
					marks += {.Decodes}
					p.pos += 1
				}
			}
			if p.pos >= p.end {
				return mock_fail(p, .Truncated)
			}
			p.pos += 1
			tok, _ = tape.attribute_token(lo, u32(p.pos - lo), name_n, marks)
		case '^':
			p.pos += 1
			lo := mock_ident(p)
			name := string(p.src[lo:p.pos])
			ns := tape.Known_Namespace.Svg if name == "svg" else .Mathml if name == "math" else .Html
			tok = {lo = lo, role = .Namespace, spelling = u16(ns)}
		case '!', '|':
			p.pos += 1
			lo := p.pos
			for p.pos < p.end && p.src[p.pos] != c {
				p.pos += 1
			}
			if p.pos >= p.end {
				return mock_fail(p, .Truncated)
			}
			tok = {lo = lo, n = u32(p.pos - lo), kind = .Plain, role = .Comment_Foot if c == '!' else .Instruction_Foot}
			p.pos += 1
		case:
			return true
		}
		if !mock_emit(p, tok, on) {
			return false
		}
	}
}

@(private)
mock_inline_comment :: proc "contextless" (p: ^Mock_Parser($H), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> bool {
	for p.pos < p.end && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
		p.pos += 1
	}
	if p.pos + 1 >= p.end || p.src[p.pos] != '/' || p.src[p.pos + 1] != '/' {
		return true
	}
	lo := p.pos
	for p.pos < p.end && p.src[p.pos] != '\n' {
		p.pos += 1
	}
	return mock_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Plain, role = .Comment_Inline, spelling = tape.fact_spelling(2, 0)}, on)
}

// The string at `p.pos`, of `kind` `.String` or `.Bytes` past a `b` or `r` lead.
@(private)
mock_string :: proc "contextless" (p: ^Mock_Parser($H), role: tape.Role, kind := tape.Kind.String) -> (tape.Token, bool) {
	if p.pos >= p.end || p.src[p.pos] != '"' {
		return {}, mock_fail(p, .Bad_Char)
	}
	p.pos += 1
	lo := p.pos
	spelling := tape.SPELLING_QUOTED
	for p.pos < p.end && p.src[p.pos] != '"' {
		if p.src[p.pos] == '\\' {
			spelling |= tape.SPELLING_DECODE
			p.pos += 1
		}
		p.pos += 1
	}
	if p.pos >= p.end {
		return {}, mock_fail(p, .Truncated)
	}
	t := tape.Token{lo = lo, n = u32(p.pos - lo), kind = kind, role = role, spelling = spelling}
	p.pos += 1
	if role == .Key && string(p.src[lo:][:t.n]) == "#text" {
		t.spelling |= tape.SPELLING_TEXT_KEY
	}
	return t, true
}

@(private)
mock_word :: proc "contextless" (p: ^Mock_Parser($H), word: string, kind: tape.Kind, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> bool {
	if p.pos + u64(len(word)) > p.end || string(p.src[p.pos:][:len(word)]) != word {
		return mock_fail(p, .Bad_Char)
	}
	t := tape.Token{lo = p.pos, n = u32(len(word)), kind = kind, role = .Value}
	p.pos += u64(len(word))
	return mock_emit(p, t, on) && mock_inline_comment(p, on)
}

@(private)
mock_container :: proc "contextless" (p: ^Mock_Parser($H), kind: tape.Kind, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> bool {
	if p.depth >= p.max_depth {
		p.res = hook.walk_result(p.pos, hook.WALK_TOO_DEEP)
		return false
	}
	if p.steps_left == 0 {
		p.res = hook.walk_result(p.pos, hook.WALK_STEPS)
		return false
	}
	p.steps_left -= 1
	close := u8('}' if kind == .Object else ']')
	if !mock_emit(p, {lo = p.pos, n = 1, kind = kind, role = .Value}, on) {
		return false
	}
	p.pos += 1
	p.depth += 1
	for first := true; ; first = false {
		if !mock_facts(p, on) {
			return false
		}
		if p.pos >= p.end {
			return mock_fail(p, .Truncated)
		}
		if p.src[p.pos] == close {
			break
		}
		if !first {
			if p.src[p.pos] != ',' {
				return mock_fail(p, .Bad_Char)
			}
			p.pos += 1
			if !mock_facts(p, on) {
				return false
			}
		}
		if kind == .Object {
			key, ok := mock_string(p, .Key)
			if !ok || !mock_emit(p, key, on) {
				return false
			}
			mock_ws(p)
			if p.pos >= p.end || p.src[p.pos] != ':' {
				return mock_fail(p, .Bad_Char)
			}
			p.pos += 1
		}
		if !mock_value(p, on) {
			return false
		}
	}
	p.depth -= 1
	if !mock_emit(p, {lo = p.pos, n = 1, kind = .End, role = .Value}, on) {
		return false
	}
	p.pos += 1
	return mock_inline_comment(p, on)
}

@(private)
mock_value :: proc "contextless" (p: ^Mock_Parser($H), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> bool #no_bounds_check {
	if !mock_facts(p, on) {
		return false
	}
	if p.pos >= p.end {
		return mock_fail(p, .Truncated)
	}
	switch p.src[p.pos] {
	case '{':
		return mock_container(p, .Object, on)
	case '[':
		return mock_container(p, .Array, on)
	case '"':
		t, ok := mock_string(p, .Value)
		return ok && mock_emit(p, t, on) && mock_inline_comment(p, on)
	case 'b', 'r':
		hex := p.src[p.pos] == 'b'
		p.pos += 1
		t, ok := mock_string(p, .Value, .Bytes)
		t.spelling = tape.SPELLING_QUOTED | (tape.SPELLING_DECODE | BYTES_HEX if hex else 0)
		return ok && mock_emit(p, t, on) && mock_inline_comment(p, on)
	case 't':
		return mock_word(p, "true", .True, on)
	case 'f':
		return mock_word(p, "false", .False, on)
	case 'n':
		return mock_word(p, "null", .Null, on)
	case '-', '0' ..= '9':
		base := ([^]u8)(raw_data(p.src))
		q, spelling, fault := tape.number_scan(base[p.pos:], base[p.end:], true, false)
		if fault != .None {
			return mock_fail(p, fault)
		}
		lo := p.pos
		p.pos = u64(uintptr(q) - uintptr(base))
		return mock_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value, spelling = u16(spelling)}, on) && mock_inline_comment(p, on)
	}
	return mock_fail(p, .Bad_Char)
}

@(private)
mock_run :: proc "contextless" (src: []u8, opts: tape.Options, h: ^$H, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (u64, tape.Error, bool) {
	p := Mock_Parser(H) {
		src        = src,
		end        = u64(len(src)),
		h          = h,
		regs       = regs,
		max_depth  = tape.read_depth(opts),
		steps_left = opts.budget.steps if opts.budget.steps != 0 else max(u64),
	}
	if !mock_value(&p, on) {
		at, err, _ := hook.walk_error(p.res, &MOCK_RULES)
		return at, err, false
	}
	root_close := p.pos
	if !mock_facts(&p, on) {
		at, err, _ := hook.walk_error(p.res, &MOCK_RULES)
		return at, err, false
	}
	if p.pos < p.end {
		return p.pos, tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}, false
	}
	return root_close, nil, false
}

@(private)
mock_walk_build :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return mock_run(src, opts, h, regs, build.builder_hook_facts)
}

@(private)
mock_walk_scan :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return mock_run(src, opts, h, regs, build.scanner_hook)
}

@(private)
mock_scan_rewalk :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, lo: u64) -> hook.Walk_Result {
	p := Mock_Parser(build.Scanner) {
		src        = h.b.doc.src,
		pos        = lo,
		end        = u64(len(h.b.doc.src)),
		h          = h,
		regs       = regs,
		max_depth  = tape.DEFAULT_DEPTH,
		steps_left = max(u64),
	}
	if !mock_value(&p, build.scanner_hook) {
		return p.res
	}
	return hook.walk_result(p.pos, 0)
}

// Builds the document of `text` as `format` reads it, `MOCK` when nil, keeping every fact.
build_text :: proc(text: string, format: ^tape.Format = nil, opts := tape.Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	return build.read_build(transmute([]u8)text, format if format != nil else &MOCK, &MOCK_RULES, opts, allocator, mock_bound, mock_walk_build, build.builder_finish_dups, reserve = false)
}

// Scans `text` as `format` reads it, `MOCK` when nil, for the paths of `demand`.
scan_text :: proc(text: string, demand: ^tape.Demand, format: ^tape.Format = nil, read := tape.Read_Options{}, opts := tape.Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	return build.read_scan(transmute([]u8)text, demand, format if format != nil else &MOCK, read, opts, allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
}

// A tabular document with one table at the root, as a header-named tabular read gives: `headers` name the cells of every
// row of `rows`, and the rows hold their cells without key nodes.
table_text :: proc(headers: []string, rows: [][]string, allocator := context.allocator) -> (doc: tape.Document, err: tape.Error) {
	src := make([dynamic]u8, context.temp_allocator)
	nodes := make([dynamic]tape.Node, context.temp_allocator)
	put :: proc(src: ^[dynamic]u8, text: string) -> (lo: u64, n: u32) {
		lo = u64(len(src))
		append(src, ..transmute([]u8)text)
		return lo, u32(len(text))
	}
	append(&nodes, tape.Node{lo = 0, kind = .Array, role = .Value, spelling = u16(len(rows))})
	for row in rows {
		first := len(nodes)
		append(&nodes, tape.Node{lo = u64(len(src)), kind = .Object, role = .Value, spelling = u16(len(row))})
		for cell in row {
			lo, n := put(&src, cell)
			append(&nodes, tape.Node{lo = lo, n = n, kind = .Plain, role = .Value})
		}
		nodes[first].n = u32(len(nodes) - first)
	}
	nodes[0].n = u32(len(nodes))
	keys := make([]tape.Node, len(headers), context.temp_allocator)
	for name, i in headers {
		lo, n := put(&src, name)
		keys[i] = {lo = lo, n = n, kind = .Plain, role = .Key}
	}
	tables := [1]tape.Table{{node = tape.ROOT, keys_n = u32(len(keys)), first_row = 1, unique_keys = true}}
	ext := tape.ext_make({format = tape.Tabular_Ext{tables = tables[:], keys = keys}}, allocator) or_return
	return tape.Document {
			src = slice.clone(src[:], allocator) or_return,
			nodes = slice.clone(nodes[:], allocator) or_return,
			flags = {.Owns_Src},
			format = &MOCK,
			ext = ext,
			allocator = allocator,
		},
		nil
}

// ---------------------------------------------------------------------------
// Heap and values
// ---------------------------------------------------------------------------

// A heap over a tracking allocator, which `heap_done` checks gave back every block.
@(private)
Test_Heap :: struct {
	h:     query.Heap,
	track: mem.Tracking_Allocator,
}

@(private)
heap_start :: proc(x: ^Test_Heap) {
	mem.tracking_allocator_init(&x.track, context.allocator)
	query.heap_init(&x.h, mem.tracking_allocator(&x.track))
}

@(private)
heap_done :: proc(t: ^testing.T, x: ^Test_Heap, loc := #caller_location) {
	query.heap_destroy(&x.h)
	testing.expectf(t, len(x.track.allocation_map) == 0, "%d blocks not given back", len(x.track.allocation_map), loc = loc)
	mem.tracking_allocator_destroy(&x.track)
}

// The value of the document `text` reads as in `format`, which the heap owns.
@(private)
read_text :: proc(t: ^testing.T, h: ^query.Heap, text: string, format: ^tape.Format = nil, loc := #caller_location) -> query.Value {
	doc, err := build_text(text, format, allocator = h.allocator)
	testing.expectf(t, err == nil, "%s does not read: %v", text, err, loc = loc)
	v, s := query.document_value(h, doc, true)
	testing.expect(t, s == .Ok, loc = loc)
	return v
}

@(private)
as_json :: proc(h: ^query.Heap, v: query.Value, opts := query.Json_Options{}) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	if query.write_json(h, &out, v, opts) != .Ok {
		query.clear_error(h)
		return "<write_json failed>"
	}
	return string(out[:])
}
