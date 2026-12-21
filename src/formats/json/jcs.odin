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
	depth:    u64,
	stack:    [^]Jcs_Obj,
	held:     int,
	objs_len: int,
	key_buf:  [dynamic]u8,
}

// Validates that `src` is a strict RFC 8785 JCS canonical JSON document.
// Refuses BOM, insignificant whitespace, non-canonical escapes, non-ES6/non-finite/overflow numbers,
// invalid UTF-8, lone surrogates, duplicate keys, and object keys out of UTF-16 code-unit order.
// Runs single-threaded (`opts.runner` ignored) and rejects `opts.dups` other than `.Default`/`.Refuse`.
@(require_results)
validate_jcs :: proc(src: []u8, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if e := tape.options_refused(&FORMATS[.Json], opts); e != nil {
		return e
	}
	if opts.dups != .Default && opts.dups != .Refuse {
		return tape.Bad_Option{"dups"}
	}
	if opts.tolerate != {} {
		return tape.Bad_Option{"tolerate"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	if spell.bom_length(src) > 0 {
		return tape.Fault{at = 0, rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Jcs_Bom)}
	}
	m: hook.Read_Budget
	a, _ := hook.read_budget(&m, opts, allocator)
	local: [JCS_INLINE_OBJS]Jcs_Obj = ---
	h := Jcs_Hook{src = src, ctx = context, stack = &local[0], held = JCS_INLINE_OBJS}
	h.ctx.allocator = a
	defer {
		hook.free_stack(h.stack, h.held, JCS_INLINE_OBJS, a)
		context = h.ctx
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
	if h.objs_len == h.held {
		context = h.ctx
		if err := hook.grow_stack(&h.stack, &h.held, JCS_INLINE_OBJS, h.ctx.allocator); err != nil {
			h.err = err
			return false
		}
	}
	h.stack[h.objs_len] = {depth = h.depth, key_buf_mark = len(h.key_buf)}
	h.objs_len += 1
	return true
}

@(private = "file")
jcs_top_obj :: #force_inline proc "contextless" (h: ^Jcs_Hook) -> ^Jcs_Obj {
	return &h.stack[h.objs_len - 1]
}

@(private = "file")
jcs_pop_obj :: #force_inline proc "contextless" (h: ^Jcs_Hook) {
	if h.objs_len > 0 && h.stack[h.objs_len - 1].depth == h.depth {
		top := &h.stack[h.objs_len - 1]
		if len(h.key_buf) != top.key_buf_mark {
			context = h.ctx
			resize(&h.key_buf, top.key_buf_mark)
		}
		h.objs_len -= 1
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

// Formats parsed number `num` (or wide decimal `raw`) in RFC 8785 ES6 `Number::toString` form.
@(private, cold)
format_number_jcs :: proc "contextless" (num: spell.Number, raw: []u8, buf: ^[write.NUMBER_ROOM]u8) -> (string, bool) {
	f: f64
	switch num.kind {
	case .Int:
		iv := i64(num.bits)
		if iv >= -(1 << 53) && iv <= (1 << 53) {
			return string(buf[:spell.put_i64(&buf[0], iv)]), true
		}
		f = f64(iv)
	case .Uint:
		if num.bits <= (1 << 53) {
			return string(buf[:spell.put_u64(&buf[0], num.bits)]), true
		}
		f = f64(num.bits)
	case .Float:
		f = transmute(f64)num.bits
	case .Wide:
		f = spell.wide_double(raw)
	}
	return spell.format_f64_jcs(f, buf[:])
}

// Verifies that JSON number token `t` matches ES6 `Number::toString` byte-for-byte.
@(private = "file")
jcs_check_number :: #force_no_inline proc "contextless" (h: ^Jcs_Hook, t: tape.Token) -> bool {
	raw := h.src[t.lo:][:t.n]
	num, nok := spell.number_strict(h.src, t.lo, t.lo + u64(t.n))
	buf: [write.NUMBER_ROOM]u8
	canon: string
	ok: bool
	if nok {
		canon, ok = format_number_jcs(num, raw, &buf)
	}
	if !ok || canon != string(raw) {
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
		if u64(t.n) > u64(max(int) - cur_off) {
			h.err = runtime.Allocator_Error.Out_Of_Memory
			return false
		}
		if err := resize(&h.key_buf, cur_off + int(t.n)); err != nil {
			h.err = err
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
