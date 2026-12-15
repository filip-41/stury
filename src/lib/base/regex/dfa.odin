#+private
package regex

// A deterministic automaton that answers whether a program matches anywhere in a text. It is built at compile time
// from a program that reads one character at a time and asserts only the classes of the characters on either side of
// a place (`^`, `$`, `\A`, `\z`, `\Z`, `\b`, `\B`), and from an ECMA program that begins with look-aheads after `^`.
// The automaton of the latter is the product of the program's own and one for each look-ahead's body. A search that
// reads no bounds needs only this answer. Each step reads one character and indexes one table row, so the search is
// one pass over the text whatever the pattern. The automaton is read only, so threads share it.
//
// The automaton decides the program's language and not its order of alternatives. A match exists exactly when some
// path through the program reaches Match, and the rule that an iteration may not match empty removes only paths that
// a path without that iteration reproduces at the same position.

import "base:intrinsics"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// Rows of the state with no match left and of the state with a match found, as offsets while the automaton is built. A search stops at either.
DEAD :: 0
MATCHED :: 1

// The classes of the character on either side of a place, as the assertions read it. EDGE is no character, at the
// text's start or end. NEWLINE is a newline read by a line anchor, WORD a word character read by `\b`, OTHER any other
// character. FINAL is a newline that ends the text, read by `\Z` or a line anchor.
EDGE :: 0
NEWLINE :: 1
WORD :: 2
OTHER :: 3
FINAL :: 4
CLASSES :: 5

Reverse_Dfa :: struct {
	kind:            Reverse_Kind,
	lit:             string,
	rev_pref:        [^]uintptr,
	rev_pref_starts: [CLASSES]uintptr,
	fwd_suf:         [^]uintptr,
	fwd_suf_starts:  [CLASSES]uintptr,
}

Dfa :: struct {
	// Each state's row has `stride` entries: the address of the next state's row for each symbol, then for a newline
	// that ends the text, then for the text's end, where a state that matches there goes to the matched row. A row is
	// named by its address in `table`, so a step is one load and the automaton is not copied after it is built.
	table:        [^]uintptr,
	// The rows before `start_end` are the start rows, those of the thread at the program's start alone. There a search
	// may skip to the next place a match can start, the next exact prefix or first byte of `head`. 0 when `head` is not known.
	start_end:    uintptr,
	starts:       [CLASSES]uintptr, // the row a search starts in, by the class of the character before its start
	stride:       u32,
	// For a program with no loop except Reps: its `splits` two-way choices and `reps` bound a backtracker's retries at
	// one start by the text left. -1 for a program with a loop or >= 64 splits.
	splits:       i16,
	final:        u8, // the class of a newline that ends the text
	anchored:     bool, // a start row is read only where a search starts, so a skip tests that byte and does not scan on
	ascii:        [128]u8, // each ASCII character's symbol (64 B aligned at 0x40 for x86 disp8 addressing)
	head:         ^Search_Opt,
	bounds:       []rune, // the first of each run of non-ASCII characters that share a symbol, from 0x80
	symbols:      [^]u8, // the symbol of each run (same length as `bounds`)
	classes:      []u8, // each symbol's class
	// The automaton that finds where the first match in the backtracker's order ends. Its rows have the same stride,
	// and an entry has FIRST_ENDS set when a match ends before the character it reads. Nil when it is not built.
	first:        [^]uintptr,
	first_starts: [CLASSES]uintptr,
	first_end:    uintptr, // the start rows of `first` are the rows before this address
	// The automaton read backwards from a match's end that finds where the match starts. Its rows have the same
	// stride and their last column is the text's start. An entry has FIRST_ENDS set when a match starts after the
	// character it reads. `last_starts` is indexed by the class of the character after the end. Nil when `first` is.
	last:         [^]uintptr,
	last_starts:  [CLASSES]uintptr,
	reps:         []i32, // each Rep's maximum count, -1 for unbounded
	// Largest `left <= max(i32)` for which `retries_bounded(d, left, MAX_RETRIES)` holds, or -1 if none.
	safe_left: i32,
	reverse:   ^Reverse_Dfa,
	lazy:      ^Lazy_Dfa,
}

#assert(size_of(int) != 8 || size_of(Dfa) == 384)
#assert(size_of(int) != 8 || offset_of(Dfa, ascii) == 0x40)

// Set on an entry of `Dfa.first` when a match ends where the character the entry reads begins. `Dfa.last` sets it when
// a match starts after the character. Rows are word aligned, so the low bit of an address is free.
@(private = "file")
FIRST_ENDS :: uintptr(1)

// Returns the row an entry of `row` names, for the symbol or column `col`.
@(private = "file", require_results)
step :: #force_inline proc "contextless" (row: uintptr, col: u32) -> uintptr {
	return (^uintptr)(row + uintptr(col) * size_of(uintptr))^
}

// The rows of the state with no match left and of the state with a match found.
@(private = "file", require_results)
dead_row :: #force_inline proc "contextless" (table: [^]uintptr) -> uintptr {
	return uintptr(table)
}

@(private = "file", require_results)
matched_row :: #force_inline proc "contextless" (d: ^Dfa) -> uintptr {
	return uintptr(d.table) + uintptr(MATCHED * d.stride) * size_of(uintptr)
}

// Whether `d`'s program matches in `s` at or after byte `start`. `judged` is false when the text holds a byte that does
// not begin a valid UTF-8 character there, or `start` is inside a character. The backtracker's steps decide then.
@(require_results)
dfa_search :: #force_no_inline proc(d: ^Dfa, s: string, start: int, $BUDGET: bool, budget: ^Step_Budget, scratch: ^Scratch = nil) -> (found: bool, judged: bool) {
	if d.lazy != nil {
		return lazy_dfa_search(d, s, start, scratch, BUDGET, budget)
	}
	if start > len(s) {
		return false, true
	}
	before, ok := start_class(d, s, start)
	if !ok {
		return false, false
	}
	if d.reverse != nil {
		if _, hit, rev_judged, handled := reverse_scan(d, s, start, false, BUDGET, budget); handled {
			return hit, rev_judged
		}
	}
	end := len(s) - 1 if len(s) > start && s[len(s) - 1] == '\n' else len(s)
	st: uintptr
	read: bool
	if d.start_end > 0 {
		if intrinsics.expect(d.head.kind == .Teddy, false) {
			st, read = scan_whether(d, s, d.starts[before], start, end, true, true, BUDGET, budget)
		} else {
			st, read = scan_whether(d, s, d.starts[before], start, end, true, false, BUDGET, budget)
		}
	} else {
		st, read = scan_whether(d, s, d.starts[before], start, end, false, false, false, nil)
	}
	if !read {
		return false, false
	}
	matched := matched_row(d)
	if st > matched && end < len(s) {
		st = step(st, d.stride - 2)
	}
	return st == matched || st > matched && step(st, d.stride - 1) == matched, true
}

// Returns the row a whether search reaches from row `st` at byte `i` of `s` up to byte `end`. It stops early when no
// match is left or a match is found. With `$SKIP` it jumps from a start row to the next place a match can start.
// `judged` is false as in `dfa_search`.
@(private = "file", require_results)
scan_whether :: #force_no_inline proc(d: ^Dfa, s: string, st: uintptr, i, end: int, $SKIP, $TEDDY, $BUDGET: bool, budget: ^Step_Budget) -> (row: uintptr, judged: bool) {
	st, i := st, i
	matched := matched_row(d)
	floor := d.start_end if SKIP else matched + 1
	stop := lanes_stop(i, end)
	for {
		for st > matched && i < stop {
			when SKIP {
				if st < d.start_end {
					if i = skip_to_lead(d, s, i, TEDDY, BUDGET, budget); i < 0 {
						when BUDGET {
							if budget.exceeded {
								return st, false
							}
						}
						return dead_row(d.table), true
					}
					before, valid := class_before(d, s, i)
					if !valid {
						return st, false
					}
					if st = d.starts[before]; i >= end {
						break
					}
					stop = lanes_stop(i, end)
				}
			}
			for {
				#no_bounds_check b := s[i] // i < stop <= end <= len(s)
				if intrinsics.expect(b < 0x80, true) {
					#no_bounds_check st = step(st, u32(d.ascii[b]))
					i += 1
					if st >= floor && i < stop {
						continue
					}
					break
				}
				r, w := utf8.decode_rune_in_string(s[i:])
				if w == 1 {
					return st, false
				}
				st = step(st, u32(rune_symbol(d, r)))
				i += w
				if st < floor || i >= stop {
					break
				}
			}
		}
		if st <= matched || i >= end {
			break
		}
		stop = end
		if d.anchored {
			continue
		}
		next, at, done, ok := multi_lanes(d, s, st, i, end)
		if !ok {
			return st, false
		}
		if done {
			return next, true
		}
		st, i = next, at
	}
	return st, true
}

// Returns where the first match in the backtracker's order of `d`'s program at or after byte `start` in `s` ends, -1
// for none. `reach` is the byte past the last character a thread read, which bounds every place the backtracker's
// search visits. `first` is the earliest byte where that match can start: the last skip landing before `end` (or
// `start` if no skip occurred). `judged` is false as in `dfa_search`.
@(require_results)
dfa_first :: #force_inline proc(d: ^Dfa, s: string, start: int, $BUDGET: bool, budget: ^Step_Budget) -> (end, reach, first: int, judged: bool) {
	if intrinsics.expect(d.head.kind == .Teddy, false) {
		return dfa_first_scan(d, s, start, true, BUDGET, budget)
	}
	return dfa_first_scan(d, s, start, false, BUDGET, budget)
}

@(private = "file", require_results)
dfa_first_scan :: #force_no_inline proc(d: ^Dfa, s: string, start: int, $TEDDY, $BUDGET: bool, budget: ^Step_Budget) -> (end, reach, first: int, judged: bool) {
	end, first = -1, start
	landing := start
	if start > len(s) {
		return -1, start, start, true
	}
	before, ok := start_class(d, s, start)
	if !ok {
		return -1, start, start, false
	}
	st := d.first_starts[before]
	table := d.first
	dead := dead_row(table)
	first_end := d.first_end
	floor := first_end if first_end > 0 else dead + 1
	last := len(s) - 1 if len(s) > start && s[len(s) - 1] == '\n' else len(s)
	i := start
	for st != dead && i < last {
		if st < first_end {
			if i = skip_to_lead(d, s, i, TEDDY, BUDGET, budget); i < 0 {
				when BUDGET {
					if budget.exceeded {
						return -1, start, start, false
					}
				}
				return -1, start, start, true
			}
			here, valid := class_before(d, s, i)
			if !valid {
				return -1, start, start, false
			}
			landing = i
			if st = d.first_starts[here]; i >= last {
				break
			}
		}
		for {
			#no_bounds_check b := s[i] // i < last <= len(s)
			if intrinsics.expect(b < 0x80, true) {
				#no_bounds_check t := step(st, u32(d.ascii[b]))
				if t & FIRST_ENDS != 0 {
					end, first = i, landing
				}
				st = t &~ FIRST_ENDS
				i += 1
				if st >= floor && i < last {
					continue
				}
				break
			}
			r, w := utf8.decode_rune_in_string(s[i:])
			if w == 1 {
				return -1, start, start, false
			}
			t := step(st, u32(rune_symbol(d, r)))
			if t & FIRST_ENDS != 0 {
				end, first = i, landing
			}
			st = t &~ FIRST_ENDS
			i += w
			if st < floor || i >= last {
				break
			}
		}
	}
	if st != dead && last < len(s) {
		t := step(st, d.stride - 2)
		if t & FIRST_ENDS != 0 {
			end, first = last, landing
		}
		st = t &~ FIRST_ENDS
		i = len(s)
	}
	if st != dead && step(st, d.stride - 1) & FIRST_ENDS != 0 {
		end, first = len(s), landing
	}
	return end, i, first, true
}

// Returns where the match of `d`'s program that ends at byte `end` of `s` starts: the earliest such place from byte
// `from` on, -1 for none. Caller proves `0 <= from <= end <= len(s)`. `judged` is false as in `dfa_search`.
@(require_results)
dfa_start :: proc "contextless" (d: ^Dfa, s: string, from, end: int) -> (start: int, judged: bool) {
	after := EDGE
	if end < len(s) {
		#no_bounds_check b := s[end] // 0 <= end < len(s)
		if b < 0x80 {
			#no_bounds_check after = int(d.classes[d.ascii[b]]) // d.ascii[b] < len(d.classes)
			if end == len(s) - 1 && b == '\n' {
				after = int(d.final)
			}
		} else {
			r, w := utf8.decode_rune_in_string(s[end:])
			if w == 1 {
				return -1, false
			}
			after = int(d.classes[rune_symbol(d, r)])
		}
	}
	st := d.last_starts[after]
	dead := dead_row(d.last)
	start = -1
	for p := end; st != dead; {
		if p == 0 {
			if step(st, d.stride - 1) & FIRST_ENDS != 0 {
				start = 0
			}
			break
		}
		#no_bounds_check b := s[p - 1] // 0 < p <= end <= len(s)
		col: u32
		w := 1
		if b < 0x80 {
			#no_bounds_check col = u32(d.ascii[b]) // b < 0x80
			if p == len(s) && b == '\n' {
				col = d.stride - 2
			}
		} else {
			r: rune
			if r, w = utf8.decode_last_rune_in_string(s[:p]); w == 1 {
				return -1, false
			}
			col = u32(rune_symbol(d, r))
		}
		t := step(st, col)
		if t & FIRST_ENDS != 0 {
			start = p
		}
		if p <= from {
			break
		}
		st = t &~ FIRST_ENDS
		p -= w
	}
	return start, start >= 0
}

// Returns the next place from `i` where a match can start, or -1 for none (or budget exhaustion). Only a program with a
// known head enters a start row (`start_end` / `first_end` is 0 otherwise).
@(require_results)
skip_to_lead :: #force_inline proc(d: ^Dfa, s: string, i: int, $TEDDY, $BUDGET: bool, budget: ^Step_Budget) -> int {
	when TEDDY {
		return skip_teddy_lead(d.head, s, i, d.anchored, BUDGET, budget)
	}
	h := d.head
	if d.anchored {
		lead := h.exact[0] == s[i] if h.kind == .Exact else has_bit(h.set[:], int(s[i]))
		return i if lead else -1
	}
	if h.kind == .Exact {
		k := skip_exact_budget(s[i:], h.exact, budget) when BUDGET else skip_exact(s[i:], h.exact)
		return i + k if k >= 0 else -1
	}
	return next_head_byte(h, s, i)
}

// Returns the class of the character before byte `i` of `s`, EDGE at 0. `valid` is false when the bytes before `i` do
// not end a valid character, which the backtracker reads by other rules.
@(require_results)
class_before :: #force_inline proc "contextless" (d: ^Dfa, s: string, i: int) -> (class: int, valid: bool) {
	if i == 0 {
		return EDGE, true
	}
	if s[i - 1] < 0x80 {
		return int(d.classes[d.ascii[s[i - 1]]]), true
	}
	r, w := utf8.decode_last_rune_in_string(s[:i])
	return int(d.classes[rune_symbol(d, r)]), w > 1
}

// Returns the class of the character before byte `start` of `s`, EDGE at 0, and the final class for a newline that ends
// `s`. `ok` is false when `start` is inside a character or the text before it is not valid UTF-8.
@(require_results)
start_class :: proc "contextless" (d: ^Dfa, s: string, start: int) -> (before: int, ok: bool) {
	if start == 0 {
		return EDGE, true
	}
	if start < len(s) && spell.is_continuation(s[start]) {
		return 0, false
	}
	if start == len(s) && s[start - 1] == '\n' {
		return int(d.final), true
	}
	return class_before(d, s, start)
}

// Fast inline UTF-8 decode for 2-byte and 3-byte sequences (s[i] >= 0x80), falling back to `utf8.decode_rune_in_string`
// for 4-byte or malformed inputs. Caller proves `0 <= i < len(s)`. Returns w == 1 on invalid UTF-8.
@(private = "file", require_results)
decode_non_ascii :: #force_inline proc "contextless" (s: string, i: int) -> (rune, int) {
	when DFA_LANES == 4 {
		#no_bounds_check b0 := s[i] // caller proves 0 <= i < len(s)
		if b0 >= 0xC2 && b0 <= 0xDF && i + 1 < len(s) {
			#no_bounds_check b1 := s[i + 1]
			if b1 & 0xC0 == 0x80 {
				return rune(b0 & 0x1F) << 6 | rune(b1 & 0x3F), 2
			}
			return utf8.RUNE_ERROR, 1
		}
		if b0 >= 0xE0 && b0 <= 0xEF && i + 2 < len(s) {
			#no_bounds_check b1 := s[i + 1]
			#no_bounds_check b2 := s[i + 2]
			if (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 {
				r := rune(b0 & 0x0F) << 12 | rune(b1 & 0x3F) << 6 | rune(b2 & 0x3F)
				if r >= 0x800 && (r < 0xD800 || r > 0xDFFF) {
					return r, 3
				}
			}
			return utf8.RUNE_ERROR, 1
		}
	}
	return utf8.decode_rune_in_string(s[i:])
}

@(require_results)
rune_symbol :: #force_inline proc "contextless" (d: ^Dfa, r: rune) -> u8 {
	bounds, symbols := d.bounds, d.symbols
	lo, n := 0, len(bounds) // alphabet always emits at least one non-ASCII run starting at 0x80
	#no_bounds_check for n > 1 {
		half := n >> 1
		lo = lo + half if bounds[lo + half] <= r else lo
		n -= half
	}
	#no_bounds_check return symbols[lo]
}

// Bytes read in a row outside a start row before switching to parallel lanes, and the minimum bytes left to justify it.
@(private = "file")
LANE_RUN :: 48
@(private = "file")
LANE_MIN :: 2048

// Where a search at byte `i` of `end` should switch to parallel lanes: after `LANE_RUN` bytes if enough remains.
@(private = "file", require_results)
lanes_stop :: #force_inline proc "contextless" (i, end: int) -> int {
	return i + LANE_RUN if end - i >= LANE_MIN + LANE_RUN else end
}

// Decodes one character at byte `i` of `s` into its DFA symbol and byte width. Caller proves `0 <= i < len(s)`.
@(private = "file", require_results)
char_symbol :: #force_inline proc "contextless" (d: ^Dfa, s: string, i: int) -> (sym: u32, w: int, ok: bool) {
	#no_bounds_check b := s[i]
	if b < 0x80 {
		#no_bounds_check return u32(d.ascii[b]), 1, true
	}
	r: rune
	if r, w = decode_non_ascii(s, i); w == 1 {
		return 0, 0, false
	}
	return u32(rune_symbol(d, r)), w, true
}

// Steps `row` over one character at byte `i` of `s`. Caller proves `0 <= i < len(s)`.
@(private = "file", require_results)
lane_char :: #force_inline proc "contextless" (d: ^Dfa, s: string, row: uintptr, i: int) -> (next: uintptr, at: int, ok: bool) {
	sym, w := char_symbol(d, s, i) or_return
	return step(row, sym), i + w, true
}

// Parallel lane count for long DFA scans: 4 lanes overlap four table-row loads in registers on 31-GPR architectures
// (arm64/riscv64), while 2 lanes avoid register spills on 15-GPR architectures (amd64/wasm32).
@(private = "file")
DFA_LANES :: 4 when ODIN_ARCH == .arm64 || ODIN_ARCH == .riscv64 else 2

// Reads bytes `i` to `end` of `s` from row `st` as `DFA_LANES` equal slices running side by side, overlapping
// independent table-row loads. Each later slice starts at its boundary, finding every match inside it; matches crossing
// an internal boundary are resolved by replaying the carried state against that slice's start state until they converge.
// Caller (`scan_whether`) proves `0 <= i < end <= len(s)`.
@(private = "file", require_results)
multi_lanes :: #force_no_inline proc "contextless" (d: ^Dfa, s: string, st: uintptr, i, end: int) -> (row: uintptr, at: int, done, ok: bool) {
	matched := matched_row(d)
	q := (end - i) / DFA_LANES
	m: [DFA_LANES + 1]int
	m[0], m[DFA_LANES] = i, end
	starts: [DFA_LANES]uintptr
	starts[0] = st
	for k in 1 ..< DFA_LANES {
		p := i + k * q
		#no_bounds_check for p < end && spell.is_continuation(s[p]) {
			p += 1
		}
		if p >= end || p <= m[k - 1] {
			return st, i, false, true
		}
		before, valid := class_before(d, s, p)
		if !valid {
			return st, i, false, true
		}
		m[k] = p
		starts[k] = d.starts[before]
	}
	raw := raw_data(s)
	ascii := &d.ascii
	states: [DFA_LANES]uintptr
	pos: [DFA_LANES]int
	when DFA_LANES == 4 {
		s0, s1, s2, s3 := starts[0], starts[1], starts[2], starts[3]
		i0, i1, i2, i3 := m[0], m[1], m[2], m[3]
		e0, e1, e2, e3 := m[1], m[2], m[3], m[4]
		for s0 > matched && s1 > matched && s2 > matched && s3 > matched && i0 < e0 && i1 < e1 && i2 < e2 && i3 < e3 {
			run_len := min(min(e0 - i0, e1 - i1), min(e2 - i2, e3 - i3))
			p0, p1, p2, p3 := raw[i0:], raw[i1:], raw[i2:], raw[i3:]
			off := 0
			#no_bounds_check for off < run_len {
				c0, c1, c2, c3 := p0[off], p1[off], p2[off], p3[off]
				if (c0 | c1 | c2 | c3) >= 0x80 {
					break
				}
				s0 = step(s0, u32(ascii[c0]))
				s1 = step(s1, u32(ascii[c1]))
				s2 = step(s2, u32(ascii[c2]))
				s3 = step(s3, u32(ascii[c3]))
				off += 1
				if s0 <= matched || s1 <= matched || s2 <= matched || s3 <= matched {
					break
				}
			}
			i0, i1, i2, i3 = i0 + off, i1 + off, i2 + off, i3 + off
			if off == run_len || s0 <= matched || s1 <= matched || s2 <= matched || s3 <= matched {
				break
			}
			if s0, i0, ok = lane_char(d, s, s0, i0); !ok { return s0, i0, false, false }
			if s1, i1, ok = lane_char(d, s, s1, i1); !ok { return s1, i1, false, false }
			if s2, i2, ok = lane_char(d, s, s2, i2); !ok { return s2, i2, false, false }
			if s3, i3, ok = lane_char(d, s, s3, i3); !ok { return s3, i3, false, false }
		}
		// Only lane 0 has UTF-8-validated every byte before its match; later-lane hits validate earlier lanes in drain.
		if s0 == matched {
			return matched, i0, true, true
		}
		states = {s0, s1, s2, s3}
		pos = {i0, i1, i2, i3}
	} else {
		s0, s1 := starts[0], starts[1]
		i0, i1 := m[0], m[1]
		e0, e1 := m[1], m[2]
		for s0 > matched && s1 > matched && i0 < e0 && i1 < e1 {
			run_len := min(e0 - i0, e1 - i1)
			p0, p1 := raw[i0:], raw[i1:]
			off := 0
			#no_bounds_check for off < run_len {
				c0, c1 := p0[off], p1[off]
				if (c0 | c1) >= 0x80 {
					break
				}
				s0 = step(s0, u32(ascii[c0]))
				s1 = step(s1, u32(ascii[c1]))
				off += 1
				if s0 <= matched || s1 <= matched {
					break
				}
			}
			i0, i1 = i0 + off, i1 + off
			if off == run_len || s0 <= matched || s1 <= matched {
				break
			}
			if s0, i0, ok = lane_char(d, s, s0, i0); !ok { return s0, i0, false, false }
			if s1, i1, ok = lane_char(d, s, s1, i1); !ok { return s1, i1, false, false }
		}
		if s0 == matched {
			return matched, i0, true, true
		}
		states = {s0, s1}
		pos = {i0, i1}
	}
	for k in 0 ..< DFA_LANES {
		for states[k] > matched && pos[k] < m[k + 1] {
			if states[k], pos[k], ok = lane_char(d, s, states[k], pos[k]); !ok {
				return states[k], pos[k], false, false
			}
		}
		if states[k] == matched {
			return matched, pos[k], true, true
		}
	}
	if states[0] < matched {
		return states[0], pos[0], true, true
	}
	for k in 1 ..< DFA_LANES {
		if states[k] < matched {
			return states[0], pos[0], false, true
		}
	}
	a := states[0]
	for k in 1 ..< DFA_LANES {
		replay := starts[k]
		p, stop := m[k], m[k + 1]
		for p < stop && a != replay {
			sym, w, valid := char_symbol(d, s, p)
			if !valid {
				return a, p, false, false
			}
			a, replay = step(a, sym), step(replay, sym)
			p += w
			if a <= matched {
				return a, p, true, true
			}
		}
		if a == replay {
			a = states[k]
		}
	}
	return a, end, true, true
}

@(private = "file", require_results)
valid_utf8_prefix :: #force_inline proc "contextless" (s: string) -> bool {
	n := kernel.ascii_prefix(transmute([]u8)s)
	return n == len(s) || utf8.valid_string(s[n:])
}

@(private = "file", require_results)
rev_scan_start :: proc "contextless" (
	rev_table: [^]uintptr,
	rev_starts: [CLASSES]uintptr,
	d: ^Dfa,
	s: string,
	from, end: int,
) -> (
	begin, steps: int,
	judged: bool,
) {
	after := EDGE
	if end < len(s) {
		#no_bounds_check b := s[end]
		if b < 0x80 {
			#no_bounds_check after = int(d.classes[d.ascii[b]])
			if end == len(s) - 1 && b == '\n' {
				after = int(d.final)
			}
		} else {
			r, w := utf8.decode_rune_in_string(s[end:])
			if w == 1 {
				return -1, steps, false
			}
			after = int(d.classes[rune_symbol(d, r)])
		}
	}
	st := rev_starts[after]
	dead := dead_row(rev_table)
	begin = -1
	for p := end; st != dead; {
		if p == 0 {
			if step(st, d.stride - 1) & FIRST_ENDS != 0 {
				begin = 0
			}
			break
		}
		#no_bounds_check b := s[p - 1]
		col: u32
		w := 1
		if b < 0x80 {
			#no_bounds_check col = u32(d.ascii[b])
			if p == len(s) && b == '\n' {
				col = d.stride - 2
			}
		} else {
			r: rune
			if r, w = utf8.decode_last_rune_in_string(s[:p]); w == 1 {
				return -1, steps, false
			}
			col = u32(rune_symbol(d, r))
		}
		t := step(st, col)
		steps += w
		if t & FIRST_ENDS != 0 {
			begin = p
		}
		if p <= from {
			break
		}
		st = t &~ FIRST_ENDS
		p -= w
	}
	return begin, steps, true
}

@(private = "file", require_results)
fwd_scan_whether :: proc "contextless" (
	fwd_table: [^]uintptr,
	fwd_starts: [CLASSES]uintptr,
	d: ^Dfa,
	s: string,
	pos: int,
) -> (
	hit: bool,
	steps: int,
	judged: bool,
) {
	before, valid := class_before(d, s, pos)
	if !valid {
		return false, 0, false
	}
	st := fwd_starts[before]
	matched := uintptr(fwd_table) + uintptr(MATCHED * d.stride) * size_of(uintptr)
	end := len(s) - 1 if len(s) > pos && s[len(s) - 1] == '\n' else len(s)
	i := pos
	for st > matched && i < end {
		#no_bounds_check b := s[i]
		if intrinsics.expect(b < 0x80, true) {
			#no_bounds_check st = step(st, u32(d.ascii[b]))
			i += 1
			steps += 1
		} else {
			r, w := utf8.decode_rune_in_string(s[i:])
			if w == 1 {
				return false, steps, false
			}
			st = step(st, u32(rune_symbol(d, r)))
			i += w
			steps += w
		}
	}
	if st > matched && end < len(s) {
		st = step(st, d.stride - 2)
	}
	if st > matched {
		st = step(st, d.stride - 1)
	}
	return st == matched, steps, true
}

// Shared ReverseSuffix / ReverseInner scanner. With `$FIRST == false`, answers whether a match exists;
// with `$FIRST == true` (`spans`), narrows `from` or proves non-match before handing off to `dfa_first`.
@(require_results)
reverse_scan :: #force_no_inline proc "contextless" (
	d: ^Dfa,
	s: string,
	from: int,
	$FIRST, $BUDGET: bool,
	budget: ^Step_Budget,
) -> (
	new_from: int,
	matched, judged, handled: bool,
) {
	rev := d.reverse
	lit := rev.lit
	bail := max(256, 2 * (len(s) - from))
	total_steps := 0
	scan := from
	for scan + len(lit) <= len(s) {
		k := skip_exact_budget(s[scan:], lit, budget) when BUDGET else skip_exact(s[scan:], lit)
		if k < 0 {
			when BUDGET {
				if budget.exceeded {
					return from, FIRST, false, !FIRST
				}
			}
			return from, false, true, true
		}
		pos := scan + k
		begin, steps: int
		rev_ok: bool
		if rev.kind == .Suffix {
			begin, steps, rev_ok = rev_scan_start(d.last, d.last_starts, d, s, from, pos + len(lit))
		} else {
			begin, steps, rev_ok = rev_scan_start(rev.rev_pref, rev.rev_pref_starts, d, s, from, pos + len(lit))
		}
		if !rev_ok {
			return from, FIRST, false, !FIRST
		}
		total_steps += steps
		if begin >= 0 {
			hit := true
			if rev.kind == .Inner {
				fwd_hit, fsteps, fwd_ok := fwd_scan_whether(rev.fwd_suf, rev.fwd_suf_starts, d, s, pos)
				if !fwd_ok {
					return from, FIRST, false, !FIRST
				}
				total_steps += fsteps
				hit = fwd_hit
			}
			if hit {
				if begin > from && !valid_utf8_prefix(s[from:begin]) {
					return from, FIRST, false, !FIRST
				}
				when !FIRST {
					return begin, true, true, true
				}
				if begin == from {
					return begin, true, true, true
				}
				rem_k := skip_exact_budget(s[pos + 1:], lit, budget) when BUDGET else skip_exact(s[pos + 1:], lit)
				when BUDGET {
					if rem_k < 0 && budget.exceeded {
						return from, true, false, true
					}
				}
				return begin if rem_k < 0 else from, true, true, true
			}
		}
		if total_steps > bail {
			return from, FIRST, FIRST, false
		}
		scan = pos + 1
	}
	return from, false, true, true
}
