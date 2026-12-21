package query

import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// Shared text, case conversion, padding, and iterative scalar type-inference helpers.

Case_Style :: enum u8 {
	Snake,
	Camel,
	Kebab,
	Pascal,
}

// Literal (non-regex) string replacement of up to `limit` occurrences of `old` with `repl` (`limit < 0` replaces all).
// Empty `old`, `limit == 0`, or no match returns `retain(v)` with zero allocation.
@(require_results)
replace_literal :: proc(h: ^Heap, v: Value, old, repl: string, limit := -1) -> (res: Value, status: Status) {
	s := text_of(v)
	if limit == 0 || len(old) == 0 {
		return retain(v), .Ok
	}
	first := strings.index(s, old)
	if first < 0 {
		return retain(v), .Ok
	}
	hits := 1
	rest := s[first + len(old):]
	for limit < 0 || hits < limit {
		idx := strings.index(rest, old)
		if idx < 0 {
			break
		}
		rest = rest[idx + len(old):]
		hits += 1
	}
	out_len := u64(len(s))
	if len(repl) >= len(old) {
		grow := u64(len(repl) - len(old))
		if out_len > u64(max(u32)) - 7 || (grow > 0 && u64(hits) > (u64(max(u32)) - 7 - out_len) / grow) {
			return NULL, fail(h, .Range, .To_Text)
		}
		out_len += u64(hits) * grow
	} else {
		out_len -= u64(hits) * u64(len(old) - len(repl))
	}
	tv, dst := make_text(h, int(out_len)) or_return
	off := copy(dst[:out_len], s[:first])
	off += copy(dst[off:out_len], repl)
	rest = s[first + len(old):]
	for _ in 1 ..< hits {
		idx := strings.index(rest, old)
		off += copy(dst[off:out_len], rest[:idx])
		off += copy(dst[off:out_len], repl)
		rest = rest[idx + len(old):]
	}
	copy(dst[off:out_len], rest)
	return tv, .Ok
}

@(private = "file")
is_ascii_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return kernel.is_ws(c) || c == '\f' || c == '\v'
}

// Trims leading/trailing ASCII whitespace and collapses internal runs of ASCII whitespace to `' '`.
@(require_results)
clean_whitespace :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	s := text_of(v)
	tv := ABSENT
	dst: [^]u8
	off := 0
	in_ws := false
	for i in 0 ..< len(s) {
		c := s[i]
		if is_ascii_ws(c) {
			if tv.kind == .Absent && (c != ' ' || off == 0 || in_ws) {
				tv, dst = make_text(h, len(s)) or_return
				copy(dst[:off], s[:off])
			}
			if off > 0 {
				in_ws = true
			}
			continue
		}
		if in_ws {
			if tv.kind != .Absent {
				dst[off] = ' '
			}
			off += 1
			in_ws = false
		}
		if tv.kind != .Absent {
			dst[off] = c
		}
		off += 1
	}
	if tv.kind == .Absent {
		if in_ws {
			tv, dst = make_text(h, off) or_return
			copy(dst[:off], s[:off])
			return tv, .Ok
		}
		return retain(v), .Ok
	}
	if off == 0 {
		release(h, tv)
		return text_borrowed(""), .Ok
	}
	tv.n = u32(off)
	return tv, .Ok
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
	}

	// Overflow-safe total byte calculation.
	max_bytes := max(int) - len(s) - tail_bytes
	if max_bytes < 0 || full_reps > max_bytes / len(fill) {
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
	is_digit :: #force_inline proc "contextless" (c: u8) -> bool { return c >= '0' && c <= '9' }
	is_sep   :: #force_inline proc "contextless" (c: u8) -> bool { return c == '_' || c == '-' || c == ' ' || c == '\t' || c == '\r' || c == '\n' }

	next_word :: #force_inline proc "contextless" (s: string, from: int) -> (w_start, w_end: int, ok: bool) {
		i := from
		for i < len(s) && is_sep(s[i]) {
			i += 1
		}
		if i >= len(s) {
			return 0, 0, false
		}
		w_start = i
		i += 1
		for i < len(s) && !is_sep(s[i]) {
			prev := s[i - 1]
			cur := s[i]
			next: u8 = s[i + 1] if i + 1 < len(s) else 0
			if (spell.ascii_is_lower(prev) || is_digit(prev)) && spell.ascii_is_upper(cur) {
				break
			}
			if spell.ascii_is_upper(prev) && spell.ascii_is_upper(cur) && spell.ascii_is_lower(next) {
				break
			}
			i += 1
		}
		return w_start, i, true
	}

	has_sep := style == .Snake || style == .Kebab
	total := 0
	word_idx := 0
	for i := 0; i < len(s); {
		ws, we, ok := next_word(s, i)
		if !ok {
			break
		}
		if word_idx > 0 && has_sep {
			total += 1
		}
		total += we - ws
		word_idx += 1
		i = we
	}
	if total == 0 {
		return text_borrowed(""), .Ok
	}
	tv, dst := make_text(h, total) or_return
	off := 0
	word_idx = 0
	sep: u8 = '_' if style == .Snake else '-'
	for i := 0; i < len(s); {
		ws, we, ok := next_word(s, i)
		if !ok {
			break
		}
		word := s[ws:we]
		if has_sep {
			if word_idx > 0 {
				dst[off] = sep
				off += 1
			}
			for k in 0 ..< len(word) {
				dst[off] = spell.ascii_to_lower(word[k])
				off += 1
			}
		} else {
			cap_first := style == .Pascal || word_idx > 0
			for k in 0 ..< len(word) {
				dst[off] = spell.ascii_to_upper(word[k]) if (k == 0 && cap_first) else spell.ascii_to_lower(word[k])
				off += 1
			}
		}
		word_idx += 1
		i = we
	}
	return tv, .Ok
}

// Iteratively infers JSON scalar types (`null`, `true`, `false`, strict RFC 8259 numbers) from string values,
// walking nested arrays and objects on an explicit heap stack bounded by `depth_limit(h)`.
@(require_results)
infer_type :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	return rebuild_tree(h, v, drop_nulls = false, drop_empty = false, map_scalar = infer_scalar_string)
}

@(private = "file")
infer_scalar_string :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if type_of(v) != .String {
		return retain(v), .Ok
	}
	raw := text_of(v)
	lo, hi := 0, len(raw)
	for lo < hi && kernel.is_ws(raw[lo]) { lo += 1 }
	for hi > lo && kernel.is_ws(raw[hi - 1]) { hi -= 1 }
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
