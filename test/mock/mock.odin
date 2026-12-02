package mock

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Format-free mock formats over a JSON-like text, a walk that drives `check.Checker` and `build.Builder`, an IR loader
// for `rules.Description`, and shared expectations.
//
// Mock grammar: RFC 8259 JSON, plus lax numbers (`NaN`, `Infinity`, `-Infinity`, `+1.5`, `.5`, `1_000.25`) that the
// walk spells with `NUM_LAX` so they reach `Format.number`.

NUM_LAX :: u16(1)

@(rodata)
RULES := tape.Rules {
	format  = "mock",
	details = {{}},
}

// The JSON-like text: its containers' bytes walk standalone, as `check` replays factored containers through them.
@(rodata)
FMT := tape.Format {
	name      = "mock",
	id        = tape.FORMAT_ID_JSON,
	caps      = {.Rewalk, .Walks_Alone, .Json_Numbers},
	dups      = .Last,
	bounds    = bounds,
	decode    = decode,
	room      = room,
	number    = number,
	same_text = same_text,
	key_hash  = key_hash,
}

// A markup-like text whose repeated member names read as one array in document order.
@(rodata)
GROUP_FMT := tape.Format {
	name      = "mock-group",
	id        = tape.Format_Id(100),
	caps      = {.Json_Numbers},
	dups      = .Group,
	bounds    = bounds,
	decode    = decode,
	room      = room,
	number    = number,
	same_text = same_text,
	key_hash  = key_hash,
}

// A binary-like text whose numbers all go through `Format.number`.
@(rodata)
BINARY_FMT := tape.Format {
	name      = "mock-binary",
	id        = tape.Format_Id(101),
	caps      = {.Rewalk, .Walks_Alone, .Binary},
	dups      = .Last,
	bounds    = bounds,
	decode    = decode,
	room      = room,
	number    = number,
	same_text = same_text,
	key_hash  = key_hash,
}

// A tabular-like text whose key names are known ahead, so `.Refuse` streams.
@(rodata)
NAMES_FMT := tape.Format {
	name      = "mock-names",
	id        = tape.Format_Id(102),
	caps      = {.Rewalk, .Names_Ahead, .Json_Numbers},
	dups      = .Last,
	bounds    = bounds,
	decode    = decode,
	room      = room,
	number    = number,
	same_text = same_text,
	key_hash  = key_hash,
}

bounds :: proc "contextless" (_: []u8, t: tape.Token) -> (u8, u8) {
	if t.kind == .String && t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	return int(t.n) + 4
}

decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	raw := src[t.lo:][:t.n]
	if t.kind == .Number || t.spelling & tape.SPELLING_DECODE == 0 {
		if len(buf) < len(raw) {
			return "", false
		}
		return string(buf[:copy(buf, raw)]), true
	}
	w := 0
	for i := 0; i < len(raw); i += 1 {
		if w + 4 > len(buf) {
			return "", false
		}
		c := raw[i]
		if c != '\\' || i + 1 >= len(raw) {
			buf[w] = c
			w += 1
			continue
		}
		i += 1
		switch raw[i] {
		case 'n': buf[w] = '\n'
		case 't': buf[w] = '\t'
		case 'r': buf[w] = '\r'
		case 'b': buf[w] = '\b'
		case 'f': buf[w] = '\f'
		case 'u':
			if i + 4 >= len(raw) {
				return "", false
			}
			r: rune
			for d in raw[i + 1:][:4] {
				v, ok := hex_digit(d)
				if !ok {
					return "", false
				}
				r = r << 4 | rune(v)
			}
			i += 4
			w += utf8_put(buf[w:], r)
			continue
		case: buf[w] = raw[i]
		}
		w += 1
	}
	return string(buf[:w]), true
}

@(private = "file")
hex_digit :: proc "contextless" (c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

@(private = "file")
utf8_put :: proc "contextless" (b: []u8, r: rune) -> int {
	switch {
	case r < 0x80:
		b[0] = u8(r)
		return 1
	case r < 0x800:
		b[0], b[1] = 0xC0 | u8(r >> 6), 0x80 | u8(r & 0x3F)
		return 2
	}
	b[0], b[1], b[2] = 0xE0 | u8(r >> 12), 0x80 | u8(r >> 6 & 0x3F), 0x80 | u8(r & 0x3F)
	return 3
}

number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	raw := string(src[t.lo:][:t.n])
	switch raw {
	case "NaN":              return {bits = transmute(u64)math.nan_f64(), kind = .Float}
	case "Infinity":         return {bits = transmute(u64)math.inf_f64(1), kind = .Float}
	case "-Infinity":        return {bits = transmute(u64)math.inf_f64(-1), kind = .Float}
	}
	buf: [64]u8 = ---
	n := 0
	for c, i in transmute([]u8)raw {
		if c == '_' || (c == '+' && i == 0) { continue }
		if n == len(buf) - 1 { return {kind = .Wide} }
		if c == '.' && (n == 0 || buf[n - 1] == '-') {
			buf[n] = '0'
			n += 1
		}
		buf[n] = c
		n += 1
	}
	if num, ok := spell.number_strict(buf[:n], 0, u64(n)); ok {
		return num
	}
	return {kind = .Wide}
}

same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	ba, bb: [512]u8 = ---, ---
	sa, oka := decode(src, t, ba[:], nil)
	sb, okb := decode(other, o, bb[:], nil)
	return oka && okb && sa == sb
}

key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	buf: [512]u8 = ---
	if s, ok := decode(src, t, buf[:], nil); ok {
		return tape.text_hash(transmute([]u8)s)
	}
	return tape.text_hash(src[t.lo:][:t.n])
}

bound :: proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 2
}

// ---------------------------------------------------------------------------
// Walk
// ---------------------------------------------------------------------------

Mock_Walk :: struct($H: typeid) {
	src:        []u8,
	pos:        u64,
	h:          ^H,
	regs:       ^hook.Regs,
	depth:      u64,
	max_depth:  u64,
	steps_left: u64,
	nest:       hook.Nest,
	nest_open:  int,
	res:        hook.Walk_Result,
}

@(private = "file")
mock_ws :: proc "contextless" (p: ^Mock_Walk($H)) {
	for p.pos < u64(len(p.src)) {
		switch p.src[p.pos] {
		case ' ', '\t', '\n', '\r': p.pos += 1
		case: return
		}
	}
}

@(private = "file")
mock_fail :: proc "contextless" (p: ^Mock_Walk($H), kind: tape.Fault_Kind) -> bool {
	p.res = hook.walk_result(p.pos, u8(kind))
	return false
}

// Whether a hook with `.Expects` expects plain key `t` at `b`, compared as the JSON walk compares it.
@(private = "file")
mock_expects :: #force_inline proc "contextless" (src: []u8, b: u64, t: tape.Token) -> bool {
	e := (^hook.Expected_Key)(uintptr(b))
	if t.spelling & tape.SPELLING_DECODE != 0 || t.n > 16 || e.word != tape.key_word(u64(t.n)) {
		return false
	}
	key := src[t.lo:][:t.n]
	load :: proc "contextless" (b: []u8) -> (w: u64) {
		for c, i in b { w |= u64(c) << (8 * uint(i)) }
		return
	}
	if t.n <= 8 {
		return (load(key) ~ e.head) & e.tail == 0
	}
	return load(key[:8]) == e.head && load(key[t.n - 8:]) == e.tail
}

@(private = "file")
mock_emit :: proc "contextless" (
	p: ^Mock_Walk($H),
	t: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	if p.nest != .None {
		switch p.nest {
		case .Rest:
			return true
		case .Pass:
			if t.kind == .End {
				p.nest_open -= 1
			} else if opens {
				p.nest_open += 1
			}
			if p.nest_open == 0 {
				p.nest = .None
			}
			return true
		case .Skip, .Keep, .Keep_Stubs, .None:
		}
		if t.kind != .End {
			if opens { p.nest_open += 1 }
			return true
		}
		if p.nest_open > 0 {
			p.nest_open -= 1
			return true
		}
		p.nest = .None
	}
	when .Expects in C {
		if t.role == .Key && mock_expects(p.src, p.regs.b, t) {
			p.regs.b += hook.EXPECTED_STRIDE
			return true
		}
	}
	when .Levels in C {
		if opens && int(p.regs.c) >= hook.levels_held(p.h) && !hook.levels_grow(p.h, int(p.regs.c) + 1, p.regs, t.lo) {
			p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
			return false
		}
	}
	when .Rooms in C {
		if t.role <= .Key && t.kind != .End && uintptr(p.regs.a) >= hook.rooms_end(p.h) && !hook.rooms_grow(p.h, p.regs, t.lo) {
			p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
			return false
		}
	}
	act: hook.Action
	p.regs^, act = on(p.h, p.regs^, t)
	#partial switch act {
	case .Stop:
		p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
		return false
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
			if opens { p.nest = .Rest }
		}
	}
	return true
}

@(private = "file")
mock_string :: proc "contextless" (p: ^Mock_Walk($H), role: tape.Role) -> (tape.Token, bool) {
	p.pos += 1
	lo := p.pos
	sp := tape.SPELLING_QUOTED | tape.SPELLING_ASCII
	for p.pos < u64(len(p.src)) && p.src[p.pos] != '"' {
		c := p.src[p.pos]
		if c == '\\' {
			sp = (sp | tape.SPELLING_DECODE) &~ tape.SPELLING_ASCII
			p.pos += 1
		} else if c >= 0x80 {
			sp &~= tape.SPELLING_ASCII
		}
		p.pos += 1
	}
	if p.pos >= u64(len(p.src)) {
		return {}, mock_fail(p, .Truncated)
	}
	t := tape.Token{lo = lo, n = u32(p.pos - lo), kind = .String, role = role, spelling = sp}
	p.pos += 1
	return t, true
}

@(private = "file")
mock_open :: proc "contextless" (p: ^Mock_Walk($H), kind: tape.Kind, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> bool {
	if p.depth >= p.max_depth {
		p.res = hook.walk_result(p.pos, hook.WALK_TOO_DEEP)
		return false
	}
	if p.steps_left == 0 {
		p.res = hook.walk_result(p.pos, hook.WALK_STEPS)
		return false
	}
	p.steps_left -= 1
	p.depth += 1
	lo := p.pos
	p.pos += 1
	return mock_emit(p, {lo = lo, n = 1, kind = kind, role = .Value}, on)
}

@(private = "file")
mock_close :: proc "contextless" (p: ^Mock_Walk($H), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> bool {
	lo := p.pos
	p.pos += 1
	p.depth -= 1
	return mock_emit(p, {lo = lo, n = 1, kind = .End, role = .Value}, on)
}

@(private = "file")
mock_value :: proc "contextless" (p: ^Mock_Walk($H), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> bool {
	mock_ws(p)
	end := u64(len(p.src))
	if p.pos >= end {
		return mock_fail(p, .Truncated)
	}
	switch c := p.src[p.pos]; c {
	case '{':
		mock_open(p, .Object, on) or_return
		mock_ws(p)
		if p.pos < end && p.src[p.pos] == '}' {
			return mock_close(p, on)
		}
		for {
			mock_ws(p)
			if p.pos >= end || p.src[p.pos] != '"' {
				return mock_fail(p, .Bad_Char)
			}
			key := mock_string(p, .Key) or_return
			mock_emit(p, key, on) or_return
			mock_ws(p)
			if p.pos >= end || p.src[p.pos] != ':' {
				return mock_fail(p, .Bad_Char)
			}
			p.pos += 1
			mock_value(p, on) or_return
			mock_ws(p)
			if p.pos >= end {
				return mock_fail(p, .Truncated)
			}
			switch p.src[p.pos] {
			case ',': p.pos += 1
			case '}': return mock_close(p, on)
			case:     return mock_fail(p, .Bad_Char)
			}
		}
	case '[':
		mock_open(p, .Array, on) or_return
		mock_ws(p)
		if p.pos < end && p.src[p.pos] == ']' {
			return mock_close(p, on)
		}
		for {
			mock_value(p, on) or_return
			mock_ws(p)
			if p.pos >= end {
				return mock_fail(p, .Truncated)
			}
			switch p.src[p.pos] {
			case ',': p.pos += 1
			case ']': return mock_close(p, on)
			case:     return mock_fail(p, .Bad_Char)
			}
		}
	case '"':
		t := mock_string(p, .Value) or_return
		return mock_emit(p, t, on)
	case 't', 'f', 'n':
		words := [3]string{"true", "false", "null"}
		kinds := [3]tape.Kind{.True, .False, .Null}
		for w, i in words {
			if p.pos + u64(len(w)) <= end && string(p.src[p.pos:][:len(w)]) == w {
				lo := p.pos
				p.pos += u64(len(w))
				return mock_emit(p, {lo = lo, n = u32(len(w)), kind = kinds[i], role = .Value}, on)
			}
		}
		return mock_fail(p, .Bad_Char)
	case:
		lo := p.pos
		for p.pos < end {
			switch p.src[p.pos] {
			case ',', ']', '}', ' ', '\t', '\r', '\n':
			case:
				p.pos += 1
				continue
			}
			break
		}
		if p.pos == lo {
			return mock_fail(p, .Bad_Char)
		}
		// Strict numbers carry the digit counts the JSON walk spells for a hook.
		q, spelled, fault := tape.number_scan(raw_data(p.src)[lo:], raw_data(p.src)[p.pos:], true, false)
		sp := u16(spelled)
		if fault != .None || intrinsics.ptr_sub(q, raw_data(p.src)[lo:]) != int(p.pos - lo) {
			sp = NUM_LAX
		}
		return mock_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value, spelling = sp}, on)
	}
}

walk :: proc "contextless" (
	src: []u8,
	opts: tape.Options,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (u64, tape.Error, bool) {
	p := Mock_Walk(H) {
		src        = src,
		h          = h,
		regs       = regs,
		max_depth  = tape.read_depth(opts),
		steps_left = opts.budget.steps if opts.budget.steps != 0 else max(u64),
	}
	if !mock_value(&p, on) {
		at, err, stopped := hook.walk_error(p.res, &RULES)
		return at, err, stopped
	}
	root_close := p.pos
	mock_ws(&p)
	if p.pos < u64(len(src)) {
		return p.pos, tape.Fault{at = p.pos, rules = &RULES, kind = .Bad_Char}, false
	}
	return root_close, nil, false
}

@(private = "file")
walk_checker :: proc "contextless" (src: []u8, opts: tape.Options, h: ^check.Checker, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return walk(src, opts, h, regs, check.checker_hook)
}

@(private = "file")
walk_refusing :: proc "contextless" (src: []u8, opts: tape.Options, h: ^check.Refusing_Checker, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return walk(src, opts, h, regs, check.refusing_hook)
}

@(private = "file")
walk_builder :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return walk(src, opts, h, regs, build.builder_hook)
}

// Builds the document of `text` as `format` reads it.
build_text :: proc(text: string, format: ^tape.Format = nil, opts := tape.Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	f := format if format != nil else &FMT
	return build.read_build(transmute([]u8)text, f, &RULES, opts, allocator, bound, walk_builder, build.builder_finish_dups, reserve = false)
}

// Marks container `at` of `doc` as one whose members were not loaded, as a path scan leaves it.
mark_partial :: proc(doc: ^tape.Document, at: tape.Node_Index) {
	nodes := doc.nodes
	nodes[at].spelling |= tape.CONTAINER_PARTIAL
}

// Makes string node `at` of `doc` a byte string, as a binary format reads one.
mark_bytes :: proc(doc: ^tape.Document, at: tape.Node_Index) {
	nodes := doc.nodes
	nodes[at].kind = .Bytes
}

// The read table of the mock text, whose `build` reads as the format it is given.
@(rodata)
READS := tape.Reads {
	build = build_reads,
}

@(private = "file")
build_reads :: proc(f: ^tape.Format, src: []u8, opts: tape.Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build_text(string(src), f, opts, allocator)
}

@(private = "file")
Text_Level :: struct {
	close:  u8,
	filled: bool,
}

@(private = "file")
Text_Out :: struct {
	b:         strings.Builder,
	levels:    [dynamic]Text_Level,
	after_key: bool,
}

@(private = "file")
text_token :: proc(w: ^Text_Out, kind: write.Token_Kind, text: string) -> write.Error {
	if kind == .Close {
		top := pop(&w.levels)
		strings.write_byte(&w.b, top.close)
		return nil
	}
	if w.after_key {
		w.after_key = false
	} else if n := len(w.levels); n > 0 {
		if w.levels[n - 1].filled { strings.write_byte(&w.b, ',') }
		w.levels[n - 1].filled = true
	}
	switch kind {
	case .Object:
		strings.write_byte(&w.b, '{')
		append(&w.levels, Text_Level{close = '}'})
	case .Array:
		strings.write_byte(&w.b, '[')
		append(&w.levels, Text_Level{close = ']'})
	case .Key:
		text_quoted(&w.b, text)
		strings.write_byte(&w.b, ':')
		w.after_key = true
	case .String:
		text_quoted(&w.b, text)
	case .Number:
		strings.write_string(&w.b, text)
	case .True:
		strings.write_string(&w.b, "true")
	case .False:
		strings.write_string(&w.b, "false")
	case .Null:
		strings.write_string(&w.b, "null")
	case .Close:
	}
	return nil
}

@(private = "file")
text_quoted :: proc(b: ^strings.Builder, text: string) {
	hex := "0123456789abcdef"
	strings.write_byte(b, '"')
	for c in transmute([]u8)text {
		switch c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case 0 ..< 0x20:
			strings.write_string(b, `\u00`)
			strings.write_byte(b, hex[c >> 4])
			strings.write_byte(b, hex[c & 15])
		case: strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

// The compact RFC 8259 text of `doc`, or "" when its tokens cannot be spelled.
text_of :: proc(doc: ^tape.Document, allocator := context.allocator) -> string {
	w := Text_Out{b = strings.builder_make(allocator), levels = make([dynamic]Text_Level, allocator)}
	defer delete(w.levels)
	if write.tokens_of(doc, tape.ROOT, &w, text_token, allocator) != nil {
		strings.builder_destroy(&w.b)
		return ""
	}
	return strings.to_string(w.b)
}

@(private = "file")
build_mock :: proc(src: []u8, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build.read_build(src, &FMT, &RULES, opts, a, bound, walk_builder, build.builder_finish_dups, reserve = false)
}

@(private = "file")
build_group :: proc(src: []u8, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build.read_build(src, &GROUP_FMT, &RULES, opts, a, bound, walk_builder, build.builder_finish_dups, reserve = false)
}

@(private = "file")
build_binary :: proc(src: []u8, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build.read_build(src, &BINARY_FMT, &RULES, opts, a, bound, walk_builder, build.builder_finish_dups, reserve = false)
}

@(private = "file")
build_names :: proc(src: []u8, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build.read_build(src, &NAMES_FMT, &RULES, opts, a, bound, walk_builder, build.builder_finish_dups, reserve = false)
}

// Streams `text` as `format` reads it into `check.check_stream`, as a format's `check` does.
check_text :: proc(text: string, plan: ^check.Plan, format: ^tape.Format = nil, opts := check.Options{}, sink: ^check.Sink = nil, allocator := context.allocator) -> check.Result {
	src := transmute([]u8)text
	f := format if format != nil else &FMT
	walk_opts := tape.Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	if opts.dups == .Refuse {
		return check.check_stream(src, plan, f, opts, walk_opts, sink, allocator, check.Refusing_Checker, walk_refusing)
	}
	last := build_mock
	if f == &GROUP_FMT {
		last = build_group
	} else if f == &BINARY_FMT {
		last = build_binary
	} else if f == &NAMES_FMT {
		last = build_names
	}
	return check.check_stream(src, plan, f, opts, walk_opts, sink, allocator, check.Checker, walk_checker, last)
}

// ---------------------------------------------------------------------------
// Descriptions
// ---------------------------------------------------------------------------

Desc_Builder :: struct {
	d: rules.Description,
}

db_init :: proc(allocator := context.allocator) -> Desc_Builder {
	b: Desc_Builder
	b.d.allocator = allocator
	b.d.nodes.allocator = allocator
	b.d.arrays.allocator = allocator
	b.d.objects.allocator = allocator
	b.d.texts.allocator = allocator
	b.d.anchors.allocator = allocator
	b.d.names.allocator = allocator
	b.d.bases.allocator = allocator
	return b
}

db_node :: proc(b: ^Desc_Builder, n: rules.Node) -> rules.Node_Index {
	idx := rules.Node_Index(len(b.d.nodes))
	append(&b.d.nodes, n)
	return idx
}

make_node :: proc(kinds := rules.EVERY_KIND, r := rules.Rules{}) -> rules.Node {
	return rules.Node{kinds = kinds, rules = r, array = -1, object = -1}
}

db_obj :: proc(b: ^Desc_Builder, o: rules.Object) -> i32 {
	cp := o
	a := b.d.allocator
	if len(o.members) > 0 {
		cp.members = make([]rules.Member, len(o.members), a)
		copy(cp.members, o.members)
	}
	if len(o.patterns) > 0 {
		cp.patterns = make([]rules.Pattern, len(o.patterns), a)
		copy(cp.patterns, o.patterns)
	}
	if len(o.dependents) > 0 {
		cp.dependents = make([]rules.Dependent, len(o.dependents), a)
		for dep, i in o.dependents {
			req: []string
			if len(dep.required) > 0 {
				req = make([]string, len(dep.required), a)
				copy(req, dep.required)
			}
			cp.dependents[i] = {name = dep.name, required = req, node = dep.node}
		}
	}
	idx := i32(len(b.d.objects))
	append(&b.d.objects, cp)
	return idx
}

// An object node over `o` with every other kind refused.
db_object :: proc(b: ^Desc_Builder, o: rules.Object, r := rules.Rules{}, kinds := rules.Kinds{.Object}) -> rules.Node {
	n := make_node(kinds, r)
	n.object = db_obj(b, o)
	return n
}

db_arr :: proc(b: ^Desc_Builder, a: rules.Array) -> i32 {
	cp := a
	if len(a.prefix) > 0 {
		cp.prefix = make([]rules.Node_Index, len(a.prefix), b.d.allocator)
		copy(cp.prefix, a.prefix)
	}
	idx := i32(len(b.d.arrays))
	append(&b.d.arrays, cp)
	return idx
}

db_ids :: proc(b: ^Desc_Builder, ids: ..rules.Node_Index) -> []rules.Node_Index {
	out := make([]rules.Node_Index, len(ids), b.d.allocator)
	copy(out, ids)
	return out
}

db_vals :: proc(b: ^Desc_Builder, vals: ..rules.Value) -> []rules.Value {
	out := make([]rules.Value, len(vals), b.d.allocator)
	copy(out, vals)
	return out
}

// Compiles `b`'s description and destroys it, so every check after runs on the self-contained plan alone.
db_compile :: proc(t: ^testing.T, b: ^Desc_Builder, loc := #caller_location) -> check.Plan {
	plan, err := check.compile(&b.d)
	rules.description_destroy(&b.d)
	testing.expectf(t, err.kind == .None, "compile failed: %v %q", err.kind, err.keyword, loc = loc)
	return plan
}

// A description read from IR text (see `next/tools/check_ir`), whose `const` and `enum` values are views into `doc`.
Loaded :: struct {
	d:   rules.Description,
	doc: ^tape.Document,
}

loaded_destroy :: proc(l: ^Loaded) {
	rules.description_destroy(&l.d)
	tape.destroy(l.doc)
	free(l.doc)
}

@(private = "file")
Ir :: struct {
	doc: ^tape.Document,
	r:   tape.Reader,
	ok:  bool,
}

@(private = "file")
ir_get :: proc(ir: ^Ir, at: tape.Node_Index, name: string) -> tape.Node_Index {
	n, p := tape.member(ir.r, at, name)
	return n if p == .Found else tape.NO_NODE
}

@(private = "file")
ir_int :: proc(ir: ^Ir, at: tape.Node_Index) -> i64 {
	buf: [32]u8
	s, _ := tape.node_text(ir.doc, at, buf[:])
	v, ok := strconv.parse_i64(s)
	if !ok { ir.ok = false }
	return v
}

@(private = "file")
ir_text :: proc(ir: ^Ir, at: tape.Node_Index, d: ^rules.Description) -> string {
	if at == tape.NO_NODE { return "" }
	s, ok := tape.node_text_read(ir.doc.format, ir.doc.src, ir.doc.nodes[at], d.allocator)
	if !ok {
		ir.ok = false
		return ""
	}
	append(&d.texts, s)
	return s
}

@(private = "file")
ir_items :: proc(ir: ^Ir, at: tape.Node_Index) -> [dynamic]tape.Node_Index {
	out := make([dynamic]tape.Node_Index, context.temp_allocator)
	if at == tape.NO_NODE { return out }
	it, p, _ := tape.children(ir.r, at, context.temp_allocator)
	defer tape.destroy_children(&it)
	if p != .Found { return out }
	for {
		_, v, q := tape.next_child(ir.r, &it)
		if q != .Found { break }
		append(&out, v)
	}
	return out
}

@(private = "file")
ir_opt_int :: proc(ir: ^Ir, at: tape.Node_Index, name: string) -> (i64, bool) {
	n := ir_get(ir, at, name)
	if n == tape.NO_NODE { return 0, false }
	return ir_int(ir, n), true
}

@(private = "file")
ir_flag :: proc(ir: ^Ir, at: tape.Node_Index, name: string) -> bool {
	n := ir_get(ir, at, name)
	return n != tape.NO_NODE && ir.doc.nodes[n].kind == .True
}

@(private = "file")
ir_index :: proc(ir: ^Ir, at: tape.Node_Index, name: string, absent := rules.NONE) -> rules.Node_Index {
	v, ok := ir_opt_int(ir, at, name)
	return rules.Node_Index(v) if ok else absent
}

@(private = "file")
ir_maybe :: proc(ir: ^Ir, at: tape.Node_Index, name: string) -> Maybe(rules.Node_Index) {
	if v, ok := ir_opt_int(ir, at, name); ok { return rules.Node_Index(v) }
	return nil
}

@(private = "file")
ir_ids :: proc(ir: ^Ir, at: tape.Node_Index, name: string, a: runtime.Allocator) -> []rules.Node_Index {
	items := ir_items(ir, ir_get(ir, at, name))
	if len(items) == 0 { return nil }
	out := make([]rules.Node_Index, len(items), a)
	for it, i in items { out[i] = rules.Node_Index(ir_int(ir, it)) }
	return out
}

@(private = "file")
ir_rules :: proc(ir: ^Ir, at: tape.Node_Index, d: ^rules.Description) -> (r: rules.Rules) {
	r.minimum = ir_text(ir, ir_get(ir, at, "minimum"), d)
	r.maximum = ir_text(ir, ir_get(ir, at, "maximum"), d)
	r.multiple_of = ir_text(ir, ir_get(ir, at, "multiple_of"), d)
	r.pattern = ir_text(ir, ir_get(ir, at, "pattern"), d)
	r.format = ir_text(ir, ir_get(ir, at, "format"), d)
	if v, ok := ir_opt_int(ir, at, "min_length"); ok { r.min_length = u64(v) }
	if v, ok := ir_opt_int(ir, at, "min_items"); ok { r.min_items = u64(v) }
	if v, ok := ir_opt_int(ir, at, "min_members"); ok { r.min_members = u64(v) }
	if v, ok := ir_opt_int(ir, at, "max_length"); ok { r.max_length = u64(v) }
	if v, ok := ir_opt_int(ir, at, "max_items"); ok { r.max_items = u64(v) }
	if v, ok := ir_opt_int(ir, at, "max_members"); ok { r.max_members = u64(v) }
	r.unique = ir_flag(ir, at, "unique")
	r.assert_format = ir_flag(ir, at, "assert_format")
	r.format_foreign = ir_flag(ir, at, "format_foreign")
	r.exclusive_minimum = ir_flag(ir, at, "exclusive_minimum")
	r.exclusive_maximum = ir_flag(ir, at, "exclusive_maximum")
	r.read_only = ir_flag(ir, at, "read_only")
	r.write_only = ir_flag(ir, at, "write_only")
	if v, ok := ir_opt_int(ir, at, "markup"); ok { r.markup = rules.Markup_Node(v) }
	return
}

@(private = "file")
ir_node :: proc(ir: ^Ir, at: tape.Node_Index, d: ^rules.Description) -> (n: rules.Node) {
	a := d.allocator
	n.array, n.object = -1, -1
	buf: [16]u8
	letters, _ := tape.node_text(ir.doc, ir_get(ir, at, "k"), buf[:])
	for c in transmute([]u8)letters {
		switch c {
		case 'n': n.kinds += {.Null}
		case 'b': n.kinds += {.Bool}
		case 'i': n.kinds += {.Integer}
		case 'f': n.kinds += {.Number}
		case 's': n.kinds += {.String}
		case 'a': n.kinds += {.Array}
		case 'o': n.kinds += {.Object}
		}
	}
	n.rules = ir_rules(ir, at, d)
	n.any_of = ir_ids(ir, at, "any_of", a)
	n.all_of = ir_ids(ir, at, "all_of", a)
	n.one_of = ir_ids(ir, at, "one_of", a)
	if e := ir_get(ir, at, "enum"); e != tape.NO_NODE {
		items := ir_items(ir, e)
		n.enum_of = make([]rules.Value, len(items), a)
		for it, i in items { n.enum_of[i] = rules.Node_Ref{doc = ir.doc, node = it} }
	}
	if c := ir_get(ir, at, "const"); c != tape.NO_NODE {
		n.const_of = rules.Value(rules.Node_Ref{doc = ir.doc, node = c})
	}
	if cond := ir_items(ir, ir_get(ir, at, "cond")); len(cond) == 3 {
		parts: [3]Maybe(rules.Node_Index)
		for c, i in cond {
			if v := ir_int(ir, c); v >= 0 { parts[i] = rules.Node_Index(v) }
		}
		n.cond = {test = parts[0], then = parts[1], other = parts[2]}
	}
	n.not = ir_maybe(ir, at, "not")
	n.ref = ir_maybe(ir, at, "ref")
	n.dynamic_ref = ir_maybe(ir, at, "dynamic_ref")
	n.unevaluated_items = ir_maybe(ir, at, "unevaluated_items")
	n.unevaluated_properties = ir_maybe(ir, at, "unevaluated_properties")
	if v, ok := ir_opt_int(ir, at, "array"); ok { n.array = i32(v) }
	if v, ok := ir_opt_int(ir, at, "object"); ok { n.object = i32(v) }
	n.resource = ir_index(ir, at, "resource", 0)
	if v, ok := ir_opt_int(ir, at, "spelled"); ok { n.spelled = transmute(rules.Ref_Spellings)u8(v) }
	n.integer_spelled = ir_flag(ir, at, "integer_spelled")
	n.has_enum = ir_flag(ir, at, "has_enum")
	return
}

@(private = "file")
ir_object :: proc(ir: ^Ir, at: tape.Node_Index, d: ^rules.Description) -> (o: rules.Object) {
	a := d.allocator
	o.additional = ir_index(ir, at, "additional")
	o.keys = ir_index(ir, at, "keys")
	o.dependencies = ir_flag(ir, at, "dependencies")
	if ms := ir_items(ir, ir_get(ir, at, "members")); len(ms) > 0 {
		o.members = make([]rules.Member, len(ms), a)
		for m, i in ms {
			o.members[i] = {
				name          = ir_text(ir, ir_get(ir, m, "name"), d),
				node          = ir_index(ir, m, "node"),
				required      = ir_flag(ir, m, "required"),
				only_required = ir_flag(ir, m, "only_required"),
				rules         = ir_rules(ir, m, d),
			}
		}
	}
	if ps := ir_items(ir, ir_get(ir, at, "patterns")); len(ps) > 0 {
		o.patterns = make([]rules.Pattern, len(ps), a)
		for p, i in ps {
			pair := ir_items(ir, p)
			o.patterns[i] = {expression = ir_text(ir, pair[0], d), node = rules.Node_Index(ir_int(ir, pair[1]))}
		}
	}
	if ds := ir_items(ir, ir_get(ir, at, "dependents")); len(ds) > 0 {
		o.dependents = make([]rules.Dependent, len(ds), a)
		for x, i in ds {
			req := ir_items(ir, ir_get(ir, x, "required"))
			names: []string
			if len(req) > 0 {
				names = make([]string, len(req), a)
				for r, j in req { names[j] = ir_text(ir, r, d) }
			}
			o.dependents[i] = {name = ir_text(ir, ir_get(ir, x, "name"), d), required = names, node = ir_maybe(ir, x, "node")}
		}
	}
	return
}

// Reads the description an IR text spells.
load_ir :: proc(text: string, allocator := context.allocator) -> (l: Loaded, ok: bool) {
	doc, err := build_text(text, allocator = allocator)
	if err != nil { return {}, false }
	l.doc = new_clone(doc, allocator)
	l.d = db_init(allocator).d
	ir := Ir{doc = l.doc, r = tape.Reader{doc = l.doc}, ok = true}
	d := &l.d
	d.root = ir_index(&ir, tape.ROOT, "root", 0)
	d.uri = ir_text(&ir, ir_get(&ir, tape.ROOT, "uri"), d)
	for n in ir_items(&ir, ir_get(&ir, tape.ROOT, "nodes")) { append(&d.nodes, ir_node(&ir, n, d)) }
	for n in ir_items(&ir, ir_get(&ir, tape.ROOT, "arrays")) {
		append(&d.arrays, rules.Array {
			prefix             = ir_ids(&ir, n, "prefix", allocator),
			items              = ir_index(&ir, n, "items"),
			contains           = ir_maybe(&ir, n, "contains"),
			tuple              = ir_flag(&ir, n, "tuple"),
			evaluates_contains = ir_flag(&ir, n, "evaluates_contains"),
		})
		arr := &d.arrays[len(d.arrays) - 1]
		if v, has := ir_opt_int(&ir, n, "min_contains"); has { arr.min_contains = u64(v) }
		if v, has := ir_opt_int(&ir, n, "max_contains"); has { arr.max_contains = u64(v) }
	}
	for n in ir_items(&ir, ir_get(&ir, tape.ROOT, "objects")) { append(&d.objects, ir_object(&ir, n, d)) }
	for n in ir_items(&ir, ir_get(&ir, tape.ROOT, "anchors")) {
		parts := ir_items(&ir, n)
		append(&d.anchors, rules.Anchor{name = ir_text(&ir, parts[0], d), resource = rules.Node_Index(ir_int(&ir, parts[1])), node = rules.Node_Index(ir_int(&ir, parts[2]))})
	}
	for n in ir_items(&ir, ir_get(&ir, tape.ROOT, "names")) {
		parts := ir_items(&ir, n)
		d.names[rules.Node_Index(ir_int(&ir, parts[0]))] = ir_text(&ir, parts[1], d)
	}
	for n in ir_items(&ir, ir_get(&ir, tape.ROOT, "bases")) {
		steps := ir_items(&ir, ir_get(&ir, n, "steps"))
		out := make([]tape.Step, len(steps), allocator)
		for s, i in steps {
			if ir.doc.nodes[s].kind == .String {
				out[i] = tape.Name(ir_text(&ir, s, d))
			} else {
				out[i] = tape.Index(ir_int(&ir, s))
			}
		}
		append(&d.bases, rules.Base{steps = out, uri = ir_text(&ir, ir_get(&ir, n, "uri"), d)})
	}
	free_all(context.temp_allocator)
	return l, ir.ok
}

// Compiles the description IR text `text` spells, keeping it loaded only for the compile.
ir_compile :: proc(t: ^testing.T, text: string, loc := #caller_location) -> check.Plan {
	l, ok := load_ir(text)
	testing.expectf(t, ok, "IR text did not load", loc = loc)
	defer loaded_destroy(&l)
	plan, err := check.compile(&l.d)
	testing.expectf(t, err.kind == .None, "compile failed: %v %q", err.kind, err.keyword, loc = loc)
	return plan
}

