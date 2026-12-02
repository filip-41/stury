package build_test

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Format-free mock format descriptors, a tiny JSON-like token walker (with optional fact syntax), and test helpers.
//
// Mock grammar:
//   value   := facts? (object | array | string | number | "true" | "false" | "null") inline_fact?
//   object  := "{" (member ("," member)*)? facts? "}"
//   member  := facts? string ":" value
//   array   := "[" (value ("," value)*)? facts? "]"
//   string  := '"' ... '"' | "'" ... "'" (a single-quoted text's spelling holds `.Single`, for a `.Styles` document)
//   facts   := ("/*" ... "*/" -> .Comment | "@" ident -> .Tag | "&" ident -> .Anchor | "%" ident -> .Directive | "!" ident "!" -> .Comment_Foot
//               | "*" ident -> .Alias | "?" ident -> .Instruction | "$" ident -> .Doctype | "|" ident "|" -> .Instruction_Foot
//               | "#" digits -> .Tag_Number | "~" ident "=\"" ... "\"" -> .Attribute | "^" ident -> .Namespace)
//   An attribute's value decodes when it holds `\`, carries the first format mark when it holds `^`, and its name
//   decodes when it holds an upper case letter. A namespace is `html`, `svg` or `math`.
//   inline  := "//" [^\n]* -> .Comment_Inline

@(rodata)
MOCK_RULES := tape.Rules {
	format  = "mock",
	details = {
		{},
		{"bad_syntax", "Bad mock syntax"},
	},
}

mock_bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	_ = src
	if t.kind == .String && t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

mock_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

mock_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	return tape.text_hash(src[t.lo:][:t.n])
}

mock_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	_ = src
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	n := int(t.n)
	if len(buf) < n {
		return "", false
	}
	copy(buf[:n], src[t.lo:][:n])
	return string(buf[:n]), true
}

// A number's decimal digits, or a tag number's past its `#`.
mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	lo := t.lo + 1 if t.role == .Tag_Number else t.lo
	v: u64
	for b in src[lo:t.lo + u64(t.n)] {
		v = v * 10 + u64(b - '0')
	}
	return {bits = v, kind = .Uint if v > u64(max(i64)) else .Int}
}

@(rodata)
MOCK_FMT := tape.Format {
	name      = "mock",
	id        = tape.Format_Id(100),
	facts     = {.Comment, .Comment_Inline, .Comment_Foot, .Tag, .Tag_Number, .Anchor, .Directive},
	caps      = {.Rewalk},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	number    = mock_number,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

@(rodata)
MOCK_NO_REWALK_FMT := tape.Format {
	name      = "mock_no_rewalk",
	id        = tape.Format_Id(101),
	facts     = {.Comment, .Comment_Inline, .Comment_Foot, .Tag, .Anchor, .Directive},
	caps      = {},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

@(rodata)
MOCK_NAMES_AHEAD_FMT := tape.Format {
	name      = "mock_names_ahead",
	id        = tape.Format_Id(102),
	facts     = {.Comment},
	caps      = {.Names_Ahead},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

mock_bound :: proc "contextless" (src: []u8, depth: u64) -> u64 {
	_ = depth
	return u64(len(src)) + 2
}

mock_respell :: proc "contextless" (src: []u8, lo, hi: u64) -> u16 {
	_ = src
	return u16(min(hi - lo, 15)) | 0x0100
}

// Extract raw source text of a node (or span answer).
node_text_raw :: proc(doc: ^tape.Document, idx: tape.Node_Index) -> string {
	n := doc.nodes[idx]
	return string(doc.src[n.lo:][:n.n])
}

span_text_raw :: proc(src: []u8, a: tape.Span_Answer) -> string {
	return string(src[a.lo:a.hi])
}

// Generic mock parser state that drives any hook implementing `hook.Protocol`.
Mock_Parser :: struct($H: typeid) {
	src:         []u8,
	pos:         u64,
	end:         u64,
	h:           ^H,
	regs:        ^hook.Regs,
	depth:       u64,
	max_depth:   u64,
	steps_left:  u64,
	nest:        hook.Nest,
	nest_open:   int,
	stopped:     bool,
	res:         hook.Walk_Result,
}

mock_ws :: proc "contextless" (p: ^Mock_Parser($H)) {
	for p.pos < p.end {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			p.pos += 1
		} else {
			break
		}
	}
}

mock_emit :: proc "contextless" (
	p: ^Mock_Parser($H),
	t: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)

	// Inside a nested Skip/Rest/Keep/Keep_Stubs/Pass region.
	if p.nest != .None {
		if p.nest == .Rest {
			return true
		}
		if p.nest == .Pass {
			if t.role > .Key {
				if p.nest_open == 0 {
					act: hook.Action
					p.regs^, act = on(p.h, p.regs^, t)
					if act == .Stop {
						p.stopped = true
						p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
						return false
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
		}
		if t.kind == .End {
			if p.nest_open == 0 {
				when .Keeps in C {
					prev_nest := p.nest
					p.nest = .None
					if prev_nest == .Keep || prev_nest == .Keep_Stubs {
						if !mock_keep_emit(p, t, prev_nest == .Keep_Stubs) {
							return false
						}
					}
				} else {
					p.nest = .None
				}
				act: hook.Action
				p.regs^, act = on(p.h, p.regs^, t)
				if act == .Stop {
					p.stopped = true
					p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
					return false
				}
				return true
			}
			p.nest_open -= 1
		} else if opens {
			p.nest_open += 1
		}
		when .Keeps in C {
			if p.nest == .Keep || p.nest == .Keep_Stubs {
				return mock_keep_emit(p, t, p.nest == .Keep_Stubs)
			}
		}
		return true
	}

	// Ensure hook stack and room capacities before delivering to a `.Levels` / `.Rooms` hook.
	when .Levels in C {
		if opens && int(p.regs.c) >= hook.levels_held(p.h) {
			if !hook.levels_grow(p.h, int(p.regs.c) + 1, p.regs, t.lo) {
				p.stopped = true
				p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
				return false
			}
		}
	}
	when .Rooms in C {
		if t.role <= .Key && t.kind != .End && uintptr(p.regs.a) >= hook.rooms_end(p.h) {
			if !hook.rooms_grow(p.h, p.regs, t.lo) {
				p.stopped = true
				p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
				return false
			}
		}
	}

	act: hook.Action
	p.regs^, act = on(p.h, p.regs^, t)
	switch act {
	case .Next:
		return true
	case .Stop:
		p.stopped = true
		p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
		return false
	case .Skip:
		when .Skips in C {
			if opens {
				p.nest = .Skip
				p.nest_open = 0
			} else if t.role == .Key {
				p.nest = .Pass
				p.nest_open = 0
			}
		}
		return true
	case .Rest:
		when .Skips in C {
			if opens {
				p.nest = .Rest
				p.nest_open = 0
			}
		}
		return true
	case .Keep, .Keep_Stubs:
		when .Keeps in C {
			if opens {
				stubs := act == .Keep_Stubs
				p.nest = .Keep_Stubs if stubs else .Keep
				p.nest_open = 0
				return mock_keep_emit(p, t, stubs)
			}
		}
		return true
	case .Grow:
		return true
	}
	return true
}

mock_keep_emit :: proc "contextless" (p: ^Mock_Parser($H), t: tape.Token, stubs: bool) -> bool {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	inner := (^Inner)(hook.keeps_inner(p.h))
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	when .Levels in IC {
		if opens && int(p.regs.c) >= hook.levels_held(inner) {
			if !hook.levels_grow(inner, int(p.regs.c) + 1, p.regs, t.lo) {
				p.stopped = true
				p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
				return false
			}
		}
	}
	when .Rooms in IC {
		if t.role <= .Key && t.kind != .End && uintptr(p.regs.a) >= hook.rooms_end(inner) {
			if !hook.rooms_grow(inner, p.regs, t.lo) {
				p.stopped = true
				p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
				return false
			}
		}
	}
	act: hook.Action
	if stubs {
		p.regs^, act = hook.keeps_give(p.h, p.regs^, t, true)
	} else {
		p.regs^, act = hook.keeps_give(p.h, p.regs^, t, false)
	}
	if act == .Stop {
		p.stopped = true
		p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
		return false
	}
	return true
}

mock_facts :: proc "contextless" (
	p: ^Mock_Parser($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	for {
		mock_ws(p)
		if p.pos >= p.end {
			return true
		}
		c := p.src[p.pos]
		if c == '/' && p.pos + 1 < p.end && p.src[p.pos + 1] == '*' {
			lo := p.pos + 2
			p.pos += 2
			for p.pos + 1 < p.end && !(p.src[p.pos] == '*' && p.src[p.pos + 1] == '/') {
				p.pos += 1
			}
			if p.pos + 1 >= p.end {
				p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Truncated))
				return false
			}
			tok := tape.Token{lo = lo, n = u32(p.pos - lo), kind = .Plain, role = .Comment}
			p.pos += 2
			if !mock_emit(p, tok, on) {
				return false
			}
			continue
		}
		if c == '@' || c == '&' || c == '%' || c == '*' || c == '?' || c == '$' {
			role: tape.Role
			switch c {
			case '@':
				role = .Tag
			case '&':
				role = .Anchor
			case '%':
				role = .Directive
			case '*':
				role = .Alias
			case '?':
				role = .Instruction
			case:
				role = .Doctype
			}
			p.pos += 1
			lo := p.pos
			for p.pos < p.end && mock_is_ident(p.src[p.pos]) {
				p.pos += 1
			}
			tok := tape.Token{lo = lo, n = u32(p.pos - lo), kind = .Plain, role = role}
			if !mock_emit(p, tok, on) {
				return false
			}
			continue
		}
		if c == '#' {
			lo := p.pos
			p.pos += 1
			for p.pos < p.end && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
				p.pos += 1
			}
			if !mock_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Tag_Number}, on) {
				return false
			}
			continue
		}
		if c == '~' {
			p.pos += 1
			lo := p.pos
			marks: tape.Fact_Marks
			for p.pos < p.end && mock_is_ident(p.src[p.pos]) {
				if p.src[p.pos] >= 'A' && p.src[p.pos] <= 'Z' {
					marks += {.Name_Decodes}
				}
				p.pos += 1
			}
			name_n := int(p.pos - lo)
			if p.pos + 1 >= p.end || p.src[p.pos] != '=' || p.src[p.pos + 1] != '"' {
				p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Bad_Char))
				return false
			}
			for p.pos += 2; p.pos < p.end && p.src[p.pos] != '"'; p.pos += 1 {
				switch p.src[p.pos] {
				case '\\':
					marks += {.Decodes}
				case '^':
					marks = transmute(tape.Fact_Marks)(transmute(u8)marks | 0x10)
				}
			}
			if p.pos >= p.end {
				p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Truncated))
				return false
			}
			p.pos += 1
			tok, _ := tape.attribute_token(lo, u32(p.pos - lo), name_n, marks)
			if !mock_emit(p, tok, on) {
				return false
			}
			continue
		}
		if c == '^' {
			p.pos += 1
			lo := p.pos
			for p.pos < p.end && mock_is_ident(p.src[p.pos]) {
				p.pos += 1
			}
			ns := tape.Known_Namespace.Svg if string(p.src[lo:p.pos]) == "svg" else .Mathml if string(p.src[lo:p.pos]) == "math" else .Html
			if !mock_emit(p, {lo = lo, role = .Namespace, spelling = u16(ns)}, on) {
				return false
			}
			continue
		}
		if c == '!' || c == '|' {
			p.pos += 1
			lo := p.pos
			for p.pos < p.end && p.src[p.pos] != c {
				p.pos += 1
			}
			if p.pos >= p.end {
				p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Truncated))
				return false
			}
			tok := tape.Token{lo = lo, n = u32(p.pos - lo), kind = .Plain, role = .Comment_Foot if c == '!' else .Instruction_Foot}
			p.pos += 1
			if !mock_emit(p, tok, on) {
				return false
			}
			continue
		}
		return true
	}
}

mock_inline_comment :: proc "contextless" (
	p: ^Mock_Parser($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	for p.pos < p.end && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
		p.pos += 1
	}
	if p.pos + 1 < p.end && p.src[p.pos] == '/' && p.src[p.pos + 1] == '/' {
		p.pos += 2
		lo := p.pos
		for p.pos < p.end && p.src[p.pos] != '\n' {
			p.pos += 1
		}
		tok := tape.Token{lo = lo, n = u32(p.pos - lo), kind = .Plain, role = .Comment_Inline}
		return mock_emit(p, tok, on)
	}
	return true
}

mock_is_ident :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

mock_parse_string :: proc "contextless" (p: ^Mock_Parser($H), role: tape.Role) -> (tape.Token, bool) {
	if p.pos >= p.end || p.src[p.pos] != '"' && p.src[p.pos] != '\'' {
		p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Bad_Char))
		return {}, false
	}
	quote := p.src[p.pos]
	p.pos += 1
	lo := p.pos
	for p.pos < p.end && p.src[p.pos] != quote {
		p.pos += 1
	}
	if p.pos >= p.end {
		p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Truncated))
		return {}, false
	}
	n := u32(p.pos - lo)
	p.pos += 1
	style := tape.text_style_bits(.Single) if quote == '\'' else 0
	return tape.Token{lo = lo, n = n, kind = .String, role = role, spelling = tape.SPELLING_QUOTED | style}, true
}

mock_parse_value :: proc "contextless" (
	p: ^Mock_Parser($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	if !mock_facts(p, on) {
		return false
	}
	if p.pos >= p.end {
		p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Truncated))
		return false
	}
	c := p.src[p.pos]
	switch c {
	case '{':
		if p.depth >= p.max_depth {
			p.res = hook.walk_result(p.pos, hook.WALK_TOO_DEEP)
			return false
		}
		if p.steps_left == 0 {
			p.res = hook.walk_result(p.pos, hook.WALK_STEPS)
			return false
		}
		p.steps_left -= 1
		open_lo := p.pos
		p.pos += 1
		p.depth += 1
		if !mock_emit(p, {lo = open_lo, n = 1, kind = .Object, role = .Value}, on) {
			return false
		}
		if !mock_facts(p, on) {
			return false
		}
		if p.pos < p.end && p.src[p.pos] == '}' {
			close_lo := p.pos
			p.pos += 1
			p.depth -= 1
			if !mock_emit(p, {lo = close_lo, n = 1, kind = .End, role = .Value}, on) {
				return false
			}
			return mock_inline_comment(p, on)
		}
		for {
			if !mock_facts(p, on) {
				return false
			}
			key_tok, ok := mock_parse_string(p, .Key)
			if !ok {
				return false
			}
			if !mock_emit(p, key_tok, on) {
				return false
			}
			mock_ws(p)
			if p.pos >= p.end || p.src[p.pos] != ':' {
				p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Bad_Char))
				return false
			}
			p.pos += 1
			if !mock_parse_value(p, on) {
				return false
			}
			if !mock_facts(p, on) {
				return false
			}
			if p.pos >= p.end {
				p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Truncated))
				return false
			}
			if p.src[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.src[p.pos] == '}' {
				close_lo := p.pos
				p.pos += 1
				p.depth -= 1
				if !mock_emit(p, {lo = close_lo, n = 1, kind = .End, role = .Value}, on) {
					return false
				}
				return mock_inline_comment(p, on)
			}
			p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Bad_Char))
			return false
		}

	case '[':
		if p.depth >= p.max_depth {
			p.res = hook.walk_result(p.pos, hook.WALK_TOO_DEEP)
			return false
		}
		if p.steps_left == 0 {
			p.res = hook.walk_result(p.pos, hook.WALK_STEPS)
			return false
		}
		p.steps_left -= 1
		open_lo := p.pos
		p.pos += 1
		p.depth += 1
		if !mock_emit(p, {lo = open_lo, n = 1, kind = .Array, role = .Value}, on) {
			return false
		}
		if !mock_facts(p, on) {
			return false
		}
		if p.pos < p.end && p.src[p.pos] == ']' {
			close_lo := p.pos
			p.pos += 1
			p.depth -= 1
			if !mock_emit(p, {lo = close_lo, n = 1, kind = .End, role = .Value}, on) {
				return false
			}
			return mock_inline_comment(p, on)
		}
		for {
			if !mock_parse_value(p, on) {
				return false
			}
			if !mock_facts(p, on) {
				return false
			}
			if p.pos >= p.end {
				p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Truncated))
				return false
			}
			if p.src[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.src[p.pos] == ']' {
				close_lo := p.pos
				p.pos += 1
				p.depth -= 1
				if !mock_emit(p, {lo = close_lo, n = 1, kind = .End, role = .Value}, on) {
					return false
				}
				return mock_inline_comment(p, on)
			}
			p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Bad_Char))
			return false
		}

	case '"', '\'':
		tok, ok := mock_parse_string(p, .Value)
		if !ok {
			return false
		}
		if !mock_emit(p, tok, on) {
			return false
		}
		return mock_inline_comment(p, on)

	case 't':
		if p.pos + 4 <= p.end && string(p.src[p.pos:p.pos + 4]) == "true" {
			lo := p.pos
			p.pos += 4
			if !mock_emit(p, {lo = lo, n = 4, kind = .True, role = .Value}, on) {
				return false
			}
			return mock_inline_comment(p, on)
		}
		p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Bad_Char))
		return false

	case 'f':
		if p.pos + 5 <= p.end && string(p.src[p.pos:p.pos + 5]) == "false" {
			lo := p.pos
			p.pos += 5
			if !mock_emit(p, {lo = lo, n = 5, kind = .False, role = .Value}, on) {
				return false
			}
			return mock_inline_comment(p, on)
		}
		p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Bad_Char))
		return false

	case 'n':
		if p.pos + 4 <= p.end && string(p.src[p.pos:p.pos + 4]) == "null" {
			lo := p.pos
			p.pos += 4
			if !mock_emit(p, {lo = lo, n = 4, kind = .Null, role = .Value}, on) {
				return false
			}
			return mock_inline_comment(p, on)
		}
		p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Bad_Char))
		return false

	case '-', '0' ..= '9':
		lo := p.pos
		if p.src[p.pos] == '-' {
			p.pos += 1
		}
		digits := p.pos
		for p.pos < p.end && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
			p.pos += 1
		}
		if p.pos == digits {
			p.res = hook.walk_result(lo, u8(tape.Fault_Kind.Bad_Number))
			return false
		}
		// Leave spelling = 0 so `Finder` exercises `respell` for unspelled numbers.
		if !mock_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value}, on) {
			return false
		}
		return mock_inline_comment(p, on)

	case:
		p.res = hook.walk_result(p.pos, u8(tape.Fault_Kind.Bad_Char))
		return false
	}
}

mock_run_whole :: proc "contextless" (
	src: []u8,
	opts: tape.Options,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (u64, tape.Error, bool) {
	p := Mock_Parser(H) {
		src        = src,
		pos        = 0,
		end        = u64(len(src)),
		h          = h,
		regs       = regs,
		max_depth  = tape.read_depth(opts),
		steps_left = opts.budget.steps if opts.budget.steps != 0 else max(u64),
	}
	if !mock_parse_value(&p, on) {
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

mock_walk_validate :: proc "contextless" (src: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	_, _ = allocator, ctx
	return mock_run_whole(src, opts, h, regs, hook.no_hook)
}

mock_walk_build :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	_, _ = allocator, ctx
	return mock_run_whole(src, opts, h, regs, build.builder_hook)
}

mock_walk_build_facts :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	_, _ = allocator, ctx
	return mock_run_whole(src, opts, h, regs, build.builder_hook_facts)
}

mock_walk_scan :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	_, _ = allocator, ctx
	return mock_run_whole(src, opts, h, regs, build.scanner_hook)
}

mock_walk_find :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Finder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	_, _ = allocator, ctx
	return mock_run_whole(src, opts, h, regs, build.finder_hook)
}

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
	if !mock_parse_value(&p, build.scanner_hook) {
		return p.res
	}
	return hook.walk_result(p.pos, 0)
}

mock_find_rewalk :: proc "contextless" (h: ^build.Finder, lo: u64) -> hook.Walk_Result {
	regs: hook.Regs
	p := Mock_Parser(build.Finder) {
		src        = h.src,
		pos        = lo,
		end        = u64(len(h.src)),
		h          = h,
		regs       = &regs,
		max_depth  = tape.DEFAULT_DEPTH,
		steps_left = max(u64),
	}
	if !mock_parse_value(&p, build.finder_hook) {
		return p.res
	}
	return hook.walk_result(p.pos, 0)
}

mock_build_doc :: proc(text: string, opts := tape.Options{}, facts := false, allocator := context.allocator) -> (tape.Document, tape.Error) {
	src := transmute([]u8)text
	if facts {
		return build.read_build(src, &MOCK_FMT, &MOCK_RULES, opts, allocator, mock_bound, mock_walk_build_facts, build.builder_finish_dups, reserve = false)
	}
	return build.read_build(src, &MOCK_FMT, &MOCK_RULES, opts, allocator, mock_bound, mock_walk_build, build.builder_finish_dups, reserve = false)
}
