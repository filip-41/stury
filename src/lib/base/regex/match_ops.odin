#+private
package regex

// Matcher operations: stack growth, group unsetting, longest-match recording, subexpression calls and
// absent-operator limits, zero-width assertions, backreferences, rune decoding, character stepping, and \R linebreaks.

import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"

@(private = "file")
MAX_STACK :: 1 << 23 when size_of(int) == 8 else 1 << 21 // entries (24 B on 64-bit, 16 B on 32-bit)
@(private = "file")
MAX_CALL_NEST :: 20 // Oniguruma's subexp_call_nest_counter limit as jq builds it, a group in place counted

write_caps :: #force_inline proc "contextless" (caps, slots: []int, start, pos: int) {
	src := slots[:len(caps)]
	for &dst, i in caps {
		dst = src[i]
	}
	caps[0], caps[1] = start, pos
}

@(require_results)
grow_stack :: #force_no_inline proc(m: ^Matcher, $SET: bool) -> bool {
	when SET {
		if set_room_full(m) {
			m.err = MEMORY_OUT
			return false
		}
		limit := max(m.room / (2 * size_of(Entry)), 1)
	} else {
		if len(m.stack) >= MAX_STACK {
			m.err = {.Memory, "match-stack limit over"}
			return false
		}
		limit := MAX_STACK
	}
	next_cap := min(max(cap(m.stack) * 2, 8), limit)
	if err := non_zero_reserve(m.stack, max(next_cap, len(m.stack) + 1)); err != nil {
		m.err = MEMORY_OUT
		return false
	}
	return true
}

@(require_results)
unset_slots :: proc(m: ^Matcher, lo, hi: i32, $SET: bool) -> bool {
	for &slot, i in m.slots[lo:hi] {
		if slot >= 0 {
			push(m, {kind = .Restore, a = int(lo) + i, b = slot}, SET) or_return
			slot = -1
		}
	}
	return true
}

// Updates `m.keep` and `m.best_len` on a match under `Flags.longest`. Oniguruma uses the latest \K on the stack, or
// where the last match at this start kept from when there is none (UPDATE_VAR_KEEP_FROM_STACK_LAST).
@(cold)
record_longest :: #force_no_inline proc "contextless" (m: ^Matcher, at, pos: int) {
	slots := m.slots
	kept := slots[0] != at || m.keep == at
	for k := len(m.stack) - 1; !kept && k >= 0; k -= 1 {
		kept = m.stack[k].kind == .Restore && m.stack[k].a == 0
	}
	if kept {
		m.keep = slots[0]
	}
	if pos - at > m.best_len {
		m.best_len = pos - at
		if caps := m.caps; len(caps) > 0 {
			write_caps(caps, slots, min(m.keep, pos), pos)
		}
	}
}

// Resets `$SET` matcher state for a single replay of the winning start `at` when look-around captures were skipped.
@(cold)
reset_replay :: #force_no_inline proc "contextless" (m: ^Matcher, at: int) {
	slice.zero(m.seen)
	slice.zero(m.good)
	slice.fill(m.slots, -1)
	m.slots[0] = at
	clear(m.stack)
	clear(m.log)
	m.looking = 0
}

// Whether any capture group in `m.re.refs[ref]` has matched (for multiplex named `.Cond`).
@(require_results)
cond_matched :: #force_no_inline proc "contextless" (m: ^Matcher, ref: i32) -> bool {
	slots := m.slots
	for g in m.re.refs[ref] {
		if slots[2 * g + 1] >= 0 {
			return true
		}
	}
	return false
}

// Executes the ops of subexpression calls and the absent operator. They are kept out of `run`'s loop so that patterns
// without them (`Regex.calls_or_limits` false) run with no tracking for them.
@(require_results)
call_or_limit :: #force_no_inline proc(m: ^Matcher, op: Op, a: i32, pc: ^int, pos: int) -> bool {
	slots := m.slots
	#partial switch op {
	case .Call:
		if m.depth >= MAX_CALL_NEST {
			return false
		}
		push(m, {kind = .Call_Frame, pc = i32(pc^ + 1)}, false) or_return
		m.depth += 1
		pc^ = int(a)
	case .Return:
		pc^ = int(latest_open(m.stack[:], .Call_Frame, .Return, 0).pc)
		push(m, {kind = .Return}, false) or_return
		m.depth -= 1
	case .Mem_Start:
		g := int(a)
		save_slot(m, 2 * g, pos, false) or_return
		save_slot(m, 2 * g + 1, -1, false) or_return
		push(m, {kind = .Mem_Start, a = g, b = pos}, false) or_return
		pc^ += 1
	case .Mem_End:
		// The start of this group's own run, skipping the starts and ends of runs it called.
		g := int(a)
		start := latest_open(m.stack[:], .Mem_Start, .Mem_End, g).b
		save_slot(m, 2 * g, start, false) or_return
		save_slot(m, 2 * g + 1, pos, false) or_return
		push(m, {kind = .Mem_End, a = g}, false) or_return
		pc^ += 1
	case .Limit_Save:
		save_slot(m, int(a), m.limit, false) or_return
		push(m, {kind = .Limit, a = m.limit}, false) or_return
		pc^ += 1
	case .Limit_Cut:
		m.limit = slots[a]
		pc^ += 1
	case .Limit_Restore, .Limit_Clear:
		push(m, {kind = .Limit, a = m.limit}, false) or_return
		m.limit = max(slots[a], pos) if op == .Limit_Restore else len(m.s)
		pc^ += 1
	}
	return true
}

// Returns the latest `open` entry of group `g` (0 for a call) that no `close` entry has closed. Each `close` skips the
// `open` it closes.
@(private = "file", require_results)
latest_open :: proc(stack: []Entry, open, close: Entry_Kind, g: int) -> Entry {
	level := 0
	#reverse for e in stack {
		if e.a != g {
			continue
		}
		if e.kind == close {
			level += 1
		} else if e.kind == open {
			if level == 0 {
				return e
			}
			level -= 1
		}
	}
	unreachable()
}

@(require_results)
is_ascii_word :: #force_inline proc "contextless" (c: byte) -> bool {
	return ((c | 0x20) >= 'a' && (c | 0x20) <= 'z') || (c >= '0' && c <= '9') || c == '_'
}

@(require_results)
assert_at :: proc "contextless" (m: ^Matcher, kind: Assert_Kind, pos: int) -> bool {
	s := m.s
	switch kind {
	case .Begin_Buf:
		return pos == 0
	case .End_Buf:
		return pos == len(s)
	case .Semi_End_Buf:
		return pos == len(s) || (pos == len(s) - 1 && s[pos] == '\n')
	case .Begin_Line:
		return pos == 0 || (pos < len(s) && s[pos - 1] == '\n')
	case .End_Line:
		return pos == len(s) || s[pos] == '\n'
	case .Word_Boundary, .Not_Word_Boundary:
		before, after := false, false
		if pos > 0 { 	// the character before, whole even when `pos` is inside it, as Oniguruma finds it
			c := s[pos - 1]
			if c < 0x80 {
				before = is_ascii_word(c)
			} else {
				r, _ := decode(s, spell.char_start(s, pos - 1))
				before = is_word(r)
			}
		}
		// At position 0 Oniguruma reads the character after it only short of an absent operator's limit
		// (DATA_ENSURE), and at other positions up to the text's end.
		if pos < (m.limit if pos == 0 else len(s)) {
			c := s[pos]
			if c < 0x80 {
				after = is_ascii_word(c)
			} else {
				r, _ := decode(s, pos)
				after = is_word(r)
			}
		}
		return (before != after) == (kind == .Word_Boundary)
	case .Ascii_Boundary, .Not_Ascii_Boundary:
		before := pos > 0 && is_ascii_word(s[pos - 1])
		after := pos < len(s) && is_ascii_word(s[pos])
		return (before != after) == (kind == .Ascii_Boundary)
	case .Text_Segment, .Not_Text_Segment:
		return text_segment_boundary(s, pos) == (kind == .Text_Segment)
	case .Search_Start:
		return pos == m.start
	case .Skip:
		return true
	case .Fail, .Mismatch, .Error, .Count, .Total_Count, .Max, .Cmp:
	}
	return false
}

// Returns the position after the text of the latest of the backreference's groups that matches at `pos`, or -1. Under
// ECMA a group that has not matched matches the empty string, and in a look-behind the text is read leftwards, ending
// at `pos`.
@(require_results)
backref :: #force_no_inline proc(m: ^Matcher, ref, flag: i32, pos: int) -> int {
	s := m.s[:m.limit] // the group's text may lie past the limit, but the match reads only up to it
	groups := m.re.refs[ref]
	#reverse for g in groups {
		lo, hi := m.slots[2 * g], m.slots[2 * g + 1]
		if lo < 0 || hi < 0 {
			if m.re.ecma {
				return pos
			}
			continue
		}
		text := m.s[lo:hi]
		if flag == 0 {
			if strings.has_prefix(s[pos:], text) {
				return pos + len(text)
			}
			continue
		}
		if m.re.ecma {
			return pos - len(text) if strings.has_suffix(s[:pos], text) else -1
		}
		p := pos
		matched := true
		for q := 0; q < len(text); {
			if p >= len(s) {
				matched = false
				break
			}
			want, ww := decode(text, q)
			r, w := decode(s, p)
			bad_want := ww == 1 && text[q] >= 0x80
			bad_got := w == 1 && s[p] >= 0x80
			if bad_want || bad_got {
				if !bad_want || !bad_got || text[q] != s[p] {
					matched = false
					break
				}
			} else if fold(r) != fold(want) {
				matched = false
				break
			}
			q += ww
			p += w
		}
		if matched {
			return p
		}
	}
	return -1
}

// Returns the character at `pos` (`0 <= pos < len(s)`) and its width. A byte below 0xC0 is read as the code point of
// its value, as Oniguruma reads a continuation byte where jq's global search starts inside a character.
@(require_results)
decode :: #force_inline proc "contextless" (s: string, pos: int) -> (rune, int) {
	if s[pos] < 0xC0 {
		return rune(s[pos]), 1
	}
	return utf8.decode_rune_in_string(s[pos:])
}

// Steps back one UTF-8 character from `pos` (not before `floor`), falling back to 1 byte on lone continuation bytes.
@(require_results)
step_back :: #force_inline proc "contextless" (s: string, pos, floor: int) -> int {
	p := pos - 1
	if spell.is_continuation(s[p]) {
		lo := max(floor, pos - 4)
		q := p
		for q > lo && spell.is_continuation(s[q]) {
			q -= 1
		}
		if _, w := decode(s, q); q + w == pos {
			return q
		}
	}
	return p
}

// Returns the position after what the Str, Any, Any_All, Class or Char_Fold instruction `ins` matches at `pos`, or -1.
@(require_results)
step :: #force_inline proc(re: ^Regex, ins: Inst, s: string, pos: int) -> int {
	if pos >= len(s) {
		return -1
	}
	#partial switch ins.op {
	case .Str:
		lit := re.bytes[ins.a:][:ins.b]
		return pos + len(lit) if strings.has_prefix(s[pos:], lit) else -1
	case .Any, .Any_All:
		if ins.op == .Any && s[pos] == '\n' {
			return -1
		}
		_, w := decode(s, pos)
		return pos + w
	case .Class:
		cls := re.classes[ins.a]
		if c := s[pos]; c < 0x80 {
			return pos + 1 if has_bit(cls.ascii[:], int(c)) else -1
		}
		r, w := decode(s, pos)
		if w == 1 && !word_type(cls) {
			// A lone continuation byte or invalid/truncated lead byte: bracket classes match it only negated.
			return pos + 1 if cls.negated else -1
		}
		return pos + w if class_match_slow(cls, r) else -1
	case .Char_Fold:
		if spell.is_continuation(s[pos]) {
			return -1
		}
		r, w := decode(s, pos)
		return pos + w if fold(r) == rune(ins.a) else -1
	}
	return -1
}

// Non-ASCII character-class step, kept out of line from the tight ASCII `.Rep` loop.
@(require_results)
step_class_non_ascii :: #force_no_inline proc(cls: ^Class, s: string, pos: int) -> int {
	r, w := decode(s, pos)
	if w == 1 && !word_type(cls) {
		// A lone continuation byte or invalid/truncated lead byte: bracket classes match it only negated.
		return pos + 1 if cls.negated else -1
	}
	return pos + w if class_match_slow(cls, r) else -1
}

// \R: "\r\n", or one of "\n" "\v" "\f" "\r" U+0085 U+2028 U+2029.
@(require_results)
linebreak :: #force_no_inline proc "contextless" (s: string, pos: int) -> int {
	if pos >= len(s) {
		return -1
	}
	switch s[pos] {
	case '\r':
		return pos + 2 if pos + 1 < len(s) && s[pos + 1] == '\n' else pos + 1
	case '\n', '\v', '\f':
		return pos + 1
	case 0xC2:
		return pos + 2 if pos + 1 < len(s) && s[pos + 1] == 0x85 else -1
	case 0xE2:
		if pos + 2 < len(s) && s[pos + 1] == 0x80 && (s[pos + 2] == 0xA8 || s[pos + 2] == 0xA9) {
			return pos + 3
		}
	}
	return -1
}
