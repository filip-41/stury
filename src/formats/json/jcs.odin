package json

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Strict RFC 8785 JCS validation over JSON text (`validate_jcs`).

@(private = "file")
Jcs_Obj :: struct {
	depth:        u64,
	prev_lo:      u64,
	prev_n:       int,
	key_buf_mark: int,
	has_prev:     bool,
	prev_escaped: bool,
}

@(private = "file")
JCS_INLINE_OBJS :: 64

@(private = "file")
Jcs_Hook :: struct {
	protocol:    hook.Protocol({}, hook.Unused, hook.Unused, hook.Unused),
	src:         []u8,
	err:         tape.Error,
	ctx:         runtime.Context,
	prev_end:    u64,
	depth:       u64,
	inline_objs: [JCS_INLINE_OBJS]Jcs_Obj,
	objs_len:    int,
	objs_heap:   [dynamic]Jcs_Obj,
	key_buf:     [dynamic]u8,
}

// Validates that `src` is a strict RFC 8785 JCS canonical JSON document.
// Refuses BOM, insignificant whitespace, non-canonical escapes, non-ES6/non-finite/overflow numbers,
// invalid UTF-8, lone surrogates, duplicate keys, and object keys out of UTF-16 code-unit order.
@(require_results)
validate_jcs :: proc(src: []u8, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if e := tape.options_refused(&FORMATS[.Json], opts); e != nil {
		return e
	}
	if opts.tolerate != {} {
		return tape.Bad_Option{"tolerate"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		return tape.Fault{at = 0, rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Jcs_Bom)}
	}
	m: hook.Read_Budget
	a := hook.read_budget(&m, opts, allocator)
	h := Jcs_Hook{src = src, ctx = context}
	h.ctx.allocator = a
	defer {
		context = h.ctx
		delete(h.objs_heap)
		delete(h.key_buf)
	}
	regs: hook.Regs
	_, err, _ := walk(src, .Json, opts, &h, &regs, jcs_hook, a)
	if h.err != nil {
		return hook.memory_budget_error(&m.main, h.err)
	}
	if err != nil {
		return hook.memory_budget_error(&m.main, err)
	}
	if h.prev_end < u64(len(src)) {
		return tape.Fault{at = h.prev_end, rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Jcs_Whitespace)}
	}
	return nil
}

@(private = "file")
jcs_fault :: #force_inline proc "contextless" (h: ^Jcs_Hook, at: u64, kind: tape.Fault_Kind, detail: Detail) -> hook.Action {
	h.err = tape.Fault{at = at, rules = &RULES, kind = kind, detail = u8(detail)}
	return .Stop
}

@(private = "file")
jcs_hook :: #force_inline proc "contextless" (h: ^Jcs_Hook, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	tok_start := t.lo - 1 if t.kind == .String else t.lo
	tok_end := (t.lo + u64(t.n) + 1) if t.kind == .String else (t.lo + u64(t.n))
	for i := h.prev_end; i < tok_start; i += 1 {
		b := h.src[i]
		if b != ':' && b != ',' {
			return s, jcs_fault(h, i, .Bad_Char, .Jcs_Whitespace)
		}
	}
	h.prev_end = tok_end

	#partial switch t.kind {
	case .Object:
		h.depth += 1
		if !jcs_push_obj(h) {
			return s, .Stop
		}
	case .Array:
		h.depth += 1
	case .End:
		jcs_pop_obj(h)
		h.depth -= 1
	case .Number:
		if !jcs_check_number(h, t) {
			return s, .Stop
		}
	case .String:
		if t.spelling & tape.SPELLING_DECODE != 0 {
			if bad_at, ok := jcs_check_escapes(h.src[t.lo:][:t.n]); !ok {
				return s, jcs_fault(h, t.lo + u64(bad_at), .Bad_Escape, .Jcs_Escape)
			}
		}
		if t.role == .Key {
			if !jcs_check_key(h, t) {
				return s, .Stop
			}
		}
	}
	return s, .Next
}

@(private = "file")
jcs_push_obj :: #force_no_inline proc "contextless" (h: ^Jcs_Hook) -> bool {
	obj := Jcs_Obj{depth = h.depth, key_buf_mark = len(h.key_buf)}
	if len(h.objs_heap) == 0 && h.objs_len < JCS_INLINE_OBJS {
		h.inline_objs[h.objs_len] = obj
		h.objs_len += 1
		return true
	}
	context = h.ctx
	if len(h.objs_heap) == 0 {
		if _, err := append(&h.objs_heap, ..h.inline_objs[:h.objs_len]); err != nil {
			h.err = err
			return false
		}
		h.objs_len = 0
	}
	if _, err := append(&h.objs_heap, obj); err != nil {
		h.err = err
		return false
	}
	return true
}

@(private = "file")
jcs_top_obj :: #force_inline proc "contextless" (h: ^Jcs_Hook) -> ^Jcs_Obj {
	if len(h.objs_heap) > 0 {
		return &h.objs_heap[len(h.objs_heap) - 1]
	}
	return &h.inline_objs[h.objs_len - 1]
}

@(private = "file")
jcs_pop_obj :: #force_inline proc "contextless" (h: ^Jcs_Hook) {
	if len(h.objs_heap) > 0 {
		top := &h.objs_heap[len(h.objs_heap) - 1]
		if top.depth == h.depth {
			context = h.ctx
			if len(h.key_buf) != top.key_buf_mark {
				resize(&h.key_buf, top.key_buf_mark)
			}
			pop(&h.objs_heap)
		}
		return
	}
	if h.objs_len > 0 {
		top := &h.inline_objs[h.objs_len - 1]
		if top.depth == h.depth {
			if len(h.key_buf) != top.key_buf_mark {
				context = h.ctx
				resize(&h.key_buf, top.key_buf_mark)
			}
			h.objs_len -= 1
		}
	}
}

// Verifies that every escape inside JSON string body `raw` conforms to RFC 8785 §3.2.2.2.
@(private = "file", cold)
jcs_check_escapes :: #force_no_inline proc "contextless" (raw: []u8) -> (int, bool) #no_bounds_check {
	for i := 0; i < len(raw); i += 1 {
		if raw[i] != '\\' {
			continue
		}
		if i + 1 >= len(raw) {
			return i, false
		}
		switch raw[i + 1] {
		case '"', '\\', 'b', 'f', 'n', 'r', 't':
			i += 1
		case 'u':
			if i + 5 >= len(raw) {
				return i, false
			}
			// RFC 8785 §3.2.2.2 allows `\u00xx` only for 0x00..0x1F except 0x08/0x09/0x0A/0x0C/0x0D, lowercase hex.
			if raw[i + 2] != '0' || raw[i + 3] != '0' {
				return i, false
			}
			hi, lo := raw[i + 4], raw[i + 5]
			if hi != '0' && hi != '1' {
				return i, false
			}
			val, ok := hex_nibble_lower(lo)
			if !ok {
				return i, false
			}
			code := (int(hi - '0') << 4) | val
			switch code {
			case 0x08, 0x09, 0x0a, 0x0c, 0x0d:
				return i, false
			}
			i += 5
		case:
			return i, false
		}
	}
	return 0, true
}

@(private = "file")
hex_nibble_lower :: #force_inline proc "contextless" (c: u8) -> (int, bool) {
	if c >= '0' && c <= '9' {
		return int(c - '0'), true
	}
	if c >= 'a' && c <= 'f' {
		return int(c - 'a' + 10), true
	}
	return 0, false
}

// Verifies that JSON number token `t` matches ES6 `Number::toString` byte-for-byte.
@(private = "file")
jcs_check_number :: #force_no_inline proc "contextless" (h: ^Jcs_Hook, t: tape.Token) -> bool {
	raw := h.src[t.lo:][:t.n]
	num, nok := spell.number_strict(h.src, t.lo, t.lo + u64(t.n))
	if !nok {
		jcs_fault(h, t.lo, .Bad_Number, .Jcs_Number)
		return false
	}
	buf: [40]u8
	canon: string
	have_canon := false
	f: f64
	switch num.kind {
	case .Int:
		v := i64(num.bits)
		abs := 0 - u64(v) if v < 0 else u64(v)
		if abs <= (1 << 53) {
			canon = string(buf[:spell.put_i64(&buf[0], v)])
			have_canon = true
		} else {
			f = f64(v)
		}
	case .Uint:
		v := num.bits
		if v <= (1 << 53) {
			canon = string(buf[:spell.put_u64(&buf[0], v)])
			have_canon = true
		} else {
			f = f64(v)
		}
	case .Float:
		f = transmute(f64)num.bits
	case .Wide:
		f = spell.wide_double(raw)
	}
	if !have_canon {
		ok: bool
		canon, ok = spell.format_f64_jcs(f, buf[:])
		if !ok {
			jcs_fault(h, t.lo, .Bad_Number, .Jcs_Number)
			return false
		}
	}
	if canon != string(raw) {
		jcs_fault(h, t.lo, .Bad_Number, .Jcs_Number)
		return false
	}
	return true
}

// Verifies strict UTF-16 code-unit key ordering and uniqueness for the current open object.
@(private = "file")
jcs_check_key :: #force_no_inline proc "contextless" (h: ^Jcs_Hook, t: tape.Token) -> bool {
	top := jcs_top_obj(h)
	cur_escaped := t.spelling & tape.SPELLING_DECODE != 0
	cur_off := len(h.key_buf)
	cur_str: string
	if !cur_escaped {
		cur_str = string(h.src[t.lo:][:t.n])
	} else {
		context = h.ctx
		if resize(&h.key_buf, cur_off + int(t.n)) != nil {
			h.err = runtime.Allocator_Error.Out_Of_Memory
			return false
		}
		node := tape.Node{lo = t.lo, n = t.n, kind = t.kind, role = t.role, spelling = t.spelling}
		decoded, ok := text_decoded(h.src, node, h.key_buf[cur_off:], nil)
		if !ok {
			jcs_fault(h, t.lo, .Bad_Escape, .Jcs_Escape)
			return false
		}
		cur_str = decoded
	}

	if top.has_prev {
		prev_str := string(h.key_buf[top.key_buf_mark:][:top.prev_n]) if top.prev_escaped else string(h.src[top.prev_lo:][:top.prev_n])
		if !write.name_less_utf16(prev_str, cur_str) {
			if prev_str == cur_str {
				jcs_fault(h, t.lo, .Duplicate_Key, .None)
			} else {
				jcs_fault(h, t.lo, .Bad_Char, .Jcs_Key_Order)
			}
			return false
		}
	}

	top.has_prev = true
	context = h.ctx
	if !cur_escaped {
		top.prev_escaped = false
		top.prev_lo = t.lo
		top.prev_n = int(t.n)
		resize(&h.key_buf, top.key_buf_mark)
	} else {
		cur_len := len(cur_str)
		if top.key_buf_mark != cur_off && cur_len > 0 {
			copy(h.key_buf[top.key_buf_mark:], h.key_buf[cur_off:cur_off + cur_len])
		}
		top.prev_escaped = true
		top.prev_n = cur_len
		resize(&h.key_buf, top.key_buf_mark + cur_len)
	}
	return true
}
