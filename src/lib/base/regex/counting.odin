#+private
package regex

// The search that decides an ECMA program with counted repeats in one pass over the text, for a caller that reads no
// bounds. It follows every thread at once, as an automaton does, and keeps for each instruction the set of counts of
// the repeats around it, as in Turoňová et al., "Regex Matching with Counting-Set Automata" (OOPSLA 2020).
//
// A thread at an instruction is its counts of the repeats around it. Past a repeat's least count, a smaller count
// leaves open every way on that a larger one does, so of the counts from the least on, with the counts of the repeats
// around equal, only the smallest is kept. An instruction's set has a bit for each count of each repeat around it
// short of the innermost one, times the innermost one's least count plus one, the last bit standing for the counts
// from the least on, whose smallest is kept beside it. A count that the text is too short to pass is not kept, so a
// counter loop holds min(most, least + the text's length) + 1 counts and a repeated character min(most, the text's
// length) + 1, where `{n,}` holds n + 1.
//
// It decides the program's language, as the automata do (dfa.odin): an iteration that matches empty past a repeat's
// least count is followed here though ECMA fails it, since the count it reaches is one a thread with an iteration
// fewer has at the same place.

import "base:intrinsics"
import "core:slice"
import "stury:lib/base/spell"

// The repeats of an ECMA program that `counting_search` follows, kept behind a pointer since a Regex is copied.
Counting :: struct {
	repeats: []Counted,
	of:      []i32, // the innermost repeat each instruction lies in, -1 for none
	reach:   int, // the most bytes one reading instruction steps over
	loops:   bool, // the program has counter loops, whose budget the backtracker would spend
}

// A counter loop, from its Count to its Count_Next, or a Rep's character, with its least and most counts (-1: no
// bound) and the repeat around it, -1 for none.
@(private = "file")
Counted :: struct {
	least, most, outer: i32,
	rep:                bool,
}
#assert(size_of(Counted) == 16)

// The repeats of `insts` for `counting_search`, or nil when the program has an instruction the search does not follow,
// a look-around or a back reference among them.
@(require_results)
counting_of :: proc(insts: []Inst) -> ^Counting {
	reach := 4
	for ins in insts {
		#partial switch ins.op {
		case .Str:
			reach = max(reach, int(ins.b))
		case .Assert:
			if Assert_Kind(ins.a) >= .Fail {
				return nil
			}
		case .Match, .Char_Fold, .Any, .Any_All, .Class, .Split, .Split_Head, .Jmp, .Save, .Set, .Check, .Unset, .Rep,
		     .Rep_Lazy, .Count_Reset, .Count, .Count_Lazy, .Count_Next, .Count_Check:
		case:
			return nil
		}
	}
	c, ok := gate_new(Counting)
	if !ok {
		return nil
	}
	c.reach = reach
	if c.of, ok = gate_make([]i32, len(insts)); !ok {
		return nil
	}
	slice.fill(c.of, -1)
	repeats := make([dynamic]Counted)
	for ins, pc in insts {
		#partial switch ins.op {
		case .Count_Reset:
			c.loops = true
			loop, bounds := insts[pc + 1], insts[pc + 2]
			if !gate_append(&repeats, Counted{bounds.a, bounds.b, c.of[pc], false}) {
				return nil
			}
			slice.fill(c.of[pc + 1:int(loop.b)], i32(len(repeats) - 1))
		case .Rep, .Rep_Lazy:
			if !gate_append(&repeats, Counted{ins.a, ins.b, c.of[pc], true}) {
				return nil
			}
			c.of[pc + 1] = i32(len(repeats) - 1)
		}
	}
	c.repeats = repeats[:]
	return c
}

// Each instruction's threads at one place, or those arriving at a place ahead: a bit for each, and for each count of
// the repeats around the innermost one, the smallest of its counts from its least on.
@(private = "file")
Sets :: struct {
	bits:  []u64,
	least: []int,
}

// The threads of a search: those at the place being read (`cur`), with what of them is still to be followed (`delta`),
// and those arriving at the next `ring` places, in a ring indexed by the place. Each list holds an instruction at most
// once, which its bit in the bit set beside it tells.
@(private = "file")
Threads :: struct {
	re:               ^Regex,
	radix, slots:     []int, // each repeat's counts kept as a repeat around another, and as the innermost one
	words, blocks:    []int, // each instruction's first word of `bits` and first entry of `least`, the totals last
	cur:              Sets,
	delta, tmp:       []u64,
	live_set, queued: []u64,
	live, stack:      []int,
	lived, stacked:   int,
	ring:             Sets, // a slot's sets after another's
	touched:          []u64, // per slot of the ring, the instructions arriving there
	arrivals:         []int,
	arrived:          []int, // per slot, the number of its arrivals
	arriving:         int, // the arrivals in all slots
	work:             int,
}

// The set words a search reads when its caller gives no step budget, past which it gives the search back to the
// backtracker.
COUNTING_WORK :: 1 << 28

// Whether `re`'s program matches in `s` at or after byte `start`, its starts those `search` tries. `judged` is false
// when the sets the text allows would pass COUNTED_BYTES, on allocator OOM, when `budget` is exhausted, or when the
// search would read more than `limit` set words. `work` is the set words read plus any skip steps charged to `budget`.
@(require_results)
counting_search :: #force_no_inline proc(
	re: ^Regex,
	s: string,
	start: int,
	scratch: ^Scratch,
	limit: int,
	budget: ^Step_Budget = nil,
) -> (found, judged: bool, work: int) {
	// `counting_search` only runs when `len(caps) == 0`, so `first_start`/`last_start` narrowing never applies here.
	st := Starts{at = start, last = len(s), limit = len(s), high = INFINITE_LEN}
	if re.narrowed {
		ok: bool
		if st.at, st.last, st.limit, st.high, ok = search_starts(re.opt, s, start, budget); !ok {
			return false, budget == nil || !budget.exceeded, budget.spent if budget != nil else 0
		}
	}
	st.windowed = st.high < st.last
	st.end = st.at - 1 if st.windowed else st.last
	next := next_start(&st, re, s, budget)
	if budget != nil && budget.exceeded {
		return false, false, budget.spent
	}
	if next > len(s) {
		return false, true, budget.spent if budget != nil else 0
	}
	text := len(s) - next
	ring := min(re.counting.reach, max(text, 0)) + 1
	t, fit := counting_init(re, text, ring, scratch)
	if !fit {
		return false, false, budget.spent if budget != nil else 0
	}
	n := len(re.insts)
	flags := (n + 63) / 64

	m := Matcher{re = re, s = s, start = start, limit = len(s)}
	slot := next % ring
	for p := next; p <= len(s); {
		if t.arriving == 0 && p < next {
			if next > len(s) {
				break
			}
			p = next // no thread is under way before the next start
			slot = p % ring
		}
		if t.arrived[slot] > 0 || p == next {
			if t.arrived[slot] > 0 {
				slot_sets := ring_slot(&t, slot)
				for pc in t.arrivals[slot * n:][:t.arrived[slot]] {
					bits := slot_sets.bits[t.words[pc]:t.words[pc + 1]]
					for w, i in bits {
						for x := w; x != 0; x &= x - 1 {
							o, count := thread(&t, slot_sets, pc, i * 64 + int(intrinsics.count_trailing_zeros(x)))
							add(&t, pc, o, count)
						}
					}
					slice.zero(bits)
					t.touched[slot * flags + (pc >> 6)] &~= 1 << (u64(pc) & 63)
				}
				t.arriving -= t.arrived[slot]
				t.arrived[slot] = 0
			}
			if p == next {
				add(&t, 0, 0, 0)
				if budget != nil {
					budget.limit = max(limit - t.work, 0)
				}
				next = next_start(&st, re, s, budget)
				if budget != nil && budget.exceeded {
					return false, false, t.work + budget.spent
				}
			}
			work_limit := limit - budget.spent if budget != nil else limit
			if matched, over := close_threads(&t, &m, p, work_limit); over {
				return false, false, t.work + (budget.spent if budget != nil else 0)
			} else if matched {
				return true, true, t.work + (budget.spent if budget != nil else 0)
			}
			over := read_threads(&t, s, p, slot, ring, work_limit)
			for pc in t.live[:t.lived] {
				slice.zero(t.cur.bits[t.words[pc]:t.words[pc + 1]])
				t.live_set[pc >> 6] &~= 1 << (u64(pc) & 63)
			}
			t.lived = 0
			if over || t.work > work_limit {
				return false, false, t.work + (budget.spent if budget != nil else 0)
			}
		}
		p += 1
		slot += 1
		if slot == ring {
			slot = 0
		}
	}
	return false, true, t.work + (budget.spent if budget != nil else 0)
}

@(private = "file")
take_words :: #force_inline proc(sets: ^[]u64, n: int) -> []u64 {
	part := sets[:n]
	sets^ = sets[n:]
	return part
}

// Sizes and slices `scratch`'s buffers for `counting_search`, returning ok false past COUNTED_BYTES or on OOM.
@(private = "file", require_results)
counting_init :: proc(re: ^Regex, text, ring: int, scratch: ^Scratch) -> (t: Threads, ok: bool) {
	c := re.counting
	n, k := len(re.insts), len(c.repeats)
	flags := (n + 63) / 64
	meta_len := u64(3) * u64(k) + u64(2) * u64(n + 1)
	if meta_len * size_of(int) > COUNTED_BYTES {
		return {}, false
	}
	// Stage 1: allocate tiny repeat/instruction metadata first so rejected nested repeats never resize full `rows`.
	non_zero_resize(&scratch.held.rows, int(meta_len))
	if scratch.held.gate.failed {
		return {}, false
	}
	meta := scratch.held.rows[:]
	t = Threads{re = re}
	cells: []int // the counts of a repeat and those around it, each kept whole
	t.radix, meta = meta[:k], meta[k:]
	t.slots, meta = meta[:k], meta[k:]
	cells, meta = meta[:k], meta[k:]
	t.words, meta = meta[:n + 1], meta[n + 1:]
	t.blocks = meta[:n + 1]
	most_cells := COUNTED_BYTES * 8 + 1
	for r, i in c.repeats {
		least, most, outer := int(r.least), int(r.most), int(r.outer)
		bound := most if most >= 0 else least
		span := min(bound, text) if r.rep else (bound if text >= bound - least else least + text)
		if span >= most_cells {
			return {}, false
		}
		t.radix[i] = span + 1
		t.slots[i] = min(least, span) + 1
		cells[i] = min(sat_mul(t.radix[i], cells[outer] if outer >= 0 else 1), most_cells)
	}
	t.words[0], t.blocks[0] = 0, 0
	widest := 1
	for pc in 0 ..< n {
		blocks, width := 1, 1
		if rk := c.of[pc]; rk >= 0 {
			outer := int(c.repeats[rk].outer)
			blocks = cells[outer] if outer >= 0 else 1
			width = min(sat_mul(blocks, t.slots[rk]), most_cells)
		}
		widest = max(widest, (width + 63) / 64)
		t.words[pc + 1] = min(t.words[pc] + (width + 63) / 64, most_cells)
		t.blocks[pc + 1] = min(t.blocks[pc] + blocks, most_cells)
	}
	words, blocks := t.words[n], t.blocks[n]
	base_rows_len := meta_len + u64(2) * u64(n) + u64(ring) * u64(n) + u64(ring)
	if base_rows_len * size_of(int) > COUNTED_BYTES {
		return {}, false
	}
	// Stage 2: store `least` entries in `rows` (`[]int`) to avoid wasting 8 B/entry on 32-bit targets.
	least_len := u64(1 + ring) * u64(blocks)
	rows_len := base_rows_len + least_len
	sets_words := u64(2 + ring) * u64(words) + u64(widest) + u64(2 + ring) * u64(flags)
	if rows_len * size_of(int) + sets_words * size_of(u64) > COUNTED_BYTES {
		return {}, false
	}
	non_zero_resize(&scratch.held.rows, int(rows_len))
	if scratch.held.gate.failed {
		return {}, false
	}
	non_zero_resize(&scratch.held.seen, int(sets_words))
	if scratch.held.gate.failed {
		return {}, false
	}
	rows := scratch.held.rows[:]
	t.radix, rows = rows[:k], rows[k:]
	t.slots, rows = rows[:k], rows[k:]
	rows = rows[k:] // skip `cells`
	t.words, rows = rows[:n + 1], rows[n + 1:]
	t.blocks, rows = rows[:n + 1], rows[n + 1:]
	t.live, rows = rows[:n], rows[n:]
	t.stack, rows = rows[:n], rows[n:]
	t.arrivals, rows = rows[:ring * n], rows[ring * n:]
	t.arrived, rows = rows[:ring], rows[ring:]
	cur_least, ring_least := rows[:blocks], rows[blocks:]
	sets := scratch.held.seen[:]
	slice.zero(sets)
	slice.zero(t.arrived)
	slice.zero(cur_least)
	slice.zero(ring_least)
	t.cur = {take_words(&sets, words), cur_least}
	t.delta, t.tmp = take_words(&sets, words), take_words(&sets, widest)
	t.live_set, t.queued = take_words(&sets, flags), take_words(&sets, flags)
	t.touched = take_words(&sets, ring * flags)
	t.ring = {take_words(&sets, ring * words), ring_least}
	return t, true
}

// Follows the threads at `pos` through the instructions that read nothing.
// Returns `matched` once one reaches Match, or `over` if `t.work` passes `limit`.
@(private = "file", require_results)
close_threads :: proc(t: ^Threads, m: ^Matcher, pos, limit: int) -> (matched, over: bool) {
	re := t.re
	for t.stacked > 0 {
		if t.work > limit {
			return false, true
		}
		t.stacked -= 1
		pc := t.stack[t.stacked]
		t.queued[pc >> 6] &~= 1 << (u64(pc) & 63)
		ins := re.insts[pc]
		if ins.op == .Match {
			return true, false
		}
		delta := t.delta[t.words[pc]:t.words[pc + 1]]
		bits := t.tmp[:len(delta)]
		copy(bits, delta)
		slice.zero(delta)
		t.work += len(bits)
		if t.work > limit {
			return false, true
		}
		for w, i in bits {
			for x := w; x != 0; x &= x - 1 {
				o, count := thread(t, t.cur, pc, i * 64 + int(intrinsics.count_trailing_zeros(x)))
				follow(t, m, pc, ins, pos, o, count)
			}
		}
	}
	return false, false
}

@(private = "file", require_results)
reads_char :: #force_inline proc "contextless" (op: Op) -> bool {
	#partial switch op {
	case .Str, .Char_Fold, .Any, .Any_All, .Class:
		return true
	}
	return false
}

// Moves the thread at `pc` of counts `o` of the repeats around the innermost one and `count` of that one on through an
// instruction that reads nothing.
@(private = "file")
follow :: proc(t: ^Threads, m: ^Matcher, pc: int, ins: Inst, pos, o, count: int) {
	c := t.re.counting
	#partial switch ins.op {
	case .Split:
		add(t, int(ins.a), o, count)
		add(t, int(ins.b), o, count)
	case .Split_Head:
		add(t, pc + 1, o, count)
		add(t, int(ins.b), o, count)
	case .Jmp:
		add(t, int(ins.a), o, count)
	case .Save, .Set, .Unset, .Check, .Count_Check:
		add(t, pc + 1, o, count)
	case .Assert:
		if assert_at(m, Assert_Kind(ins.a), pos) {
			add(t, pc + 1, o, count)
		}
	case .Rep, .Rep_Lazy, .Count_Reset:
		if k := c.of[pc]; k >= 0 {
			add(t, pc + 1, o * t.radix[k] + count, 0)
		} else {
			add(t, pc + 1, 0, 0)
		}
	case .Count, .Count_Lazy:
		r := c.repeats[c.of[pc]]
		if count < int(r.most) {
			add(t, pc + 2, o, count)
		}
		if count >= int(r.least) {
			leave(t, int(ins.b), int(r.outer), o)
		}
	case .Count_Next:
		if count + 1 < t.radix[c.of[pc]] {
			add(t, int(ins.b), o, count + 1)
		}
	case:
		if reads_char(ins.op) {
			if k := c.of[pc]; k >= 0 {
				if r := c.repeats[k]; r.rep && count >= int(r.least) {
					leave(t, pc + 1, int(r.outer), o)
				}
			}
		}
	}
}

// Adds the thread of counts `o` of the repeats around a repeat that it leaves, whose outer repeat is `outer`, at `pc`.
@(private = "file")
leave :: #force_inline proc(t: ^Threads, pc, outer, o: int) {
	if outer < 0 {
		add(t, pc, 0, 0)
	} else {
		add(t, pc, o / t.radix[outer], o % t.radix[outer])
	}
}

// The threads at `pos` that read a character send what they become to the place after it.
// Returns true if `t.work` passes `limit`.
@(private = "file", require_results)
read_threads :: proc(t: ^Threads, s: string, pos, slot, ring, limit: int) -> bool {
	re := t.re
	c := re.counting
	for pc in t.live[:t.lived] {
		ins := re.insts[pc]
		if !reads_char(ins.op) {
			continue
		}
		next := step(re, ins, s, pos)
		if next < 0 {
			continue
		}
		bits := t.cur.bits[t.words[pc]:t.words[pc + 1]]
		t.work += len(bits)
		if t.work > limit {
			return true
		}
		k := c.of[pc]
		repeated := k >= 0 && c.repeats[k].rep
		unbounded := repeated && c.repeats[k].most < 0
		to := pc if repeated else pc + 1
		next_slot := slot + (next - pos)
		if next_slot >= ring {
			next_slot -= ring
		}
		for w, i in bits {
			for x := w; x != 0; x &= x - 1 {
				o, count := thread(t, t.cur, pc, i * 64 + int(intrinsics.count_trailing_zeros(x)))
				if !repeated {
					arrive(t, next_slot, to, o, count)
				} else if count + 1 < t.radix[k] {
					arrive(t, next_slot, to, o, count + 1) // a repeated character counts one more
				} else if unbounded {
					arrive(t, next_slot, to, o, count) // `{n,}` holds its count at n
				}
			}
		}
	}
	return false
}

// The thread of bit `bit` of `pc`'s set in `sets`: its counts `o` of the repeats around the innermost one, and `count`
// of that one.
@(private = "file", require_results)
thread :: #force_inline proc(t: ^Threads, sets: Sets, pc, bit: int) -> (o, count: int) {
	k := t.re.counting.of[pc]
	if k < 0 {
		return 0, 0
	}
	slots := t.slots[k]
	o, count = bit / slots, bit % slots
	if count == slots - 1 {
		count = sets.least[t.blocks[pc] + o]
	}
	return
}

// Puts the thread of counts `o` and `count` at `pc` in `sets`. Returns its bit, or -1 when `sets` already had it or
// one with a smaller count from the least on.
@(private = "file", require_results)
put :: #force_inline proc(t: ^Threads, sets: Sets, pc, o, count: int) -> int {
	k := t.re.counting.of[pc]
	bit, slots := 0, 0
	if k >= 0 {
		slots = t.slots[k]
		bit = o * slots + min(count, slots - 1)
	}
	at := t.words[pc] * 64 + bit
	had := has_bit(sets.bits, at)
	if k >= 0 && count >= slots - 1 {
		least := &sets.least[t.blocks[pc] + o]
		if had && count >= least^ {
			return -1
		}
		least^ = count
		if had {
			return bit
		}
	} else if had {
		return -1
	}
	add_bit(sets.bits, at)
	return bit
}

// Adds the thread of counts `o` and `count` at `pc` to the place being read, to be followed when it is new.
@(private = "file")
add :: proc(t: ^Threads, pc, o, count: int) {
	bit := put(t, t.cur, pc, o, count)
	if bit < 0 {
		return
	}
	add_bit(t.delta, t.words[pc] * 64 + bit)
	if !has_bit(t.live_set, pc) {
		add_bit(t.live_set, pc)
		t.live[t.lived] = pc
		t.lived += 1
	}
	if !has_bit(t.queued, pc) {
		add_bit(t.queued, pc)
		t.stack[t.stacked] = pc
		t.stacked += 1
	}
}

// Adds the thread of counts `o` and `count` at `pc` to those arriving at ring slot `slot`, listing `pc` there.
@(private = "file")
arrive :: proc(t: ^Threads, slot, pc, o, count: int) {
	n := len(t.live)
	_ = put(t, ring_slot(t, slot), pc, o, count)
	touched := t.touched[slot * ((n + 63) / 64):]
	if !has_bit(touched, pc) {
		add_bit(touched, pc)
		t.arrivals[slot * n + t.arrived[slot]] = pc
		t.arrived[slot] += 1
		t.arriving += 1
	}
}

// The sets arriving at the ring's `slot`.
@(private = "file", require_results)
ring_slot :: #force_inline proc(t: ^Threads, slot: int) -> Sets {
	words, blocks := t.words[len(t.live)], t.blocks[len(t.live)]
	return {t.ring.bits[slot * words:][:words], t.ring.least[slot * blocks:][:blocks]}
}

// The next start of `st`, as `try_starts` takes them, past the text's end for none.
@(private = "file", require_results)
next_start :: proc(st: ^Starts, re: ^Regex, s: string, budget: ^Step_Budget = nil) -> int {
	for st.at <= st.last {
		if !advance_window(st, re.opt, s, budget) {
			break
		}
		at := skip_head(re.head, s, st.at, budget, true)
		if at < 0 {
			return len(s) + 1
		}
		st.at = at
		if at <= st.end {
			st.at = at + spell.lead_width(s[at]) if at < len(s) else st.last + 1
			return at
		}
	}
	st.at = st.last + 1
	return len(s) + 1
}
