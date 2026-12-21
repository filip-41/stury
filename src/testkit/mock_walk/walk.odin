package mock_walk

import "base:intrinsics"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Configurable format-free streaming mock JSON(+facts) walker and `hook.Protocol` token emitter
// shared across `testkit/mock`, `lib/ops/build`, `lib/ops/typed`, and `lib/query` tests.

Facts_Mode :: enum u8 {
	None,            // plain JSON whitespace only
	Skip_Comments,   // skip `/* ... */` block comments as whitespace (unterminated -> `.Truncated`)
	Inner_Facts,     // full facts grammar; `/*..*/` and `//` spans exclude delimiters (spelling = 0), attr supports `^` mark and uppercase `Name_Decodes`
	Delimited_Facts, // full facts grammar; `/*..*/` uses `fact_spelling(2, 2)`, `//` uses `fact_spelling(2, 0)`, ident allows `:`, attr `\` skips next char
}

Number_Mode :: enum u8 {
	Strict_Scan,    // RFC 8259 `tape.number_scan` with full spelling
	Lax_Scan,       // scan until delimiter; strict `tape.number_scan` else `lax_spelling`
	Simple_Int,     // `-?[0-9]+` with `spelling = 0` (`.Bad_Number` on bare `-`)
	Hex_Or_Decimal, // optional `-`, then `0x`/`0X` hex or `[0-9.eE+-]*` with `spelling = 0`
}

String_Mode :: enum u8 {
	Escaped,              // `"..."` with `\` escapes -> `SPELLING_DECODE`
	Escaped_Ascii,        // `"..."` with `\` escapes + `SPELLING_ASCII` tracking
	Raw_Single_Or_Double, // `"..."` or `'...'` (sets `text_style_bits(.Single)`), no escape scanning
}

Grammar :: struct {
	facts:          Facts_Mode,
	numbers:        Number_Mode,
	strings:        String_Mode,
	lax_spelling:   u16,  // spelling assigned by `.Lax_Scan` when strict scan fails
	text_key:       bool, // mark key `"#text"` with `SPELLING_TEXT_KEY`
	bytes_literals: bool, // parse `b"..."` (hex, with `bytes_hex_bit`) and `r"..."` as `.Bytes`
	bytes_hex_bit:  u16,  // format spelling bit for `b"..."`
	default_depth:  u64,  // fallback depth when `opts.budget.depth == 0` (0 -> `tape.DEFAULT_DEPTH`)
}

JSON_LAX :: Grammar {
	facts        = .None,
	numbers      = .Lax_Scan,
	strings      = .Escaped_Ascii,
	lax_spelling = 1,
}

BUILD_FACTS :: Grammar {
	facts   = .Inner_Facts,
	numbers = .Simple_Int,
	strings = .Raw_Single_Or_Double,
}

QUERY_FACTS :: Grammar {
	facts          = .Delimited_Facts,
	numbers        = .Strict_Scan,
	strings        = .Escaped,
	text_key       = true,
	bytes_literals = true,
	bytes_hex_bit  = u16(1 << 12),
}

TYPED_JSON :: Grammar {
	facts         = .Skip_Comments,
	numbers       = .Hex_Or_Decimal,
	strings       = .Escaped,
	default_depth = 4096,
}

// ---------------------------------------------------------------------------
// Generic `hook.Protocol` token delivery
// ---------------------------------------------------------------------------

// Whether a hook with `.Expects` expects plain key `t` at `b`, compared as the JSON walk compares it.
expects_match :: #force_inline proc "contextless" (src: []u8, b: u64, t: tape.Token) -> bool {
	e := (^hook.Expected_Key)(uintptr(b))
	if t.spelling & tape.SPELLING_DECODE != 0 || t.n > 16 || e.word != tape.key_word(u64(t.n)) {
		return false
	}
	key := src[t.lo:][:t.n]
	load :: proc "contextless" (b: []u8) -> (w: u64) {
		for c, i in b {
			w |= u64(c) << (8 * uint(i))
		}
		return
	}
	if t.n <= 8 {
		return (load(key) ~ e.head) & e.tail == 0
	}
	return load(key[:8]) == e.head && load(key[t.n - 8:]) == e.tail
}

// Delivers `t` to the inner keeper of a `.Keeps` hook, growing its levels/rooms first.
keep_emit :: proc "contextless" (h: ^$H, regs: ^hook.Regs, t: tape.Token, stubs: bool) -> (ok: bool, code: u8) {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	inner := (^Inner)(hook.keeps_inner(h))
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	when .Levels in IC {
		if opens && int(regs.c) >= hook.levels_held(inner) && !hook.levels_grow(inner, int(regs.c) + 1, regs, t.lo) {
			return false, hook.WALK_NO_MEMORY
		}
	}
	when .Rooms in IC {
		if t.role <= .Key && t.kind != .End && uintptr(regs.a) >= hook.rooms_end(inner) && !hook.rooms_grow(inner, regs, t.lo) {
			return false, hook.WALK_NO_MEMORY
		}
	}
	act: hook.Action
	if stubs {
		regs^, act = hook.keeps_give(h, regs^, t, true)
	} else {
		regs^, act = hook.keeps_give(h, regs^, t, false)
	}
	if act == .Stop {
		return false, hook.WALK_STOPPED
	}
	return true, 0
}

// Delivers `t` to `h` via `on`, honouring `.Expects`, `.Levels`, `.Rooms`, `.Skips`, and `.Keeps`.
// Returns `(true, 0)` to continue or `(false, WALK_STOPPED)` when the hook stops.
emit :: proc "contextless" (
	src: []u8,
	h: ^$H,
	regs: ^hook.Regs,
	nest: ^hook.Nest,
	nest_open: ^int,
	t: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (ok: bool, res: hook.Walk_Result) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	act: hook.Action

	if nest^ != .None {
		#partial switch nest^ {
		case .Rest:
			return true, 0
		case .Pass:
			if t.role > .Key {
				if nest_open^ == 0 {
					if regs^, act = on(h, regs^, t); act == .Stop {
						return false, hook.walk_result(t.lo, hook.WALK_STOPPED)
					}
				}
				return true, 0
			}
			if t.kind == .End {
				nest_open^ -= 1
			} else if opens {
				nest_open^ += 1
			}
			if nest_open^ == 0 {
				nest^ = .None
			}
			return true, 0
		case .Skip, .Keep, .Keep_Stubs:
			if t.kind == .End && nest_open^ == 0 {
				when .Keeps in C {
					prev := nest^
					nest^ = .None
					if prev != .Skip {
						if kok, kcode := keep_emit(h, regs, t, prev == .Keep_Stubs); !kok {
							return false, hook.walk_result(t.lo, kcode)
						}
					}
				} else {
					nest^ = .None
				}
				if regs^, act = on(h, regs^, t); act == .Stop {
					return false, hook.walk_result(t.lo, hook.WALK_STOPPED)
				}
				return true, 0
			}
			if t.kind == .End {
				nest_open^ -= 1
			} else if opens {
				nest_open^ += 1
			}
			when .Keeps in C {
				if nest^ != .Skip {
					if kok, kcode := keep_emit(h, regs, t, nest^ == .Keep_Stubs); !kok {
						return false, hook.walk_result(t.lo, kcode)
					}
				}
			}
			return true, 0
		}
	}

	when .Expects in C {
		if t.role == .Key && expects_match(src, regs.b, t) {
			regs.b += hook.EXPECTED_STRIDE
			return true, 0
		}
	}
	when .Levels in C {
		if opens && int(regs.c) >= hook.levels_held(h) && !hook.levels_grow(h, int(regs.c) + 1, regs, t.lo) {
			return false, hook.walk_result(t.lo, hook.WALK_NO_MEMORY)
		}
	}
	when .Rooms in C {
		if t.role <= .Key && t.kind != .End && uintptr(regs.a) >= hook.rooms_end(h) && !hook.rooms_grow(h, regs, t.lo) {
			return false, hook.walk_result(t.lo, hook.WALK_NO_MEMORY)
		}
	}

	regs^, act = on(h, regs^, t)
	#partial switch act {
	case .Stop:
		return false, hook.walk_result(t.lo, hook.WALK_STOPPED)
	case .Skip:
		when .Skips in C {
			if opens {
				nest^, nest_open^ = .Skip, 0
			} else if t.role == .Key {
				nest^, nest_open^ = .Pass, 0
			}
		}
	case .Rest:
		when .Skips in C {
			if opens {
				nest^, nest_open^ = .Rest, 0
			}
		}
	case .Keep, .Keep_Stubs:
		when .Keeps in C {
			if opens {
				stubs := act == .Keep_Stubs
				nest^, nest_open^ = .Keep_Stubs if stubs else .Keep, 0
				if kok, kcode := keep_emit(h, regs, t, stubs); !kok {
					return false, hook.walk_result(t.lo, kcode)
				}
			}
		}
	}
	return true, 0
}

// ---------------------------------------------------------------------------
// Recursive-descent JSON(+facts) walker
// ---------------------------------------------------------------------------

@(private = "file")
Walker :: struct($H: typeid) {
	src:        []u8,
	pos:        u64,
	end:        u64,
	h:          ^H,
	regs:       ^hook.Regs,
	depth:      u64,
	max_depth:  u64,
	steps_left: u64,
	root_close: u64,
	nest:       hook.Nest,
	nest_open:  int,
	res:        hook.Walk_Result,
	g:          Grammar,
}

@(private = "file")
w_fail :: proc "contextless" (p: ^Walker($H), kind: tape.Fault_Kind, at: u64) -> bool {
	p.res = hook.walk_result(at, u8(kind))
	return false
}

@(private = "file")
w_emit :: #force_inline proc "contextless" (
	p: ^Walker($H),
	t: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	ok, res := emit(p.src, p.h, p.regs, &p.nest, &p.nest_open, t, on)
	if !ok {
		p.res = res
	}
	return ok
}

@(private = "file")
scan_block_comment :: #force_inline proc "contextless" (p: ^Walker($H)) -> (open: u64, ok: bool) {
	open = p.pos
	p.pos += 2
	for p.pos + 1 < p.end && !(p.src[p.pos] == '*' && p.src[p.pos + 1] == '/') {
		p.pos += 1
	}
	if p.pos + 1 >= p.end {
		return open, w_fail(p, .Truncated, p.pos)
	}
	return open, true
}

@(private = "file")
w_ws :: proc "contextless" (p: ^Walker($H)) -> bool {
	for p.pos < p.end {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			p.pos += 1
			continue
		}
		if p.g.facts == .Skip_Comments && c == '/' && p.pos + 1 < p.end && p.src[p.pos + 1] == '*' {
			if _, ok := scan_block_comment(p); !ok {
				return false
			}
			p.pos += 2
			continue
		}
		break
	}
	return true
}

@(private = "file")
is_ident :: proc "contextless" (c: u8, allow_colon: bool) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || (allow_colon && c == ':')
}

@(private = "file")
w_facts :: #force_inline proc "contextless" (
	p: ^Walker($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	if p.g.facts == .None || p.g.facts == .Skip_Comments {
		return w_ws(p)
	}
	return w_facts_slow(p, on)
}

@(private = "file", cold)
w_facts_slow :: proc "contextless" (
	p: ^Walker($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	delimited := p.g.facts == .Delimited_Facts
	for {
		w_ws(p)
		if p.pos >= p.end {
			return true
		}
		tok: tape.Token
		switch c := p.src[p.pos]; c {
		case '/':
			if p.pos + 1 >= p.end || p.src[p.pos + 1] != '*' {
				return true
			}
			open, ok := scan_block_comment(p)
			if !ok {
				return false
			}
			if delimited {
				p.pos += 2
				tok = {lo = open, n = u32(p.pos - open), kind = .Plain, role = .Comment, spelling = tape.fact_spelling(2, 2)}
			} else {
				lo := open + 2
				tok = {lo = lo, n = u32(p.pos - lo), kind = .Plain, role = .Comment}
				p.pos += 2
			}
		case '@', '&', '%', '*', '?', '$':
			p.pos += 1
			lo := p.pos
			for p.pos < p.end && is_ident(p.src[p.pos], delimited) {
				p.pos += 1
			}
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
			lo := p.pos
			marks: tape.Fact_Marks
			for p.pos < p.end && is_ident(p.src[p.pos], delimited) {
				if !delimited && p.src[p.pos] >= 'A' && p.src[p.pos] <= 'Z' {
					marks += {.Name_Decodes}
				}
				p.pos += 1
			}
			name_n := int(p.pos - lo)
			if p.pos + 1 >= p.end || p.src[p.pos] != '=' || p.src[p.pos + 1] != '"' {
				return w_fail(p, .Bad_Char, p.pos)
			}
			for p.pos += 2; p.pos < p.end && p.src[p.pos] != '"'; p.pos += 1 {
				switch p.src[p.pos] {
				case '\\':
					marks += {.Decodes}
					if delimited {
						p.pos += 1
					}
				case '^':
					if !delimited {
						marks = transmute(tape.Fact_Marks)(transmute(u8)marks | 0x10)
					}
				}
			}
			if p.pos >= p.end {
				return w_fail(p, .Truncated, p.pos)
			}
			p.pos += 1
			tok, _ = tape.attribute_token(lo, u32(p.pos - lo), name_n, marks)
		case '^':
			p.pos += 1
			lo := p.pos
			for p.pos < p.end && is_ident(p.src[p.pos], delimited) {
				p.pos += 1
			}
			name := string(p.src[lo:p.pos])
			ns: tape.Known_Namespace
			switch name {
			case "html": ns = .Html
			case "svg":  ns = .Svg
			case "math": ns = .Mathml
			case:        return w_fail(p, .Bad_Char, lo)
			}
			tok = {lo = lo, role = .Namespace, spelling = u16(ns)}
		case '!', '|':
			p.pos += 1
			lo := p.pos
			for p.pos < p.end && p.src[p.pos] != c {
				p.pos += 1
			}
			if p.pos >= p.end {
				return w_fail(p, .Truncated, p.pos)
			}
			tok = {lo = lo, n = u32(p.pos - lo), kind = .Plain, role = .Comment_Foot if c == '!' else .Instruction_Foot}
			p.pos += 1
		case:
			return true
		}
		if !w_emit(p, tok, on) {
			return false
		}
	}
}

@(private = "file")
w_inline_comment :: #force_inline proc "contextless" (
	p: ^Walker($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	if p.g.facts != .Inner_Facts && p.g.facts != .Delimited_Facts {
		return true
	}
	return w_inline_comment_slow(p, on)
}

@(private = "file", cold)
w_inline_comment_slow :: proc "contextless" (
	p: ^Walker($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	if p.depth == 0 {
		p.root_close = p.pos
	}
	for p.pos < p.end && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
		p.pos += 1
	}
	if p.pos + 1 >= p.end || p.src[p.pos] != '/' || p.src[p.pos + 1] != '/' {
		return true
	}
	delimited := p.g.facts == .Delimited_Facts
	lo := p.pos if delimited else p.pos + 2
	p.pos += 2
	for p.pos < p.end && p.src[p.pos] != '\n' {
		p.pos += 1
	}
	sp := tape.fact_spelling(2, 0) if delimited else u16(0)
	return w_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Plain, role = .Comment_Inline, spelling = sp}, on)
}

@(private = "file")
w_string :: proc "contextless" (p: ^Walker($H), role: tape.Role, kind := tape.Kind.String) -> (tape.Token, bool) {
	if p.g.strings == .Raw_Single_Or_Double {
		if p.pos >= p.end || (p.src[p.pos] != '"' && p.src[p.pos] != '\'') {
			return {}, w_fail(p, .Bad_Char, p.pos)
		}
		quote := p.src[p.pos]
		p.pos += 1
		lo := p.pos
		for p.pos < p.end && p.src[p.pos] != quote {
			p.pos += 1
		}
		if p.pos >= p.end {
			return {}, w_fail(p, .Truncated, p.pos)
		}
		n := u32(p.pos - lo)
		p.pos += 1
		style := tape.text_style_bits(.Single) if quote == '\'' else 0
		return {lo = lo, n = n, kind = kind, role = role, spelling = tape.SPELLING_QUOTED | style}, true
	}
	if p.pos >= p.end || p.src[p.pos] != '"' {
		return {}, w_fail(p, .Bad_Char, p.pos)
	}
	p.pos += 1
	lo := p.pos
	track_ascii := p.g.strings == .Escaped_Ascii
	sp := tape.SPELLING_QUOTED | (tape.SPELLING_ASCII if track_ascii else 0)
	for p.pos < p.end {
		c := p.src[p.pos]
		if c == '"' {
			t := tape.Token{lo = lo, n = u32(p.pos - lo), kind = kind, role = role, spelling = sp}
			p.pos += 1
			if p.g.text_key && role == .Key && string(p.src[lo:][:t.n]) == "#text" {
				t.spelling |= tape.SPELLING_TEXT_KEY
			}
			return t, true
		}
		if c == '\\' {
			sp = (sp | tape.SPELLING_DECODE) &~ tape.SPELLING_ASCII
			p.pos += 2
			if p.pos > p.end {
				return {}, w_fail(p, .Truncated, p.end)
			}
			continue
		}
		if track_ascii && c >= 0x80 {
			sp &~= tape.SPELLING_ASCII
		}
		p.pos += 1
	}
	return {}, w_fail(p, .Truncated, p.end)
}

@(private = "file")
w_key_colon :: #force_inline proc "contextless" (
	p: ^Walker($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	key, ok := w_string(p, .Key)
	if !ok || !w_emit(p, key, on) || !w_ws(p) {
		return false
	}
	if p.pos >= p.end {
		return w_fail(p, .Truncated, p.pos)
	}
	if p.src[p.pos] != ':' {
		return w_fail(p, .Bad_Char, p.pos)
	}
	p.pos += 1
	return true
}

@(private = "file")
w_container :: proc "contextless" (
	p: ^Walker($H),
	kind: tape.Kind,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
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
	if !w_emit(p, {lo = open_lo, n = 1, kind = kind, role = .Value}, on) {
		return false
	}
	close_ch := u8('}' if kind == .Object else ']')
	for first := true; ; first = false {
		if !w_facts(p, on) {
			return false
		}
		if p.pos >= p.end {
			return w_fail(p, .Truncated, p.end)
		}
		if p.src[p.pos] == close_ch {
			break
		}
		if !first {
			if p.src[p.pos] != ',' {
				return w_fail(p, .Bad_Char, p.pos)
			}
			p.pos += 1
			if !w_facts(p, on) {
				return false
			}
		}
		if kind == .Object && !w_key_colon(p, on) {
			return false
		}
		if !w_value(p, on) {
			return false
		}
	}
	close_lo := p.pos
	p.pos += 1
	p.depth -= 1
	if !w_emit(p, {lo = close_lo, n = 1, kind = .End, role = .Value}, on) {
		return false
	}
	return w_inline_comment(p, on)
}

@(private = "file")
w_number :: proc "contextless" (
	p: ^Walker($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool #no_bounds_check {
	switch p.g.numbers {
	case .Lax_Scan:
		lo := p.pos
		for p.pos < p.end {
			switch p.src[p.pos] {
			case ',', ']', '}', ' ', '\t', '\r', '\n':
			case:
				p.pos += 1
				continue
			}
			break
		}
		if p.pos == lo {
			return w_fail(p, .Bad_Char, p.pos)
		}
		q, spelled, fault := tape.number_scan(raw_data(p.src)[lo:], raw_data(p.src)[p.pos:], true, false)
		sp := u16(spelled)
		if fault != .None || intrinsics.ptr_sub(q, raw_data(p.src)[lo:]) != int(p.pos - lo) {
			sp = p.g.lax_spelling
		}
		return w_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value, spelling = sp}, on) && w_inline_comment(p, on)
	case .Strict_Scan:
		base := ([^]u8)(raw_data(p.src))
		q, spelling, fault := tape.number_scan(base[p.pos:], base[p.end:], true, false)
		if fault != .None {
			return w_fail(p, fault, p.pos)
		}
		lo := p.pos
		p.pos = u64(uintptr(q) - uintptr(base))
		return w_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value, spelling = u16(spelling)}, on) && w_inline_comment(p, on)
	case .Simple_Int:
		lo := p.pos
		if p.src[p.pos] == '-' {
			p.pos += 1
		}
		digits := p.pos
		for p.pos < p.end && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
			p.pos += 1
		}
		if p.pos == digits {
			return w_fail(p, .Bad_Number, lo)
		}
		return w_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value}, on) && w_inline_comment(p, on)
	case .Hex_Or_Decimal:
		lo := p.pos
		if p.src[p.pos] == '-' {
			p.pos += 1
		}
		if p.pos + 1 < p.end && p.src[p.pos] == '0' && (p.src[p.pos + 1] == 'x' || p.src[p.pos + 1] == 'X') {
			p.pos += 2
			for p.pos < p.end {
				h := p.src[p.pos]
				if !((h >= '0' && h <= '9') || (h >= 'a' && h <= 'f') || (h >= 'A' && h <= 'F')) {
					break
				}
				p.pos += 1
			}
		} else {
			for p.pos < p.end {
				b := p.src[p.pos]
				if (b >= '0' && b <= '9') || b == '.' || b == 'e' || b == 'E' || b == '+' || b == '-' {
					p.pos += 1
				} else {
					break
				}
			}
		}
		return w_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value}, on) && w_inline_comment(p, on)
	}
	return w_fail(p, .Bad_Char, p.pos)
}

@(private = "file")
w_value :: proc "contextless" (
	p: ^Walker($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	if !w_facts(p, on) {
		return false
	}
	if p.pos >= p.end {
		return w_fail(p, .Truncated, p.pos)
	}
	switch c := p.src[p.pos]; c {
	case '{':
		return w_container(p, .Object, on)
	case '[':
		return w_container(p, .Array, on)
	case '"':
		t, ok := w_string(p, .Value)
		return ok && w_emit(p, t, on) && w_inline_comment(p, on)
	case '\'':
		if p.g.strings == .Raw_Single_Or_Double {
			t, ok := w_string(p, .Value)
			return ok && w_emit(p, t, on) && w_inline_comment(p, on)
		}
		if p.g.numbers == .Lax_Scan {
			return w_number(p, on)
		}
		return w_fail(p, .Bad_Char, p.pos)
	case 'b', 'r':
		if p.g.bytes_literals {
			hex := c == 'b'
			p.pos += 1
			t, ok := w_string(p, .Value, .Bytes)
			t.spelling = tape.SPELLING_QUOTED | (tape.SPELLING_DECODE | p.g.bytes_hex_bit if hex else 0)
			return ok && w_emit(p, t, on) && w_inline_comment(p, on)
		}
		if p.g.numbers == .Lax_Scan {
			return w_number(p, on)
		}
		return w_fail(p, .Bad_Char, p.pos)
	case 't', 'f', 'n':
		words := [3]string{"true", "false", "null"}
		kinds := [3]tape.Kind{.True, .False, .Null}
		for w, i in words {
			if p.pos + u64(len(w)) <= p.end && string(p.src[p.pos:][:len(w)]) == w {
				lo := p.pos
				p.pos += u64(len(w))
				return w_emit(p, {lo = lo, n = u32(len(w)), kind = kinds[i], role = .Value}, on) && w_inline_comment(p, on)
			}
		}
		return w_fail(p, .Bad_Char, p.pos)
	case '-', '0' ..= '9':
		return w_number(p, on)
	case:
		if p.g.numbers == .Lax_Scan {
			return w_number(p, on)
		}
		return w_fail(p, .Bad_Char, p.pos)
	}
}

@(private = "file")
effective_depth :: #force_inline proc "contextless" (opts: tape.Options, g: Grammar) -> u64 {
	if opts.budget.depth != 0 {
		return u64(opts.budget.depth)
	}
	return g.default_depth if g.default_depth != 0 else tape.DEFAULT_DEPTH
}

// Walks a complete document according to `g`, delivering tokens to `h` via `on`.
// Returns `(root_close, err, stopped)`.
walk :: proc "contextless" (
	src: []u8,
	opts: tape.Options,
	rules: ^tape.Rules,
	g: Grammar,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (u64, tape.Error, bool) {
	p := Walker(H) {
		src        = src,
		end        = u64(len(src)),
		h          = h,
		regs       = regs,
		max_depth  = effective_depth(opts, g),
		steps_left = opts.budget.steps if opts.budget.steps != 0 else max(u64),
		g          = g,
	}
	if !w_value(&p, on) {
		return hook.walk_error(p.res, rules)
	}
	root_close := p.root_close if p.root_close != 0 else p.pos
	if !w_facts(&p, on) {
		return hook.walk_error(p.res, rules)
	}
	if p.pos < p.end {
		return p.pos, tape.Fault{at = p.pos, rules = rules, kind = .Bad_Char}, false
	}
	return root_close, nil, false
}

// Rewalks a single value starting at byte offset `lo` within `src`, returning a raw `hook.Walk_Result`.
rewalk :: proc "contextless" (
	src: []u8,
	lo: u64,
	g: Grammar,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	max_depth: u64 = 0,
) -> hook.Walk_Result {
	md := max_depth if max_depth != 0 else effective_depth({}, g)
	p := Walker(H) {
		src        = src,
		pos        = lo,
		end        = u64(len(src)),
		h          = h,
		regs       = regs,
		max_depth  = md,
		steps_left = max(u64),
		g          = g,
	}
	if !w_value(&p, on) {
		return p.res
	}
	return hook.walk_result(p.pos, 0)
}

// Walks a comma-separated sequence of values in `[from, to)` (for parallel list-part decoding).
walk_part :: proc "contextless" (
	src: []u8,
	from, to: u64,
	rules: ^tape.Rules,
	g: Grammar,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> tape.Error {
	p := Walker(H) {
		src        = src,
		pos        = from,
		end        = min(to, u64(len(src))),
		h          = h,
		regs       = regs,
		max_depth  = effective_depth({}, g),
		steps_left = max(u64),
		g          = g,
	}
	after_comma := false
	for {
		if !w_facts(&p, on) {
			_, err, _ := hook.walk_error(p.res, rules)
			return err
		}
		if p.pos >= p.end {
			if after_comma {
				return tape.Fault{at = p.pos, rules = rules, kind = .Truncated}
			}
			break
		}
		after_comma = false
		if !w_value(&p, on) {
			_, err, _ := hook.walk_error(p.res, rules)
			return err
		}
		if !w_facts(&p, on) {
			_, err, _ := hook.walk_error(p.res, rules)
			return err
		}
		if p.pos >= p.end {
			break
		}
		if p.src[p.pos] == ',' {
			p.pos += 1
			after_comma = true
			continue
		}
		return tape.Fault{at = p.pos, rules = rules, kind = .Bad_Char}
	}
	return nil
}

// Walks the suffix after `list_close`, closing each open ancestor in `opens` (innermost first) to EOF.
walk_suffix :: proc "contextless" (
	src: []u8,
	list_close: u64,
	opens: []tape.Kind,
	opts: tape.Options,
	rules: ^tape.Rules,
	g: Grammar,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (u64, tape.Error, bool) {
	p := Walker(H) {
		src        = src,
		pos        = list_close + 1,
		end        = u64(len(src)),
		h          = h,
		regs       = regs,
		depth      = u64(len(opens)),
		max_depth  = effective_depth(opts, g),
		steps_left = opts.budget.steps if opts.budget.steps != 0 else max(u64),
		g          = g,
	}
	for d := len(opens) - 1; d >= 0; d -= 1 {
		kind := opens[d]
		close_ch := u8('}' if kind == .Object else ']')
		for {
			if !w_facts(&p, on) {
				return hook.walk_error(p.res, rules)
			}
			if p.pos >= p.end {
				return p.pos, tape.Fault{at = p.end, rules = rules, kind = .Truncated}, false
			}
			if p.src[p.pos] == close_ch {
				end_lo := p.pos
				p.pos += 1
				p.depth -= 1
				if !w_emit(&p, {lo = end_lo, n = 1, kind = .End, role = .Value}, on) {
					return hook.walk_error(p.res, rules)
				}
				break
			}
			if p.src[p.pos] != ',' {
				return p.pos, tape.Fault{at = p.pos, rules = rules, kind = .Bad_Char}, false
			}
			p.pos += 1
			if kind == .Object {
				if !w_facts(&p, on) || !w_key_colon(&p, on) {
					return hook.walk_error(p.res, rules)
				}
			}
			if !w_value(&p, on) {
				return hook.walk_error(p.res, rules)
			}
		}
	}
	if !w_facts(&p, on) {
		return hook.walk_error(p.res, rules)
	}
	if p.pos < p.end {
		return p.pos, tape.Fault{at = p.pos, rules = rules, kind = .Bad_Char}, false
	}
	return p.pos, nil, false
}
