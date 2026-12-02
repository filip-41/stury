package typed_tests

import "base:intrinsics"
import "base:runtime"
import "core:thread"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Format-free mock formats, JSON-like text walker, CSV/TSV tabular walker, and threaded `tape.Runner` for
// `lib/ops/typed` tests (zero format-package imports).

@(rodata)
MOCK_RULES := tape.Rules{
	format = "mock",
	details = {
		{},
		{"bad_syntax", "Bad mock syntax"},
	},
}

// Mock text decoding: supports `\"`, `\\`, `\n`, `\t`, `\r`, `\uXXXX` (ASCII/BMP), and CSV `""` when `SPELLING_CSV` is set.
SPELLING_CSV :: u16(1 << 12)

mock_bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	_ = src
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

mock_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	_ = src
	if t.kind == .Number {
		return max(int(t.n), 32)
	}
	return int(t.n)
}

mock_hex_val :: proc "contextless" (c: u8) -> (u32, bool) {
	switch c {
	case '0' ..= '9': return u32(c - '0'), true
	case 'a' ..= 'f': return u32(c - 'a' + 10), true
	case 'A' ..= 'F': return u32(c - 'A' + 10), true
	}
	return 0, false
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.kind == .Number {
		n := mock_number(src, t)
		if len(buf) < 32 {
			return "", false
		}
		switch n.kind {
		case .Int:   return string(buf[:spell.put_i64(&buf[0], i64(n.bits))]), true
		case .Uint:  return string(buf[:spell.put_u64(&buf[0], n.bits)]), true
		case .Float:
			k, ok := spell.put_f64(&buf[0], transmute(f64)n.bits)
			return string(buf[:k]), ok
		case .Wide:  return "", false
		}
	}
	raw := src[t.lo:][:t.n]
	if len(buf) < len(raw) {
		return "", false
	}
	if t.spelling & SPELLING_CSV != 0 {
		out := 0
		for i := 0; i < len(raw); i += 1 {
			if raw[i] == '"' && i + 1 < len(raw) && raw[i + 1] == '"' {
				buf[out] = '"'
				i += 1
			} else {
				buf[out] = raw[i]
			}
			out += 1
		}
		return string(buf[:out]), true
	}
	out := 0
	for i := 0; i < len(raw); i += 1 {
		if raw[i] == '\\' && i + 1 < len(raw) {
			i += 1
			switch raw[i] {
			case 'n':  buf[out] = '\n'; out += 1
			case 't':  buf[out] = '\t'; out += 1
			case 'r':  buf[out] = '\r'; out += 1
			case '"':  buf[out] = '"'; out += 1
			case '\\': buf[out] = '\\'; out += 1
			case 'u':
				if i + 4 < len(raw) {
					d0, ok0 := mock_hex_val(raw[i + 1])
					d1, ok1 := mock_hex_val(raw[i + 2])
					d2, ok2 := mock_hex_val(raw[i + 3])
					d3, ok3 := mock_hex_val(raw[i + 4])
					if ok0 && ok1 && ok2 && ok3 {
						cp := (d0 << 12) | (d1 << 8) | (d2 << 4) | d3
						if cp < 0x80 {
							buf[out] = u8(cp)
							out += 1
						} else if cp < 0x800 {
							buf[out] = u8(0xC0 | (cp >> 6))
							buf[out + 1] = u8(0x80 | (cp & 0x3F))
							out += 2
						} else {
							buf[out] = u8(0xE0 | (cp >> 12))
							buf[out + 1] = u8(0x80 | ((cp >> 6) & 0x3F))
							buf[out + 2] = u8(0x80 | (cp & 0x3F))
							out += 3
						}
						i += 4
						continue
					}
				}
				return "", false
			case:
				buf[out] = raw[i]
				out += 1
			}
		} else {
			buf[out] = raw[i]
			out += 1
		}
	}
	return string(buf[:out]), true
}

mock_decode_buf :: proc "contextless" (src: []u8, t: tape.Token, buf: []u8) -> []u8 {
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return src[t.lo:][:t.n]
	}
	s, ok := mock_decode(src, t, buf, nil)
	return transmute([]u8)s if ok else nil
}

mock_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	ba: [256]u8 = ---
	bb: [256]u8 = ---
	a := mock_decode_buf(src, t, ba[:])
	b := mock_decode_buf(other, o, bb[:])
	return len(a) == len(b) && string(a) == string(b)
}

mock_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	buf: [256]u8 = ---
	return tape.text_hash(mock_decode_buf(src, t, buf[:]))
}

// Parses decimal numbers via `spell.number_strict`, plus `0x`/`0X` hex integers (for JSON5 / YAML key tests).
mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	raw := src[t.lo:][:t.n]
	if len(raw) > 2 && raw[0] == '0' && (raw[1] == 'x' || raw[1] == 'X') {
		v: u64
		digits := raw[2:]
		if len(digits) == 0 || len(digits) > 16 {
			return {kind = .Wide}
		}
		for c in digits {
			d, ok := mock_hex_val(c)
			if !ok {
				return {kind = .Wide}
			}
			v = (v << 4) | u64(d)
		}
		if v <= u64(max(i64)) {
			return {kind = .Int, bits = v}
		}
		return {kind = .Uint, bits = v}
	}
	if n, ok := spell.number_strict(src, t.lo, t.lo + u64(t.n)); ok {
		return n
	}
	return {kind = .Wide}
}

@(rodata)
MOCK_JSON_FMT := tape.Format{
	name      = "mock_json",
	id        = tape.Format_Id(150),
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

@(rodata)
MOCK_HEX_FMT := tape.Format{
	name      = "mock_hex",
	id        = tape.Format_Id(151),
	caps      = {},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

@(rodata)
MOCK_DSV_FMT := tape.Format{
	name      = "mock_dsv",
	id        = tape.Format_Id(152),
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

// ---------------------------------------------------------------------------
// Self-contained threaded `tape.Runner` (`core:thread`, zero `stury:host` import)
// ---------------------------------------------------------------------------

MAX_MOCK_WORKERS :: 18

Mock_Runner :: struct {
	threads: [MAX_MOCK_WORKERS]^thread.Thread,
	active:  int,
	task:    proc(arg: rawptr),
	arg:     rawptr,
}

@(private = "file")
mock_runner_entry :: proc(th: ^thread.Thread) {
	r := (^Mock_Runner)(th.data)
	r.task(r.arg)
}

@(private = "file")
mock_runner_start :: proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr) {
	r := (^Mock_Runner)(data)
	r.task = task
	r.arg = arg
	k := min(n, MAX_MOCK_WORKERS)
	r.active = k
	for i in 0 ..< k {
		th := thread.create(mock_runner_entry)
		th.data = r
		r.threads[i] = th
		thread.start(th)
	}
}

@(private = "file")
mock_runner_finish :: proc(data: rawptr) {
	r := (^Mock_Runner)(data)
	for i in 0 ..< r.active {
		thread.join(r.threads[i])
		thread.destroy(r.threads[i])
		r.threads[i] = nil
	}
	r.active = 0
}

mock_runner_init :: proc(mr: ^Mock_Runner, threads: int) -> tape.Runner {
	mr^ = {}
	return {
		data    = mr,
		threads = threads,
		start   = mock_runner_start,
		finish  = mock_runner_finish,
	}
}

// ---------------------------------------------------------------------------
// Mock JSON-like text parser & parallel spine/part driver
// ---------------------------------------------------------------------------

Mock_Json_State :: struct($H: typeid) {
	src:       []u8,
	pos:       u64,
	end:       u64,
	h:         ^H,
	regs:      ^hook.Regs,
	depth:     int,
	max_depth: int,
	nest:      hook.Nest,
	nest_open: int,
	stopped:   bool,
	err:       tape.Error,
}

@(private = "file")
mj_ws :: proc "contextless" (p: ^Mock_Json_State($H)) {
	for p.pos < p.end {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			p.pos += 1
			continue
		}
		if c == '/' && p.pos + 1 < p.end && p.src[p.pos + 1] == '*' {
			p.pos += 2
			for p.pos + 1 < p.end && !(p.src[p.pos] == '*' && p.src[p.pos + 1] == '/') {
				p.pos += 1
			}
			if p.pos + 1 < p.end {
				p.pos += 2
				continue
			}
			p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
			return
		}
		break
	}
}

@(private = "file")
mj_emit :: proc "contextless" (
	p: ^Mock_Json_State($H),
	t: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	if p.nest != .None {
		if p.nest == .Rest {
			return true
		}
		if p.nest == .Pass {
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
				p.nest = .None
				act: hook.Action
				p.regs^, act = on(p.h, p.regs^, t)
				if act == .Stop {
					p.stopped = true
					return false
				}
				return true
			}
			p.nest_open -= 1
		} else if opens {
			p.nest_open += 1
		}
		return true
	}
	act: hook.Action
	p.regs^, act = on(p.h, p.regs^, t)
	switch act {
	case .Next, .Grow, .Keep, .Keep_Stubs:
		return true
	case .Stop:
		p.stopped = true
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
	}
	return true
}

@(private = "file")
mj_parse_string :: proc "contextless" (p: ^Mock_Json_State($H), role: tape.Role) -> (tape.Token, bool) {
	if p.pos >= p.end || p.src[p.pos] != '"' {
		p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
		return {}, false
	}
	p.pos += 1
	lo := p.pos
	sp := tape.SPELLING_QUOTED
	for p.pos < p.end {
		c := p.src[p.pos]
		if c == '"' {
			n := u32(p.pos - lo)
			p.pos += 1
			return tape.Token{lo = lo, n = n, kind = .String, role = role, spelling = sp}, true
		}
		if c == '\\' {
			sp |= tape.SPELLING_DECODE
			p.pos += 2
			if p.pos > p.end {
				p.err = tape.Fault{at = p.end, rules = &MOCK_RULES, kind = .Truncated}
				return {}, false
			}
			continue
		}
		p.pos += 1
	}
	p.err = tape.Fault{at = p.end, rules = &MOCK_RULES, kind = .Truncated}
	return {}, false
}

@(private = "file")
mj_parse_value :: proc "contextless" (
	p: ^Mock_Json_State($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	mj_ws(p)
	if p.err != nil {
		return false
	}
	if p.pos >= p.end {
		p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
		return false
	}
	c := p.src[p.pos]
	switch c {
	case '{':
		if p.depth >= p.max_depth {
			p.err = tape.Exceeded{kind = .Depth, at = p.pos}
			return false
		}
		lo := p.pos
		p.pos += 1
		p.depth += 1
		if !mj_emit(p, {lo = lo, n = 1, kind = .Object, role = .Value}, on) {
			return false
		}
		mj_ws(p)
		if p.err != nil {
			return false
		}
		if p.pos < p.end && p.src[p.pos] == '}' {
			end_lo := p.pos
			p.pos += 1
			p.depth -= 1
			return mj_emit(p, {lo = end_lo, n = 1, kind = .End, role = .Value}, on)
		}
		for {
			mj_ws(p)
			if p.err != nil {
				return false
			}
			kt, ok := mj_parse_string(p, .Key)
			if !ok {
				return false
			}
			if !mj_emit(p, kt, on) {
				return false
			}
			mj_ws(p)
			if p.pos >= p.end || p.src[p.pos] != ':' {
				p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char if p.pos < p.end else .Truncated}
				return false
			}
			p.pos += 1
			if !mj_parse_value(p, on) {
				return false
			}
			mj_ws(p)
			if p.err != nil {
				return false
			}
			if p.pos >= p.end {
				p.err = tape.Fault{at = p.end, rules = &MOCK_RULES, kind = .Truncated}
				return false
			}
			if p.src[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.src[p.pos] == '}' {
				end_lo := p.pos
				p.pos += 1
				p.depth -= 1
				return mj_emit(p, {lo = end_lo, n = 1, kind = .End, role = .Value}, on)
			}
			p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
			return false
		}
	case '[':
		if p.depth >= p.max_depth {
			p.err = tape.Exceeded{kind = .Depth, at = p.pos}
			return false
		}
		lo := p.pos
		p.pos += 1
		p.depth += 1
		if !mj_emit(p, {lo = lo, n = 1, kind = .Array, role = .Value}, on) {
			return false
		}
		mj_ws(p)
		if p.err != nil {
			return false
		}
		if p.pos < p.end && p.src[p.pos] == ']' {
			end_lo := p.pos
			p.pos += 1
			p.depth -= 1
			return mj_emit(p, {lo = end_lo, n = 1, kind = .End, role = .Value}, on)
		}
		for {
			if !mj_parse_value(p, on) {
				return false
			}
			mj_ws(p)
			if p.err != nil {
				return false
			}
			if p.pos >= p.end {
				p.err = tape.Fault{at = p.end, rules = &MOCK_RULES, kind = .Truncated}
				return false
			}
			if p.src[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.src[p.pos] == ']' {
				end_lo := p.pos
				p.pos += 1
				p.depth -= 1
				return mj_emit(p, {lo = end_lo, n = 1, kind = .End, role = .Value}, on)
			}
			p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
			return false
		}
	case '"':
		tok, ok := mj_parse_string(p, .Value)
		if !ok {
			return false
		}
		return mj_emit(p, tok, on)
	case 't':
		if p.pos + 4 <= p.end && string(p.src[p.pos:p.pos + 4]) == "true" {
			lo := p.pos
			p.pos += 4
			return mj_emit(p, {lo = lo, n = 4, kind = .True, role = .Value}, on)
		}
		p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
		return false
	case 'f':
		if p.pos + 5 <= p.end && string(p.src[p.pos:p.pos + 5]) == "false" {
			lo := p.pos
			p.pos += 5
			return mj_emit(p, {lo = lo, n = 5, kind = .False, role = .Value}, on)
		}
		p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
		return false
	case 'n':
		if p.pos + 4 <= p.end && string(p.src[p.pos:p.pos + 4]) == "null" {
			lo := p.pos
			p.pos += 4
			return mj_emit(p, {lo = lo, n = 4, kind = .Null, role = .Value}, on)
		}
		p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
		return false
	case '-', '0' ..= '9':
		lo := p.pos
		if p.src[p.pos] == '-' {
			p.pos += 1
		}
		if p.pos + 1 < p.end && p.src[p.pos] == '0' && (p.src[p.pos + 1] == 'x' || p.src[p.pos + 1] == 'X') {
			p.pos += 2
			for p.pos < p.end {
				_, ok := mock_hex_val(p.src[p.pos])
				if !ok {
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
		return mj_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value}, on)
	}
	p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
	return false
}

@(private = "file")
mj_text_cb :: #force_inline proc "contextless" (h: ^typed.Text_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return typed.text_hook(h, s, t, mock_number)
}

@(private = "file")
mj_refuse_cb :: #force_inline proc "contextless" (h: ^typed.Refusing_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return typed.refusing_hook(h, s, t, mock_number)
}

@(private = "file")
mj_probe_text_cb :: #force_inline proc "contextless" (h: ^typed.Probe_Reader(typed.Text_Reader), s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return typed.probe_hook(h, s, t, mock_number)
}

@(private = "file")
mj_probe_refuse_cb :: #force_inline proc "contextless" (h: ^typed.Probe_Reader(typed.Refusing_Reader), s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return typed.probe_hook(h, s, t, mock_number)
}

@(private = "file")
mj_walk_text :: proc "contextless" (src: []u8, opts: tape.Options, h: ^typed.Text_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	max_d := int(opts.budget.depth) if opts.budget.depth != 0 else 4096
	p := Mock_Json_State(typed.Text_Reader){src = src, end = u64(len(src)), h = h, regs = regs, max_depth = max_d}
	if !mj_parse_value(&p, mj_text_cb) {
		return p.pos, p.err, p.stopped
	}
	mj_ws(&p)
	if p.err != nil {
		return p.pos, p.err, false
	}
	if p.pos < p.end {
		return p.pos, tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}, false
	}
	return p.pos, nil, false
}

@(private = "file")
mj_walk_refuse :: proc "contextless" (src: []u8, opts: tape.Options, h: ^typed.Refusing_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	max_d := int(opts.budget.depth) if opts.budget.depth != 0 else 4096
	p := Mock_Json_State(typed.Refusing_Reader){src = src, end = u64(len(src)), h = h, regs = regs, max_depth = max_d}
	ok := mj_parse_value(&p, mj_refuse_cb)
	err := p.err
	if ok {
		mj_ws(&p)
		if p.err != nil {
			err = p.err
		} else if p.pos < p.end {
			err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
		}
	}
	return p.pos, typed.refusing_end(h, err, &MOCK_RULES), p.stopped
}

@(private = "file")
mj_walk_prefix :: proc(
	src: []u8, opts: tape.Options, h: ^typed.Probe_Reader($H), regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context,
) -> (u64, tape.Error, bool) {
	max_d := int(opts.budget.depth) if opts.budget.depth != 0 else 4096
	p := Mock_Json_State(typed.Probe_Reader(H)){src = src, end = u64(len(src)), h = h, regs = regs, max_depth = max_d}
	when H == typed.Refusing_Reader {
		ok := mj_parse_value(&p, mj_probe_refuse_cb)
	} else {
		ok := mj_parse_value(&p, mj_probe_text_cb)
	}
	if !ok {
		return p.pos, p.err, p.stopped
	}
	mj_ws(&p)
	if p.err != nil {
		return p.pos, p.err, false
	}
	if p.pos < p.end {
		return p.pos, tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}, false
	}
	return p.pos, nil, false
}

// Splits a JSON array starting at `found.open` (right after `[`) into up to `len(parts)` top-level element ranges.
@(private = "file")
mj_split_list :: proc(
	src: []u8, found: typed.Parallel_List, opts: tape.Options, parts: []typed.Parallel_Part, scratch: runtime.Allocator, _: rawptr,
) -> (n_parts: int, list_close: int, ok: bool) {
	_ = scratch
	n := len(src)
	i := int(found.open)
	// Track top-level element start offsets inside `[ ... ]`.
	want := tape.chunk_count(opts.runner, n - i)
	if want < 2 {
		return 0, 0, false
	}
	want = min(want, len(parts))
	in_str := false
	esc := false
	depth := 0
	// Scan linearly to locate the matching `]` and element comma boundaries.
	elem_starts := make([dynamic]int, 0, 256, context.temp_allocator)
	defer delete(elem_starts)
	for i < n && (src[i] == ' ' || src[i] == '\t' || src[i] == '\n' || src[i] == '\r') {
		i += 1
	}
	if i >= n || src[i] == ']' {
		return 0, 0, false
	}
	append(&elem_starts, i)
	for i < n {
		c := src[i]
		if in_str {
			if esc {
				esc = false
			} else if c == '\\' {
				esc = true
			} else if c == '"' {
				in_str = false
			}
			i += 1
			continue
		}
		switch c {
		case '"':
			in_str = true
		case '{', '[':
			depth += 1
		case '}':
			if depth == 0 {
				return 0, 0, false
			}
			depth -= 1
		case ']':
			if depth == 0 {
				close_at := i
				if len(elem_starts) < 2 {
					return 0, 0, false
				}
				k := min(want, len(elem_starts))
				for p_idx in 0 ..< k {
					e_lo := p_idx * len(elem_starts) / k
					e_hi := (p_idx + 1) * len(elem_starts) / k
					from := elem_starts[e_lo]
					to := close_at if p_idx == k - 1 else elem_starts[e_hi] - 1
					for to > from && src[to] != ',' && p_idx != k - 1 {
						to -= 1
					}
					if p_idx != k - 1 && to > from && src[to] == ',' {
						// Exclude the separating comma from the part range.
					}
					parts[p_idx] = {from = from, to = to}
				}
				return k, close_at, true
			}
			depth -= 1
		case ',':
			if depth == 0 {
				j := i + 1
				for j < n && (src[j] == ' ' || src[j] == '\t' || src[j] == '\n' || src[j] == '\r') {
					j += 1
				}
				if j < n && src[j] != ']' {
					append(&elem_starts, j)
				}
			}
		case '/':
			if i + 1 < n && src[i + 1] == '*' {
				i += 2
				for i + 1 < n && !(src[i] == '*' && src[i + 1] == '/') {
					i += 1
				}
				if i + 1 >= n {
					return 0, 0, false
				}
				i += 2
				continue
			}
		}
		i += 1
	}
	return 0, 0, false
}

@(private = "file")
mj_walk_part :: proc(
	k: int, part: typed.Parallel_Part, found: typed.Parallel_List, h: ^$H, regs: ^hook.Regs, data: rawptr,
) -> typed.Part_Result {
	_, _ = k, found
	src := (^[]u8)(data)^
	p := Mock_Json_State(H){src = src, pos = u64(part.from), end = u64(part.to), h = h, regs = regs, max_depth = 4096}
	for {
		mj_ws(&p)
		if p.err != nil {
			return {err = p.err}
		}
		if p.pos >= p.end {
			break
		}
		when H == typed.Refusing_Reader {
			ok := mj_parse_value(&p, mj_refuse_cb)
		} else {
			ok := mj_parse_value(&p, mj_text_cb)
		}
		if !ok {
			return {err = p.err}
		}
		mj_ws(&p)
		if p.err != nil {
			return {err = p.err}
		}
		if p.pos >= p.end {
			break
		}
		if p.src[p.pos] == ',' {
			p.pos += 1
			continue
		}
		return {err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}}
	}
	return {}
}

@(private = "file")
mj_walk_suffix :: proc(
	src: []u8, list_close: int, opens: []tape.Kind, opts: tape.Options, h: ^$H, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context, _: rawptr,
) -> (u64, tape.Error, bool) {
	max_d := int(opts.budget.depth) if opts.budget.depth != 0 else 4096
	p := Mock_Json_State(H){src = src, pos = u64(list_close + 1), end = u64(len(src)), h = h, regs = regs, depth = len(opens), max_depth = max_d}
	when H == typed.Refusing_Reader {
		cb :: mj_refuse_cb
	} else {
		cb :: mj_text_cb
	}
	for d := len(opens) - 1; d >= 0; d -= 1 {
		kind := opens[d]
		for {
			mj_ws(&p)
			if p.err != nil {
				return p.pos, p.err, false
			}
			if p.pos >= p.end {
				return p.pos, tape.Fault{at = p.end, rules = &MOCK_RULES, kind = .Truncated}, false
			}
			close_ch: u8 = '}' if kind == .Object else ']'
			if p.src[p.pos] == close_ch {
				end_lo := p.pos
				p.pos += 1
				p.depth -= 1
				if !mj_emit(&p, {lo = end_lo, n = 1, kind = .End, role = .Value}, cb) {
					return p.pos, p.err, p.stopped
				}
				break
			}
			if p.src[p.pos] != ',' {
				return p.pos, tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}, false
			}
			p.pos += 1
			if kind == .Object {
				mj_ws(&p)
				kt, ok := mj_parse_string(&p, .Key)
				if !ok {
					return p.pos, p.err, false
				}
				if !mj_emit(&p, kt, cb) {
					return p.pos, p.err, p.stopped
				}
				mj_ws(&p)
				if p.pos >= p.end || p.src[p.pos] != ':' {
					return p.pos, tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char if p.pos < p.end else .Truncated}, false
				}
				p.pos += 1
			}
			if !mj_parse_value(&p, cb) {
				return p.pos, p.err, p.stopped
			}
		}
	}
	mj_ws(&p)
	if p.err != nil {
		return p.pos, p.err, false
	}
	if p.pos < p.end {
		return p.pos, tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}, false
	}
	return p.pos, nil, false
}

// Format-free JSON-like unmarshal entry point (supports parallel spine when `opts.runner != nil`, and `.Refuse`).
mock_json_unmarshal :: proc(
	src: []u8,
	target: ^$T,
	uopts := typed.Unmarshal_Options{},
	opts := tape.Options{},
	allocator := context.allocator,
	fmt_desc: ^tape.Format = nil,
	tag := "json",
) -> tape.Error {
	f := fmt_desc if fmt_desc != nil else &MOCK_JSON_FMT
	dups := f.dups if opts.dups == .Default else opts.dups
	if opts.runner != nil {
		s := src
		if dups == .Refuse {
			if typed.read_parallel_spine(
				src, target, T, f, &MOCK_RULES, tag, opts, uopts, allocator, 4096,
				typed.Refusing_Reader, mj_walk_prefix, mj_split_list, mj_walk_part, mj_walk_suffix, &s,
			) {
				return nil
			}
		} else {
			if typed.read_parallel_spine(
				src, target, T, f, &MOCK_RULES, tag, opts, uopts, allocator, 4096,
				typed.Text_Reader, mj_walk_prefix, mj_split_list, mj_walk_part, mj_walk_suffix, &s,
			) {
				return nil
			}
		}
	}
	if dups == .Refuse {
		return typed.read(src, target, T, f, tag, opts, uopts, allocator, typed.Refusing_Reader, mj_walk_refuse)
	}
	return typed.read(src, target, T, f, tag, opts, uopts, allocator, typed.Text_Reader, mj_walk_text)
}

// ---------------------------------------------------------------------------
// Mock CSV / TSV tabular cells walker (exercises `Cells_Reader` & `read_parallel_list`)
// ---------------------------------------------------------------------------

Mock_Dsv_Cfg :: struct {
	src:       []u8,
	sep:       u8,
	no_header: bool,
	header:    []tape.Token,
}

// The serial walk has no user data slot, so each test thread hands it the mock DSV settings here.
@(private = "file", thread_local)
g_dsv_cfg: Mock_Dsv_Cfg

@(private = "file")
mdsv_cell_bit :: #force_inline proc "contextless" (c: int) -> u64 {
	return u64(1) << (u64(min(c, hook.COLUMN_BITS)) & 63)
}

// Parses one CSV/TSV cell starting at `pos` up to `sep`, `\n`, `\r\n`, or `end`.
@(private = "file")
mdsv_parse_cell :: proc "contextless" (src: []u8, pos_in, end: int, sep: u8, role: tape.Role) -> (tok: tape.Token, next_pos: int, eol: bool, err: tape.Error) {
	i := pos_in
	if i < end && src[i] == '"' {
		i += 1
		lo := i
		sp := tape.SPELLING_QUOTED
		for i < end {
			if src[i] == '"' {
				if i + 1 < end && src[i + 1] == '"' {
					sp |= tape.SPELLING_DECODE | SPELLING_CSV
					i += 2
					continue
				}
				hi := i
				i += 1
				if i < end && src[i] == sep {
					return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = .String, role = role, spelling = sp}, i + 1, false, nil
				}
				if i >= end || src[i] == '\n' || (src[i] == '\r' && i + 1 < end && src[i + 1] == '\n') {
					if i < end && src[i] == '\r' {
						i += 1
					}
					if i < end && src[i] == '\n' {
						i += 1
					}
					return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = .String, role = role, spelling = sp}, i, true, nil
				}
				return {}, i, false, tape.Fault{at = u64(i), rules = &MOCK_RULES, kind = .Bad_Char}
			}
			i += 1
		}
		return {}, end, false, tape.Fault{at = u64(end), rules = &MOCK_RULES, kind = .Truncated}
	}
	lo := i
	for i < end && src[i] != sep && src[i] != '\n' && src[i] != '\r' {
		if src[i] == '"' {
			return {}, i, false, tape.Fault{at = u64(i), rules = &MOCK_RULES, kind = .Bad_Char}
		}
		i += 1
	}
	hi := i
	kind := tape.Kind.Null if (role == .Value && hi == lo) else tape.Kind.String
	if i < end && src[i] == sep {
		return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = kind, role = role}, i + 1, false, nil
	}
	if i < end && src[i] == '\r' {
		i += 1
	}
	if i < end && src[i] == '\n' {
		i += 1
	}
	return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = kind, role = role}, i, true, nil
}

@(private = "file")
mdsv_parse_row_tokens :: proc(src: []u8, pos_in, end: int, sep: u8, role: tape.Role, out: ^[dynamic]tape.Token) -> (next_pos: int, err: tape.Error) {
	clear(out)
	pos := pos_in
	for {
		tok, np, eol, cerr := mdsv_parse_cell(src, pos, end, sep, role)
		if cerr != nil {
			return np, cerr
		}
		append(out, tok)
		pos = np
		if eol {
			return pos, nil
		}
		if pos >= end {
			// Trailing separator produced an empty trailing cell.
			append(out, tape.Token{lo = u64(pos), n = 0, kind = .Null if role == .Value else .String, role = role})
			return pos, nil
		}
	}
}

@(private = "file")
mdsv_walk_rows :: proc(
	src: []u8, from, to: int, sep: u8, header: []tape.Token, no_header: bool, h: ^typed.Cells_Reader, regs: ^hook.Regs, emit_root: bool,
) -> (u64, tape.Error, bool) {
	h.replay.fixed = true
	s := regs^
	a: hook.Action
	if emit_root {
		s, a = typed.cells_hook(h, s, {lo = 0, n = 1, kind = .Array, role = .Value}, mock_number)
		if a == .Stop {
			regs^ = s
			return 0, nil, true
		}
		if a == .Rest || a == .Skip {
			regs^ = s
			return u64(to), nil, false
		}
	}

	learnt := false
	columns := ~u64(0)
	taken := u64(0)
	row_buf := make([dynamic]tape.Token, 0, max(len(header), 16), h.scratch)
	defer delete(row_buf)

	pos := from
	for pos < to {
		row_lo := pos
		np, rerr := mdsv_parse_row_tokens(src, pos, to, sep, .Value, &row_buf)
		if rerr != nil {
			regs^ = s
			return u64(np), rerr, false
		}
		pos = np
		if no_header {
			s, a = typed.cells_hook(h, s, {lo = u64(row_lo), n = 1, kind = .Array, role = .Value}, mock_number)
			if a == .Stop {
				regs^ = s
				return u64(row_lo), nil, true
			}
			if a != .Skip && a != .Rest {
				for cell in row_buf {
					s, a = typed.cells_hook(h, s, cell, mock_number)
					if a == .Stop {
						regs^ = s
						return cell.lo, nil, true
					}
				}
				s, a = typed.cells_hook(h, s, {lo = u64(pos), n = 1, kind = .End, role = .Value}, mock_number)
				if a == .Stop {
					regs^ = s
					return u64(pos), nil, true
				}
			}
			continue
		}

		// Header-mapped object row.
		if len(row_buf) != len(header) {
			regs^ = s
			return u64(row_lo), tape.Fault{at = u64(row_lo), rules = &MOCK_RULES, kind = .Bad_Char}, false
		}
		s, a = typed.cells_hook(h, s, {lo = u64(row_lo), n = 1, kind = .Object, role = .Value}, mock_number)
		if a == .Stop {
			regs^ = s
			return u64(row_lo), nil, true
		}
		if a == .Rest {
			regs^ = s
			return u64(to), nil, false
		}
		if a == .Skip {
			s, _ = typed.cells_hook(h, s, {lo = u64(pos), n = 1, kind = .End, role = .Value}, mock_number)
			continue
		}
		if h.replay.replays {
			for cell, c in row_buf {
				if columns & mdsv_cell_bit(c) == 0 {
					continue
				}
				s, a = typed.cells_hook(h, s, cell, mock_number)
				if a == .Stop {
					regs^ = s
					return cell.lo, nil, true
				}
			}
		} else {
			for cell, c in row_buf {
				if learnt && columns & mdsv_cell_bit(c) == 0 {
					h.dropped += 1
					continue
				}
				s, a = typed.cells_hook(h, s, header[c], mock_number)
				if a == .Stop {
					regs^ = s
					return header[c].lo, nil, true
				}
				if a == .Skip {
					continue
				}
				if !learnt {
					taken |= mdsv_cell_bit(c)
				}
				s, a = typed.cells_hook(h, s, cell, mock_number)
				if a == .Stop {
					regs^ = s
					return cell.lo, nil, true
				}
			}
			if !learnt {
				if h.alike {
					columns = taken | ~(mdsv_cell_bit(len(header)) - 1) if len(header) < hook.COLUMN_BITS else taken
				}
				learnt = true
			}
		}
		s, a = typed.cells_hook(h, s, {lo = u64(pos), n = 1, kind = .End, role = .Value}, mock_number)
		if a == .Stop {
			regs^ = s
			return u64(pos), nil, true
		}
	}
	if emit_root {
		s, _ = typed.cells_hook(h, s, {lo = u64(to), n = 1, kind = .End, role = .Value}, mock_number)
	}
	regs^ = s
	return u64(to), nil, false
}

@(private = "file")
mdsv_walk_serial :: proc "contextless" (src: []u8, _: tape.Options, h: ^typed.Cells_Reader, regs: ^hook.Regs, _: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	context = ctx^
	cfg := g_dsv_cfg
	from := 0
	hdr: [dynamic]tape.Token
	hdr.allocator = h.scratch
	defer delete(hdr)
	if !cfg.no_header && len(src) > 0 {
		np, err := mdsv_parse_row_tokens(src, 0, len(src), cfg.sep, .Key, &hdr)
		if err != nil {
			return u64(np), err, false
		}
		from = np
	}
	return mdsv_walk_rows(src, from, len(src), cfg.sep, hdr[:], cfg.no_header, h, regs, true)
}

@(private = "file")
mdsv_walk_part :: proc(k: int, part: typed.Parallel_Part, h: ^typed.Cells_Reader, regs: ^hook.Regs, data: rawptr) -> typed.Part_Result {
	_ = k
	cfg := (^Mock_Dsv_Cfg)(data)
	_, err, _ := mdsv_walk_rows(cfg.src, part.from, part.to, cfg.sep, cfg.header, cfg.no_header, h, regs, false)
	return {err = err}
}

// Splits CSV/TSV rows (past header) into balanced `Parallel_Part` slices on unquoted line breaks.
@(private = "file")
mdsv_split_rows :: proc(src: []u8, from: int, want: int, parts: []typed.Parallel_Part) -> int {
	n := len(src)
	if from >= n || want < 2 {
		return 0
	}
	k := min(want, len(parts))
	span := n - from
	cur := from
	made := 0
	for p_idx in 0 ..< k {
		if cur >= n {
			break
		}
		if p_idx == k - 1 {
			parts[made] = {from = cur, to = n}
			made += 1
			break
		}
		target := from + (p_idx + 1) * span / k
		if target <= cur {
			continue
		}
		// Advance from `cur` to the first unquoted `\n` at or after `target`.
		in_q := false
		pos := cur
		cut := -1
		for pos < n {
			b := src[pos]
			if b == '"' {
				in_q = !in_q
			} else if b == '\n' && !in_q && pos >= target {
				cut = pos + 1
				break
			}
			pos += 1
		}
		if cut < 0 || cut >= n {
			parts[made] = {from = cur, to = n}
			made += 1
			break
		}
		parts[made] = {from = cur, to = cut}
		made += 1
		cur = cut
	}
	return made
}

mock_dsv_unmarshal :: proc(
	src: []u8,
	target: ^$T,
	sep: u8 = ',',
	no_header := false,
	uopts := typed.Unmarshal_Options{},
	opts := tape.Options{},
	allocator := context.allocator,
) -> tape.Error {
	if opts.runner != nil && len(src) >= tape.PARALLEL_FROM && typed.parallel_list_ready(target, T, &MOCK_DSV_FMT, "csv", opts, uopts, allocator) {
		hdr := make([dynamic]tape.Token, 0, 16, context.temp_allocator)
		defer delete(hdr)
		from := 0
		hdr_ok := true
		if !no_header && len(src) > 0 {
			np, herr := mdsv_parse_row_tokens(src, 0, len(src), sep, .Key, &hdr)
			if herr != nil {
				hdr_ok = false
			} else {
				from = np
			}
		}
		if hdr_ok {
			parts: [typed.MAX_PARALLEL_PARTS]typed.Parallel_Part
			want := tape.chunk_count(opts.runner, len(src) - from)
			n_parts := mdsv_split_rows(src, from, want, parts[:])
			if n_parts >= 2 {
				cfg := Mock_Dsv_Cfg{src = src, sep = sep, no_header = no_header, header = hdr[:]}
				if typed.read_parallel_list(
					src, target, T, &MOCK_DSV_FMT, &MOCK_RULES, "csv", opts, uopts, allocator,
					parts[:n_parts], typed.Cells_Reader, mdsv_walk_part, &cfg,
				) {
					return nil
				}
			}
		}
	}
	g_dsv_cfg = {src = src, sep = sep, no_header = no_header}
	return typed.read(src, target, T, &MOCK_DSV_FMT, "csv", opts, uopts, allocator, typed.Cells_Reader, mdsv_walk_serial)
}
