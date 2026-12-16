package query

import "core:strings"
import "core:unicode/utf8"

// Shared text, case conversion, padding, and iterative scalar type-inference helpers.

Case_Style :: enum u8 {
	Snake,
	Camel,
	Kebab,
	Pascal,
}

// Literal (non-regex) string replacement of every occurrence of `old` with `repl`.
// Empty `old` or no match returns `retain(v)` with zero allocation.
@(require_results)
replace_literal :: proc(h: ^Heap, v: Value, old, repl: string) -> (res: Value, status: Status) {
	s := text_of(v)
	if len(old) == 0 {
		return retain(v), .Ok
	}
	first := strings.index(s, old)
	if first < 0 {
		return retain(v), .Ok
	}
	alloc := heap_allocator(h)
	out := make([dynamic]u8, 0, len(s), alloc)
	defer delete(out)
	if _, err := append(&out, s[:first]); err != nil { return NULL, fail_memory(h) }
	if len(repl) > max(int) - len(out) { return NULL, fail_memory(h) }
	if _, err := append(&out, repl); err != nil { return NULL, fail_memory(h) }
	rest := s[first + len(old):]
	for {
		idx := strings.index(rest, old)
		if idx < 0 {
			if _, err := append(&out, rest); err != nil { return NULL, fail_memory(h) }
			break
		}
		if _, err := append(&out, rest[:idx]); err != nil { return NULL, fail_memory(h) }
		if len(repl) > max(int) - len(out) { return NULL, fail_memory(h) }
		if _, err := append(&out, repl); err != nil { return NULL, fail_memory(h) }
		rest = rest[idx + len(old):]
	}
	return text_value(h, string(out[:]))
}

@(private = "file")
is_ascii_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v'
}

// Trims leading/trailing ASCII whitespace and collapses internal runs of ASCII whitespace to `' '`.
@(require_results)
clean_whitespace :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	s := text_of(v)
	// Fast check: if already clean (no leading/trailing ws, no non-space ws, no double space), return `retain(v)`.
	clean := true
	if len(s) > 0 && (is_ascii_ws(s[0]) || is_ascii_ws(s[len(s) - 1])) {
		clean = false
	} else {
		prev_sp := false
		for i in 0 ..< len(s) {
			c := s[i]
			if is_ascii_ws(c) {
				if c != ' ' || prev_sp {
					clean = false
					break
				}
				prev_sp = true
			} else {
				prev_sp = false
			}
		}
	}
	if clean {
		return retain(v), .Ok
	}

	alloc := heap_allocator(h)
	out := make([dynamic]u8, 0, len(s), alloc)
	defer delete(out)
	in_ws := false
	for i in 0 ..< len(s) {
		c := s[i]
		if is_ascii_ws(c) {
			if len(out) > 0 {
				in_ws = true
			}
			continue
		}
		if in_ws {
			if _, err := append(&out, ' '); err != nil { return NULL, fail_memory(h) }
			in_ws = false
		}
		if _, err := append(&out, c); err != nil { return NULL, fail_memory(h) }
	}
	return text_value(h, string(out[:]))
}

// Codepoint-aware left or right padding of `v` to `width` codepoints using `pad` (defaults to `" "` if empty).
// Allocates exact output size in one `make_text` call with overflow guards.
@(require_results)
pad_string :: proc(h: ^Heap, v: Value, width: int, pad: string, left: bool) -> (res: Value, status: Status) {
	if width < 0 {
		return NULL, raise_text(h, "pad: width must be non-negative")
	}
	s := text_of(v)
	cur_len := utf8.rune_count_in_string(s)
	if cur_len >= width {
		return retain(v), .Ok
	}
	fill := pad if len(pad) > 0 else " "
	fill_runes := utf8.rune_count_in_string(fill)
	if fill_runes <= 0 {
		return retain(v), .Ok
	}
	need := width - cur_len
	full_reps := need / fill_runes
	rem_runes := need % fill_runes

	tail_bytes := 0
	if rem_runes > 0 {
		rc := 0
		for _, off in fill {
			if rc == rem_runes {
				tail_bytes = off
				break
			}
			rc += 1
		}
		if tail_bytes == 0 {
			tail_bytes = len(fill)
		}
	}

	// Overflow-safe total byte calculation.
	max_bytes := max(int) - len(s) - tail_bytes
	if max_bytes < 0 || (len(fill) > 0 && full_reps > max_bytes / len(fill)) {
		return NULL, fail_memory(h)
	}
	pad_bytes := full_reps * len(fill) + tail_bytes
	total := len(s) + pad_bytes

	tv, dst := make_text(h, total) or_return
	off := 0
	write_fill :: proc "contextless" (dst: [^]u8, off: ^int, fill: string, full_reps, tail_bytes: int) {
		for _ in 0 ..< full_reps {
			copy(dst[off^:off^ + len(fill)], fill)
			off^ += len(fill)
		}
		if tail_bytes > 0 {
			copy(dst[off^:off^ + tail_bytes], fill[:tail_bytes])
			off^ += tail_bytes
		}
	}
	if left {
		write_fill(dst, &off, fill, full_reps, tail_bytes)
		copy(dst[off:off + len(s)], s)
	} else {
		copy(dst[off:off + len(s)], s)
		off += len(s)
		write_fill(dst, &off, fill, full_reps, tail_bytes)
	}
	return tv, .Ok
}

// ASCII-aware identifier case converter (`snake_case`, `camelCase`, `kebab-case`, `PascalCase`).
// Splits on `_`, `-`, whitespace, and camelCase/acronym transitions (`HTTPServer` -> `http_server`).
@(require_results)
convert_case :: proc(h: ^Heap, s: string, style: Case_Style) -> (res: Value, status: Status) {
	is_upper :: #force_inline proc "contextless" (c: u8) -> bool { return c >= 'A' && c <= 'Z' }
	is_lower :: #force_inline proc "contextless" (c: u8) -> bool { return c >= 'a' && c <= 'z' }
	is_digit :: #force_inline proc "contextless" (c: u8) -> bool { return c >= '0' && c <= '9' }
	is_sep   :: #force_inline proc "contextless" (c: u8) -> bool { return c == '_' || c == '-' || c == ' ' || c == '\t' || c == '\r' || c == '\n' }
	to_low   :: #force_inline proc "contextless" (c: u8) -> u8   { return c + ('a' - 'A') if is_upper(c) else c }
	to_up    :: #force_inline proc "contextless" (c: u8) -> u8   { return c - ('a' - 'A') if is_lower(c) else c }

	alloc := heap_allocator(h)
	out := make([dynamic]u8, 0, len(s) + 8, alloc)
	defer delete(out)

	word_idx := 0
	i := 0
	for i < len(s) {
		for i < len(s) && is_sep(s[i]) {
			i += 1
		}
		if i >= len(s) {
			break
		}
		w_start := i
		i += 1
		for i < len(s) && !is_sep(s[i]) {
			prev := s[i - 1]
			cur := s[i]
			next: u8 = s[i + 1] if i + 1 < len(s) else 0
			if (is_lower(prev) || is_digit(prev)) && is_upper(cur) {
				break
			}
			if is_upper(prev) && is_upper(cur) && is_lower(next) {
				break
			}
			i += 1
		}
		word := s[w_start:i]
		switch style {
		case .Snake, .Kebab:
			if word_idx > 0 {
				sep: u8 = '_' if style == .Snake else '-'
				if _, err := append(&out, sep); err != nil { return NULL, fail_memory(h) }
			}
			for k in 0 ..< len(word) {
				if _, err := append(&out, to_low(word[k])); err != nil { return NULL, fail_memory(h) }
			}
		case .Camel, .Pascal:
			cap_first := style == .Pascal || word_idx > 0
			for k in 0 ..< len(word) {
				ch := to_up(word[k]) if (k == 0 && cap_first) else to_low(word[k])
				if _, err := append(&out, ch); err != nil { return NULL, fail_memory(h) }
			}
		}
		word_idx += 1
	}
	return text_value(h, string(out[:]))
}

// Iteratively infers JSON scalar types (`null`, `true`, `false`, strict RFC 8259 numbers) from string values,
// walking nested arrays and objects on an explicit heap stack bounded by `depth_limit(h)`.
@(require_results)
infer_type :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	t := type_of(v)
	if t == .String {
		return infer_scalar_string(h, v)
	}
	if t != .Array && t != .Object {
		return retain(v), .Ok
	}

	Frame :: struct {
		src:      Value, // owned built container
		dst:      Value, // owned destination container
		key:      Value, // owned key in parent object (ABSENT for array parent)
		idx:      int,
		is_array: bool,
	}

	limit := depth_limit(h)
	alloc := heap_allocator(h)
	stack := make([dynamic]Frame, 0, 16, alloc)
	defer {
		for f in stack {
			release(h, f.src)
			release(h, f.dst)
			release(h, f.key)
		}
		delete(stack)
	}

	open_frame :: proc(h: ^Heap, stack: ^[dynamic]Frame, val, key: Value, limit: int) -> Status {
		if len(stack) > limit {
			return fail(h, .Depth, .None)
		}
		is_arr := type_of(val) == .Array
		src := built(h, val) or_return
		dst: Value
		dst_st: Status
		if is_arr {
			dst, dst_st = make_array(h, len(items_of(src)))
		} else {
			dst, dst_st = make_object(h, len(entries_of(src)))
		}
		if dst_st != .Ok {
			release(h, src)
			return dst_st
		}
		if _, aerr := append(stack, Frame{src = src, dst = dst, key = retain(key), idx = 0, is_array = is_arr}); aerr != nil {
			release(h, src)
			release(h, dst)
			release(h, key)
			return fail_memory(h)
		}
		return .Ok
	}

	open_frame(h, &stack, v, ABSENT, limit) or_return

	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		done := top.idx >= (len(items_of(top.src)) if top.is_array else len(entries_of(top.src)))
		if done {
			finished := pop(&stack)
			release(h, finished.src)
			if len(stack) == 0 {
				release(h, finished.key)
				return finished.dst, .Ok
			}
			parent := &stack[len(stack) - 1]
			if parent.is_array {
				release(h, finished.key)
				append_owned(h, &parent.dst, finished.dst) or_return
			} else {
				object_put_fresh(h, &parent.dst, finished.key, finished.dst) or_return
			}
			continue
		}

		child_val: Value
		child_key := ABSENT
		if top.is_array {
			child_val = items_of(top.src)[top.idx]
		} else {
			e := entries_of(top.src)[top.idx]
			child_key = e.key
			child_val = e.value
		}
		top.idx += 1

		ct := type_of(child_val)
		if ct == .Array || ct == .Object {
			open_frame(h, &stack, child_val, child_key, limit) or_return
			continue
		}
		nv := infer_scalar_string(h, child_val) or_return if ct == .String else retain(child_val)
		if top.is_array {
			append_owned(h, &top.dst, nv) or_return
		} else {
			object_put_fresh(h, &top.dst, retain(child_key), nv) or_return
		}
	}
	return NULL, .Ok
}

@(private = "file")
infer_scalar_string :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	raw := text_of(v)
	lo, hi := 0, len(raw)
	for lo < hi && (raw[lo] == ' ' || raw[lo] == '\t' || raw[lo] == '\r' || raw[lo] == '\n') { lo += 1 }
	for hi > lo && (raw[hi - 1] == ' ' || raw[hi - 1] == '\t' || raw[hi - 1] == '\r' || raw[hi - 1] == '\n') { hi -= 1 }
	s := raw[lo:hi]
	if len(s) == 0 {
		return retain(v), .Ok
	}
	switch s {
	case "null":  return NULL, .Ok
	case "true":  return TRUE, .Ok
	case "false": return FALSE, .Ok
	}
	if s[0] == '-' || (s[0] >= '0' && s[0] <= '9') {
		nv, ok, st := parse_number(h, s, loose = false)
		if st != .Ok {
			return NULL, st
		}
		if ok {
			return nv, .Ok
		}
	}
	return retain(v), .Ok
}
