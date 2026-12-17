// Redaction policy and path pattern matching.
package model

import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"

DEFAULT_REDACT_MASK :: "[REDACTED]"

Problem_Opts :: struct { redact_mask: string, redact_paths: []string }

@(private)
resolve_redact_mask :: proc "contextless" (mask: string) -> string { return mask if len(mask) > 0 else DEFAULT_REDACT_MASK }

// A pattern is a JSON Pointer whose `*` segment stands for exactly one segment, and "" for the whole document. It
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

// A dumped value is redacted by its exact path.
@(private)
redact_steps_match :: proc(steps: []tape.Step, patterns: []string) -> bool {
	return redact_match(patterns, steps, len(steps), false, proc(steps: []tape.Step, i: int, seg: string) -> bool {
		#partial switch v in steps[i] {
		case tape.Name:  return pointer_segment_equals(seg, string(v))
		case tape.Index: buf: [24]u8 = ---; return seg == strconv.write_int(buf[:], i64(v), 10)
		}
		return false
	})
}

// A failure is redacted when its pointer lies at or under a pattern's path.
redact_pointer_matches :: proc(pointer: string, patterns: []string) -> bool {
	for pat in patterns {
		if len(pat) == 0 { return true }
		if pat[0] != '/' { continue }
		if len(pointer) == 0 || pointer[0] != '/' { continue }
		prest, irest := pat[1:], pointer[1:]
		ok := true
		for {
			pslash := strings.index_byte(prest, '/')
			pseg := prest[:pslash] if pslash >= 0 else prest
			islash := strings.index_byte(irest, '/')
			iseg := irest[:islash] if islash >= 0 else irest
			if pseg != "*" && pseg != iseg { ok = false; break }
			if pslash < 0 { break }
			if islash < 0 { ok = false; break }
			prest, irest = prest[pslash + 1:], irest[islash + 1:]
		}
		if ok { return true }
	}
	return false
}

// The bytes `~0`, `~1` and `~2` stand for in a pattern segment. `~2` is this package's spelling of a name `*`, which the
// wildcard segment would otherwise take.
@(private, rodata)
POINTER_ESCAPES := [3]u8{'~', '/', '*'}

@(private)
pointer_segment_equals ::proc "contextless" (seg, name: string) -> bool {
	si, ni := 0, 0
	for si < len(seg) && ni < len(name) {
		c := seg[si]
		if c == '~' && si + 1 < len(seg) && seg[si + 1] >= '0' && seg[si + 1] <= '2' {
			want := POINTER_ESCAPES[seg[si + 1] - '0']
			if name[ni] != want { return false }
			si += 2; ni += 1; continue
		}
		if c != name[ni] { return false }
		si += 1; ni += 1
	}
	return si == len(seg) && ni == len(name)
}
