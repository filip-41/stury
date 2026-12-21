// Redaction policy and path pattern matching.
package model

import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"

DEFAULT_REDACT_MASK :: "[REDACTED]"

Problem_Opts :: struct { redact_mask: string, redact_paths: []string }

@(private)
resolve_redact_mask :: proc "contextless" (mask: string) -> string { return mask if len(mask) > 0 else DEFAULT_REDACT_MASK }

// A pattern is an RFC 6901 JSON Pointer whose `*` segment stands for exactly one segment, and "" for the whole document. It
// matches a path of `count` items when it covers them all, or, with `prefix`, when it covers a leading part of them.
@(private)
redact_match :: proc(patterns: []string, items: $T, count: int, prefix: bool, $equals: proc(items: T, i: int, seg: string) -> bool) -> bool {
	for pat in patterns {
		if len(pat) == 0 { if count == 0 || prefix { return true }; continue }
		if pat[0] != '/' { continue }
		rest, idx, ok := pat[1:], 0, true
		for {
			slash := strings.index_byte(rest, '/')
			seg := rest[:slash] if slash >= 0 else rest
			if idx >= count || (seg != "*" && !equals(items, idx, seg)) { ok = false; break }
			idx += 1
			if slash < 0 { break }
			rest = rest[slash + 1:]
		}
		if ok && (idx == count || prefix) { return true }
	}
	return false
}

@(private)
step_seg_eq :: proc(step: tape.Step, seg: string) -> bool {
	#partial switch v in step {
	case tape.Name:  return pointer_segment_equals(seg, string(v))
	case tape.Index: buf: [24]u8 = ---; return seg == strconv.write_int(buf[:], i64(v), 10)
	}
	return false
}

// A dumped value is redacted by its exact path.
@(private)
redact_steps_match :: proc(steps: []tape.Step, patterns: []string) -> bool {
	return redact_match(patterns, steps, len(steps), false, proc(steps: []tape.Step, i: int, seg: string) -> bool {
		return step_seg_eq(steps[i], seg)
	})
}

@(private = "file")
Pointer_Cursor :: struct { src, rest: string, next: int }

@(private = "file")
pointer_seg_count :: proc "contextless" (ptr: string) -> int {
	if len(ptr) == 0 || ptr[0] != '/' { return 0 }
	count := 0
	for c in transmute([]u8)ptr { if c == '/' { count += 1 } }
	return count
}

// A failure is redacted when its pointer lies at or under a pattern's path.
redact_pointer_matches :: proc(pointer: string, patterns: []string) -> bool {
	cur := Pointer_Cursor{src = pointer, rest = pointer[1:] if len(pointer) > 0 && pointer[0] == '/' else ""}
	return redact_match(patterns, &cur, pointer_seg_count(pointer), true, proc(c: ^Pointer_Cursor, i: int, pseg: string) -> bool {
		if i < c.next { c.rest, c.next = c.src[1:], 0 }
		for c.next < i {
			slash := strings.index_byte(c.rest, '/')
			c.rest = c.rest[slash + 1:] if slash >= 0 else ""
			c.next += 1
		}
		slash := strings.index_byte(c.rest, '/')
		iseg := c.rest[:slash] if slash >= 0 else c.rest
		c.rest = c.rest[slash + 1:] if slash >= 0 else ""
		c.next += 1
		return pseg == iseg
	})
}

@(private)
pointer_segment_equals :: proc "contextless" (seg, name: string) -> bool {
	si, ni := 0, 0
	for si < len(seg) && ni < len(name) {
		c := seg[si]
		if c == '~' && si + 1 < len(seg) {
			esc := seg[si + 1]
			if esc == '0' || esc == '1' {
				if name[ni] != ('~' if esc == '0' else '/') { return false }
				si += 2; ni += 1; continue
			}
		}
		if c != name[ni] { return false }
		si += 1; ni += 1
	}
	return si == len(seg) && ni == len(name)
}
