#+private
package regex

// The linear search's visited set.

import "base:intrinsics"

// The program's facts the visited set reads, kept behind a pointer since a Regex is copied.
// Hot per-instruction lookup slices stay in the first 64-byte cache line.
Visited :: struct {
	// The ECMA loops whose body may match empty, each one's mark slot and the loop around it (-1 for none), the
	// innermost each instruction lies in (-1 for none), and each instruction's rows for one count of the counter loops
	// around it (`block`). An instruction has a row and one more for each loop around it, since an iteration that has
	// matched nothing yet fails where one that has goes on (`row_of`). Nil when no such loop.
	loop_of:    []i32,
	loops:      [][2]i32,
	counter_of: []i32, // innermost ECMA counter loop each instruction lies in (-1 for none, nil for no loop)
	block:      []int,
	counters:   []Counter,
	owner:      []i32, // the look-around each instruction lies in, -1 for none, or nil for no look-around
	rows:       []int, // precomputed first row per instruction (total last); nil under counter loops (`counted_rows`)
}

// An ECMA counter loop's slot, its least and most counts, and the loop around it, -1 for none.
Counter :: struct {
	slot, least, most, outer: i32,
}
#assert(size_of(Counter) == 16)

// The visited set's rows of `re`'s program laid out with `rows`, one an instruction for nil.
@(require_results)
total_rows :: proc "contextless" (re: ^Regex, rows: []int) -> int {
	return rows[len(re.insts)] if rows != nil else len(re.insts)
}

// The rows of a program with counter loops over `places` places, each loop's count held to what it can reach there:
// past its least count an iteration that reads nothing fails, so each reads a character. And the rows it would have
// with one count of each loop.
@(require_results)
counted_rows :: proc(re: ^Regex, places: int, scratch: ^Scratch) -> (rows, radix: []int, plain: int) {
	v := re.visited
	n := len(re.insts)
	non_zero_resize(&scratch.held.rows, n + 1 + len(v.counters))
	if scratch.held.gate.failed {
		return nil, nil, 0
	}
	rows, radix = scratch.held.rows[:n + 1], scratch.held.rows[n + 1:]
	for c, k in v.counters {
		least, most := int(c.least), int(c.most)
		bound := most if places >= most - least else least + places
		radix[k] = min(bound, MAX_ROWS - 1) + 1
	}
	lay_out_rows(v, rows, radix)
	for block in v.block {
		plain += block
	}
	return
}

// An ECMA linear search resumes at most SEARCH_WORK alternatives for each pair of its rows, with one count of each
// counter loop, over its places, and no fewer than SEARCH_RESUMES. Each count of a counter loop multiplies the pairs,
// and each pair may resume a bounded repeat's every stop, so past this the search ends with BUDGET_OUT, undecided,
// and its time stays linear in the program and the text. Its sets under counter loops take at most COUNTED_BYTES with
// the stack and log.
SEARCH_WORK :: 4
SEARCH_RESUMES :: 1 << 25
COUNTED_BYTES :: 1 << 25

// The bytes a linear search of `re` with `rows` over `places` places may take beside its sets within `most`, negative
// when the sets alone pass it. A jq search past MAX_BYTES runs Oniguruma's way, with its retry limit, so the automaton
// answers a jq search only within it.
@(require_results)
visited_room :: proc "contextless" (re: ^Regex, rows, places: int, most := MAX_BYTES) -> int {
	return most - set_words(rows, places) * 8 * (2 if re.visited.owner != nil else 1)
}

// The visited set's row of instruction `pc` at `pos`, past its first one for each loop around it whose iteration has
// matched nothing up to `pos` (`Visited.rows`), in the block of the counts of the counter loops around it. Those loops
// are the innermost ones, since an iteration began no earlier than the one around it.
@(require_results)
row_of :: #force_inline proc "contextless" (m: ^Matcher, pc, pos: int) -> int {
	if m.rows == nil {
		return pc
	}
	v := m.re.visited
	row := m.rows[pc]
	for l := v.loop_of[pc]; l >= 0 && m.slots[v.loops[l][0]] == pos; l = v.loops[l][1] {
		row += 1
	}
	if m.radix != nil {
		row += counts_offset(m, v, pc)
	}
	return row
}

// The row offset the counts of the counter loops around `pc` give it, the innermost count the lowest digit.
@(private = "file", require_results)
counts_offset :: #force_inline proc "contextless" (m: ^Matcher, v: ^Visited, pc: int) -> int {
	l := int(v.counter_of[pc])
	if l < 0 {
		return 0
	}
	block, times := 0, 1
	for {
		c := v.counters[l]
		block += m.slots[c.slot] * times
		if c.outer < 0 {
			break
		}
		times *= m.radix[l]
		l = int(c.outer)
	}
	return v.block[pc] * block
}

// The row of a Rep's body past where the Rep began, where no loop's iteration has matched nothing.
@(require_results)
stop_row :: #force_inline proc "contextless" (m: ^Matcher, pc: int) -> int {
	if m.rows == nil {
		return pc + 1
	}
	if m.radix != nil {
		return m.rows[pc + 1] + counts_offset(m, m.re.visited, pc + 1)
	}
	return m.rows[pc + 1]
}

// Marks the pair of `row` at `pos` as visited, or returns false when it already was (or logging hits `m.room`/OOM).
// A pair visited inside a look-around is logged, for `settle`.
@(require_results)
first_visit :: #force_inline proc(m: ^Matcher, row, pos: int, $LOG: bool) -> bool {
	bit := row * m.width + (pos - m.lo)
	word := &m.seen[bit >> 6]
	mask := u64(1) << (u64(bit) & 63)
	if word^ & mask != 0 {
		return false
	}
	word^ |= mask
	when LOG {
		if m.looking > 0 {
			// `owner != nil` caps `seen` at MAX_BYTES / 2, so `bit < MAX_BYTES * 4 <= max(u32)`.
			#assert(MAX_BYTES * 4 <= max(u32))
			return log_visit(m, u32(bit))
		}
	}
	return true
}

@(require_results)
set_room_full :: #force_inline proc "contextless" (m: ^Matcher) -> bool {
	return u64(len(m.stack)) * size_of(Entry) + u64(len(m.log)) * size_of(u32) >= u64(m.room >> 1)
}

@(private = "file", cold, require_results)
log_visit :: #force_no_inline proc(m: ^Matcher, bit: u32) -> bool {
	if set_room_full(m) {
		m.err = MEMORY_OUT
		clear(m.stack)
		return false
	}
	if len(m.log) >= cap(m.log) {
		limit := max(m.room / (2 * size_of(u32)), 1)
		next_cap := min(max(cap(m.log) * 2, 16), limit)
		if err := non_zero_reserve(m.log, max(next_cap, len(m.log) + 1)); err != nil {
			m.err = MEMORY_OUT
			clear(m.stack)
			return false
		}
	}
	if _, err := append(m.log, bit); err != nil {
		m.err = MEMORY_OUT
		clear(m.stack)
		return false
	}
	return true
}

@(require_results)
in_good :: #force_inline proc "contextless" (m: ^Matcher, row, pos: int) -> bool {
	bit := row * m.width + (pos - m.lo)
	return has_bit(m.good, bit)
}

// A look-around's body matched: the pairs on the path it took match from there too, to whichever look-around reaches
// them next, and the log goes back to where the look-around began.
settle :: proc(m: ^Matcher, bar: Entry) {
	good := m.good
	for bit in m.log[bar.b:] {
		add_bit(good, int(bit))
	}
	shrink_len(m.log, bar.b)
	m.looking -= 1
}

// Each instruction's first row of the visited set into `rows`, the total last: its block, times the counts
// `radix` gives each counter loop around it. A total past MAX_ROWS is held at it.
lay_out_rows :: proc "contextless" (v: ^Visited, rows: []int, radix: []int) {
	rows[0] = 0
	for block, pc in v.block {
		times := 1
		if radix != nil {
			for k := int(v.counter_of[pc]); k >= 0; k = int(v.counters[k].outer) {
				times = min(sat_mul(times, radix[k]), MAX_ROWS)
			}
		}
		rows[pc + 1] = min(rows[pc] + min(sat_mul(block, times), MAX_ROWS), MAX_ROWS)
	}
}

// More rows than a visited set within MAX_BYTES holds over one place.
@(private = "file")
MAX_ROWS :: MAX_BYTES * 8 + 1

// `a` times `b`, held at the largest int.
@(require_results)
sat_mul :: #force_inline proc "contextless" (a, b: int) -> int {
	product, overflowed := intrinsics.overflow_mul(a, b)
	return max(int) if overflowed else product
}

// The 64-bit words of a visited set of `rows` rows over `places` places, held at what an int counts.
@(require_results)
set_words :: #force_inline proc "contextless" (rows, places: int) -> int {
	bits := sat_mul(rows, places)
	return bits / 64 + int(bits % 64 != 0)
}

// Whether a linear search with a visited set applies to a program. Under ECMA it does with a loop, a look-around, two
// choices, or one choice in a search that tries more than one start, and no back reference, whose outcome depends on
// the groups the way there set. Under jq it does with a choice inside a loop, the shape that backtracks past
// polynomial time, and only when each instruction's outcome depends on the position alone: no look-around, back
// reference, counter, call or callout, and no empty check, whose exit Oniguruma takes where ECMA fails.
@(require_results)
linear_ops :: proc "contextless" (insts: []Inst, ecma: bool, anchored: bool) -> bool {
	if ecma {
		// A program that starts at one place and has one choice and no loop or look-around tries each alternative
		// along a straight line, so the visited set would only add work.
		choices, has_loop := 0, false
		for ins, i in insts {
			if ins.op == .Backref {
				return false
			}
			choices += int(is_choice(ins))
			has_loop ||= ins.op == .Look || ins.op == .Count_Next || (ins.op == .Jmp && int(ins.a) < i)
		}
		return has_loop || choices > 1 || (choices == 1 && !anchored)
	}
	for ins in insts {
		#partial switch ins.op {
		case .Match, .Str, .Char_Fold, .Any, .Any_All, .Class, .Split, .Split_Head, .Jmp, .Set, .Linebreak, .Rep,
		     .Rep_Lazy:
		case .Save:
			if ins.a == 0 || ins.b != 0 { // not \K, nor a referenced group's start
				return false
			}
		case .Assert:
			if Assert_Kind(ins.a) >= .Fail {
				return false
			}
		case:
			return false
		}
	}
	for ins, i in insts {
		if ins.op == .Jmp && int(ins.a) < i {
			for body in insts[ins.a + 1:i] {
				if is_choice(body) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
is_choice :: proc "contextless" (ins: Inst) -> bool {
	#partial switch ins.op {
	case .Split, .Split_Head:
		return true
	case .Rep, .Rep_Lazy:
		return ins.a != ins.b
	}
	return false
}

// For each instruction, the look-around whose body it lies in (the innermost), or -1. Nil for none.
@(require_results)
look_owners :: proc(insts: []Inst) -> []i32 {
	owner: []i32
	cur := i32(-1)
	for ins, i in insts {
		if ins.op == .Look {
			if owner == nil {
				ok: bool
				if owner, ok = gate_make([]i32, len(insts)); !ok {
					return nil
				}
				for &o in owner[:i] {
					o = -1
				}
			}
			owner[i] = cur
			cur = i32(i)
		} else if owner != nil {
			owner[i] = cur
			if ins.op == .Look_End && cur >= 0 {
				cur = owner[cur]
			}
		}
	}
	return owner
}
