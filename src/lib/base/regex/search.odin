package regex

// The search entry point. `search` asks the automata of dfa.odin and counting.odin first where they can answer, then
// runs the matcher of match.odin from each start the program can match at. Under Oniguruma and I-Regexp, each start
// is capped at ten million backtracks (ONIG_DEFAULT_RETRY_LIMIT_IN_MATCH) even when `steps` is larger; only ECMA lets
// `steps` exceed `MAX_RETRIES`.

import "base:intrinsics"
import "core:slice"
import "stury:lib/base/spell"

@(private)
MAX_RETRIES :: 10_000_000 // ONIG_DEFAULT_RETRY_LIMIT_IN_MATCH

// Default step cap for schema pattern validation and sample matching.
STEP_LIMIT :: u64(10_000)

@(private)
Matcher :: struct {
	re:          ^Regex,
	s:           string,
	start:       int, // where the search began, for \G
	slots:       []int,
	stack:       ^[dynamic]Entry,
	retries:     int, // the alternatives resumed, at this start, or in all under `Regex.linear`
	retry_cap:   int, // the most retries the run at this start may take
	earlier:     u64, // the retries of the runs before this start
	allowed:     int, // under `limited`, the retries the runs may take in all
	err:         Error,
	caps:        []int,
	best_len:    int, // under `longest`, the longest match so far
	keep:        int, // under `longest`, where the last match at this start kept from (\K)
	skip:        int, // the furthest position a (*SKIP) reached, before which the next start may not be
	counts:      []i64, // each callout's count (`Callout`)
	limit:       int, // the end of the text the match reads to, short of its end within an absent operator
	depth:       int, // calls not returned from
	behind:      Grapheme_Behind,
	seen, good:  []u64, // under `Regex.linear`, good only for a program with a look-around
	rows:        []int, // under `Regex.linear`, each instruction's first row of the visited set, nil when each has one
	radix:       []int, // under counter loops, the counts each loop's count is held to
	budget:      int, // under `Regex.linear`, the alternatives the search may resume
	log:         ^[dynamic]u32,
	looking:     int, // the look-arounds being matched, under `Regex.linear`
	room:        int, // under `Regex.linear`, the bytes the stack and the log may take beside the sets
	// Under `Regex.linear`, the sets hold the places from `lo` on, `width` places a row.
	lo, width:   int,
	skip_total:  u64,  // total steps spent in `skip_head` across all starts
	skip_sub:    u8,   // byte-work remainder in [0, SKIP_BYTES_PER_STEP)
	limited:     bool, // the caller gave `steps`
}
#assert(size_of(int) != 8 || size_of(Matcher) == 328)

// Finds the first match of `re` in `s` at or after byte `start` (`start > len(s)` returns `(false, {})`). `caps`
// receives the groups' byte bounds, 2 per group with the whole match first, -1 for a group that did not take part,
// and holds at most the program's groups. With no `caps` it only reports whether there is a match. `err` says why the
// search gave up, with Oniguruma's message.
//
// `steps` is the most work the search may do, counted in backtracks, exact-prefix skips, Teddy skips (including
// verification), `.Map` head scans, `next_window` scans, and counting-automaton set words, and `err.kind` is `.Steps`
// when it runs out, with the match undecided. Oniguruma and I-Regexp
// still cap retries per start at `MAX_RETRIES` even when `steps` is larger; only ECMA lets `steps` exceed it. With
// `steps` 0 the search keeps to the engine's own limits instead: Oniguruma's retry limit at each start, and the limits
// that `SEARCH_RESUMES` and `COUNTING_WORK` give. A caller with a `tape.Budget` refuses a spent budget itself, as 0
// here is not a spent one, and passes what is left. The memory limits are fixed. `scratch.spent` is what the search
// took, for the caller to charge.
@(require_results)
search :: proc(
	re: ^Regex,
	s: string,
	start: int,
	caps: []int,
	scratch: ^Scratch,
	steps: u64 = 0,
) -> (found: bool, err: Error) {
	ensure(scratch.held.gate != nil, "regex.search needs a Scratch from scratch_make")
	ensure(start >= 0, "regex.search: start must not be negative")
	ensure(
		len(caps) == 0 || 2 <= len(caps) && len(caps) <= 2 * len(re.names) && len(caps) & 1 == 0,
		"regex.search: caps hold 2 ints for at most each group",
	)
	scratch.spent = 0
	if intrinsics.expect(steps == 0, true) {
		if len(caps) == 0 && re.dfa != nil && re.ecma {
			if hit, judged := dfa_search(re.dfa, s, start, false, nil, scratch); judged {
				return hit, {}
			}
			if scratch.held.gate.failed {
				return false, MEMORY_OUT
			}
		}
		return search_slow(re, s, start, caps, scratch)
	}
	return search_limited(re, s, start, caps, scratch, int(min(steps, u64(max(int) - 1))))
}

@(private = "file", require_results)
search_slow :: #force_no_inline proc(
	re: ^Regex,
	s: string,
	start: int,
	caps: []int,
	scratch: ^Scratch,
) -> (found: bool, err: Error) {
	return search_body(re, s, start, caps, scratch, false, 0)
}

@(private = "file", cold, require_results)
search_limited :: #force_no_inline proc(
	re: ^Regex,
	s: string,
	start: int,
	caps: []int,
	scratch: ^Scratch,
	steps: int,
) -> (found: bool, err: Error) {
	return search_body(re, s, start, caps, scratch, true, steps)
}

@(private = "file", require_results)
try_dfa_whether :: #force_inline proc(
	re: ^Regex,
	s: string,
	from: int,
	$LIMITED: bool,
	bp: ^Step_Budget,
	scratch: ^Scratch,
) -> (hit, done: bool, err: Error) {
	if found, judged := dfa_search(re.dfa, s, from, LIMITED, bp, scratch); judged {
		when LIMITED {
			scratch.spent = u64(bp.spent)
		}
		return found, true, {}
	}
	if scratch.held.gate.failed {
		return false, true, MEMORY_OUT
	}
	when LIMITED {
		if bp.exceeded {
			scratch.spent = u64(bp.spent)
			return false, true, STEPS_OUT
		}
	}
	return false, false, {}
}

@(private = "file", require_results)
search_body :: #force_inline proc(
	re: ^Regex,
	s: string,
	start: int,
	caps: []int,
	scratch: ^Scratch,
	$LIMITED: bool,
	steps: int,
) -> (found: bool, err: Error) {
	when LIMITED {
		budget := Step_Budget{limit = steps}
		bp := &budget
		if len(caps) == 0 && re.dfa != nil && re.ecma {
			if hit, done, derr := try_dfa_whether(re, s, start, true, bp, scratch); done {
				return hit, derr
			}
		}
	} else {
		bp: ^Step_Budget = nil
	}
	jq_automaton, from, ok := automaton_start(re, s, start, min(steps, MAX_RETRIES) if LIMITED else MAX_RETRIES, len(caps) > 0, LIMITED, bp)
	if !ok {
		when LIMITED {
			if bp.exceeded {
				scratch.spent = u64(budget.spent)
				return false, STEPS_OUT
			}
		}
		return false, {}
	}
	if len(caps) == 0 && jq_automaton && from >= 0 {
		if hit, done, derr := try_dfa_whether(re, s, from, LIMITED, bp, scratch); done {
			return hit, derr
		}
	}
	// The automata give where the match ends and starts and how far a search reads. The backtracker then runs only at
	// that start, for the groups, and its visited set covers only that range.
	lo, width, first_start, last_start := 0, len(s) + 1, 0, len(s)
	if len(caps) > 0 && re.dfa != nil && re.dfa.first != nil && (jq_automaton || re.ecma) && from >= 0 {
		if re.dfa.reverse != nil {
			rev_from, rev_out := reverse_scan(re.dfa, s, from, true, LIMITED, bp)
			when LIMITED {
				scratch.spent = u64(budget.spent)
			}
			switch rev_out {
			case .No_Match:
				return false, {}
			case .Match:
				from = rev_from
			case .Fallback:
			case .Undecided:
				when LIMITED {
					if budget.exceeded {
						return false, STEPS_OUT
					}
				}
			}
		}
		end, reach, thread, judged := dfa_first(re.dfa, s, from, LIMITED, bp)
		if judged {
			when LIMITED {
				scratch.spent = u64(budget.spent)
			}
			if end < 0 {
				return false, {}
			}
			lo, width, first_start, last_start = from, reach - from + 1, from, end
			if begin, known := dfa_start(re.dfa, s, thread, end); known {
				if len(caps) == 2 {
					caps[0], caps[1] = begin, end
					return true, {}
				}
				lo, width, first_start, last_start = begin, reach - begin + 1, begin, begin
			}
		} else {
			when LIMITED {
				if budget.exceeded {
					scratch.spent = u64(budget.spent)
					return false, STEPS_OUT
				}
			}
		}
	}
	gate := scratch.held.gate
	gate.failed = false
	context.allocator = gate_allocator(gate)
	found, err = search_in(re, s, start, caps, scratch, LIMITED, bp, lo, width, first_start, last_start)
	if gate.failed {
		return false, MEMORY_OUT
	}
	return
}

@(private = "file", require_results)
run_count_search :: #force_inline proc(
	re: ^Regex,
	s: string,
	start: int,
	caps: []int,
	scratch: ^Scratch,
	after: bool,
	limit, skip_sub: int,
	$LIMITED: bool,
) -> (counted, decided: bool, work, new_sub: int, exhausted: bool) {
	new_sub = skip_sub
	when LIMITED {
		sb := Step_Budget{limit = limit, sub = skip_sub}
		counted, decided, work = count_search(re, s, start, caps, scratch, after, limit, &sb)
		new_sub = sb.sub
		exhausted = sb.exceeded || work >= limit
	} else {
		counted, decided, work = count_search(re, s, start, caps, scratch, after, limit, nil)
	}
	return
}

@(private = "file", require_results)
search_in :: proc(
	re: ^Regex,
	s: string,
	start: int,
	caps: []int,
	scratch: ^Scratch,
	$LIMITED: bool,
	prior: ^Step_Budget,
	lo, width, first_start, last_start: int,
) -> (found: bool, err: Error) {
	if intrinsics.expect(start > len(s), false) {
		return false, {}
	}
	used := u64(0)
	left, skip_sub := COUNTING_WORK, 0
	when LIMITED {
		used = u64(prior.spent)
		skip_sub = prior.sub
		left = prior.limit - int(used) if used < u64(prior.limit) else 0
		if prior.exceeded || left <= 0 {
			scratch.spent = used
			return false, STEPS_OUT
		}
	}
	counted, decided, work, new_sub, exhausted := run_count_search(re, s, start, caps, scratch, false, left, skip_sub, LIMITED)
	skip_sub = new_sub
	used += u64(work)
	scratch.spent = used
	if decided {
		return counted, {}
	}
	when LIMITED {
		if exhausted {
			return false, STEPS_OUT
		}
		left -= work
	}
	h := &scratch.held
	defer shrink(&h.stack)
	defer shrink(&h.rows)
	if len(h.slots) != re.slots {
		non_zero_resize(&h.slots, re.slots)
	}
	if len(h.counts) != len(re.callouts) {
		non_zero_resize(&h.counts, len(re.callouts))
	}
	if h.gate.failed {
		return false, {}
	}
	m := Matcher {
		re          = re,
		s           = s,
		start       = start,
		slots       = h.slots[:],
		counts      = h.counts[:],
		stack       = &h.stack,
		caps        = caps,
		best_len    = -1,
		limit       = len(s),
		lo          = lo,
		width       = width,
		skip_sub    = u8(skip_sub),
		limited     = LIMITED,
		allowed     = left,
		retry_cap   = min(left, MAX_RETRIES) if (LIMITED && !re.ecma) else (left if LIMITED else MAX_RETRIES),
	}
	if len(m.counts) > 0 {
		slice.zero(m.counts)
	}
	// The visited set is bounded by the text, so the memory cap replaces the retry limit and the jq stack cap. The set
	// persists across starts, so a search where a pair's outcome depends on the start (`longest`, `not_empty`) runs
	// without it, and so does a jq program whose set would pass the cap.
	linear := re.linear && !re.longest && !re.not_empty
	if linear {
		fallback, hit, done := setup_visited(&m, scratch, &used, left, LIMITED)
		if done {
			return hit, fallback
		}
		linear = m.room >= 0
	}
	defer if linear {
		shrink(&h.seen)
		shrink(&h.good)
		shrink(&h.log)
	}
	switch {
	case re.calls_or_limits:
		found = try_starts_limited(&m, first_start, last_start, true, false) when LIMITED else try_starts(&m, first_start, last_start, true, false)
	case linear:
		found = try_starts_limited(&m, first_start, last_start, false, true) when LIMITED else try_starts(&m, first_start, last_start, false, true)
	case:
		found = try_starts_limited(&m, first_start, last_start, false, false) when LIMITED else try_starts(&m, first_start, last_start, false, false)
	}
	err = m.err
	scratch.spent = used + (m.skip_total when LIMITED else 0) + m.earlier + u64(m.retries)
	if !h.gate.failed && re.counting != nil && err.kind != .None && err.kind != .Callout && (!LIMITED || err.kind != .Steps) {
		// What the counting search may still read is what the backtracker left of the limit, none of it when spent.
		remaining := m.allowed - int(m.earlier) - m.retries if LIMITED else COUNTING_WORK
		if remaining > 0 {
			counted, decided, work, _, exhausted = run_count_search(re, s, start, caps, scratch, true, remaining, int(m.skip_sub), LIMITED)
			used += u64(work)
			scratch.spent = used + (m.skip_total when LIMITED else 0) + m.earlier + u64(m.retries)
			if decided {
				return counted, {}
			}
			when LIMITED {
				if exhausted {
					return false, STEPS_OUT
				}
			}
		}
	}
	return found, err
}

// Sizes and allocates the visited sets for a linear search, or resolves an oversized ECMA search through `count_search`.
@(private = "file", require_results)
setup_visited :: #force_no_inline proc(
	m: ^Matcher,
	scratch: ^Scratch,
	used: ^u64,
	left: int,
	limited: bool,
) -> (err: Error, hit, done: bool) {
	re, s, h := m.re, m.s, &scratch.held
	m.rows, m.radix = re.visited.rows, nil
	plain, most := total_rows(re, m.rows), MAX_BYTES
	if re.visited.counters != nil {
		m.rows, m.radix, plain = counted_rows(re, m.width, scratch)
		if h.gate.failed {
			return {}, false, true
		}
		most = COUNTED_BYTES
	}
	switch {
	case limited:
		m.budget = left
	case re.ecma:
		m.budget = max(SEARCH_RESUMES, sat_mul(sat_mul(SEARCH_WORK, plain), m.width))
	case:
		m.budget = max(int)
	}
	rows := total_rows(re, m.rows)
	words := set_words(rows, m.width)
	m.room = visited_room(re, rows, m.width, most)
	if m.room < 0 {
		if !re.ecma {
			return {}, false, false
		}
		counted, decided, exhausted: bool
		work, new_sub: int
		if limited {
			counted, decided, work, new_sub, exhausted = run_count_search(re, s, m.start, m.caps, scratch, true, left, int(m.skip_sub), true)
		} else {
			counted, decided, work, new_sub, exhausted = run_count_search(re, s, m.start, m.caps, scratch, true, COUNTING_WORK, 0, false)
		}
		_ = new_sub
		used^ += u64(work)
		scratch.spent = used^
		if decided {
			return {}, counted, true
		}
		return STEPS_OUT if limited && exhausted else MEMORY_OUT, false, true
	}
	non_zero_resize(&h.seen, words)
	if h.gate.failed {
		return {}, false, true
	}
	slice.zero(h.seen[:])
	m.seen = h.seen[:]
	if re.visited.owner != nil {
		non_zero_resize(&h.good, words)
		if h.gate.failed {
			shrink(&h.seen)
			return {}, false, true
		}
		slice.zero(h.good[:])
		m.good = h.good[:]
	}
	clear(&h.log)
	m.log = &h.log
	return {}, false, false
}

// Whether the automaton of dfa.odin may answer a jq search, and from where it reads. Oniguruma's search gives up past
// its retry limit where the automata would still answer, so under jq they answer only where the visited set runs the
// program (never hitting Oniguruma's retry limit; the one-pass DFA does zero backtracks and bounds `.Exact` skips via
// `Step_Budget` under `steps > 0`), or where no start can take as many retries as `retries`. Under jq the automata
// start at Oniguruma's first start, which its optimizer can place past a match. The starts it skips after that cannot
// have a match, but when it searches windows of starts in turn (`high < last` in `try_starts`) the backtracker does
// the search. `ok` is false when no start can match.
@(private = "file", require_results)
automaton_start :: #force_inline proc(
	re: ^Regex,
	s: string,
	start: int,
	retries: int,
	has_caps: bool,
	limited: bool,
	budget: ^Step_Budget,
) -> (
	jq_automaton: bool,
	from: int,
	ok: bool,
) {
	jq_automaton =
		!re.ecma && re.dfa != nil && (!has_caps || re.dfa.first != nil) && !re.longest && !re.not_empty && !re.calls_or_limits
	if jq_automaton {
		if re.linear {
			jq_automaton = visited_room(re, total_rows(re, re.visited.rows), len(s) + 1) >= 0
		} else {
			left := len(s) - min(start, len(s))
			if !limited && left <= int(max(i32)) {
				jq_automaton = left <= int(re.dfa.safe_left)
			} else {
				jq_automaton = retries_bounded(re.dfa, left, retries)
			}
		}
	}
	from = start
	if jq_automaton && re.narrowed && start <= len(s) {
		first, last, _, high, found := search_starts(re.opt, s, start, budget)
		if !found {
			return jq_automaton, from, false
		}
		from = first if high >= last else -1
	}
	return jq_automaton, from, true
}

// The counting search's answer to a search of an ECMA program with counted repeats that reads no bounds: `after`
// false for a program with counter loops, before the backtracker, and true for one without, once the backtracker gave
// up. `judged` is false when it does not run or does not decide. `work` is the set words it read, which it holds to
// `limit`, above 0.
@(private = "file", require_results)
count_search :: #force_inline proc(
	re: ^Regex,
	s: string,
	start: int,
	caps: []int,
	scratch: ^Scratch,
	after: bool,
	limit: int,
	budget: ^Step_Budget,
) -> (found, judged: bool, work: int) {
	if len(caps) > 0 || re.counting == nil || re.counting.loops == after {
		return
	}
	found, judged, work = counting_search(re, s, start, scratch, limit, budget)
	shrink(&scratch.held.seen)
	shrink(&scratch.held.rows)
	return
}

// Frees `a` when its capacity passes KEEP_BYTES, instead of keeping it for the next search.
@(private = "file")
shrink :: proc(a: ^[dynamic]$T) {
	if cap(a) > KEEP_BYTES / size_of(T) {
		allocator := a.allocator
		delete(a^)
		a^ = nil
		a.allocator = allocator
	}
}

@(private = "file", cold, require_results)
charge_matcher_skip :: #force_no_inline proc "contextless" (m: ^Matcher, sb: ^Step_Budget, rem: int, is_set: bool) -> (stop: bool) {
	m.skip_sub = u8(sb.sub)
	delta := sb.spent
	m.skip_total += u64(delta)
	if delta > 0 {
		m.allowed = max(m.allowed - delta, 0)
	}
	if sb.exceeded {
		m.err = STEPS_OUT
		return true
	}
	if delta > 0 {
		if is_set {
			m.budget = max(m.budget - delta, 0)
		} else {
			m.retry_cap = min(m.retry_cap, max(rem - delta, 0))
		}
	}
	return false
}

@(private = "file", cold, require_results)
begin_matcher_budget :: #force_inline proc "contextless" (m: ^Matcher) -> (sb: Step_Budget, rem: int, ok: bool) {
	rem = m.allowed - int(m.earlier) - m.retries
	if rem <= 0 {
		m.err = STEPS_OUT
		return {}, 0, false
	}
	return Step_Budget{limit = rem, sub = int(m.skip_sub)}, rem, true
}

@(private = "file", cold, require_results)
try_skip_limited :: #force_no_inline proc "contextless" (m: ^Matcher, re: ^Regex, s: string, at: int, is_set: bool) -> (next: int, stop: bool) {
	sb, rem, ok := begin_matcher_budget(m)
	if !ok {
		return -1, true
	}
	k := skip_exact_budget(s[at:], re.head.exact, &sb) if re.head.kind == .Exact else skip_teddy_budget(re.head.teddy, s[at:], &sb)
	next = at + k if k >= 0 else -1
	if charge_matcher_skip(m, &sb, rem, is_set) {
		return -1, true
	}
	return next, next < 0
}

@(private = "file", cold, require_results)
try_starts_budget :: #force_no_inline proc "contextless" (m: ^Matcher, o: ^Search_Opt, s: string, start: int, is_set: bool) -> (first, last, limit, high: int, ok: bool) {
	sb, rem, bok := begin_matcher_budget(m)
	if !bok {
		return
	}
	first, last, limit, high, ok = search_starts(o, s, start, &sb)
	if charge_matcher_skip(m, &sb, rem, is_set) {
		return 0, 0, 0, 0, false
	}
	return
}

@(private = "file", cold, require_results)
try_window_limited :: #force_no_inline proc "contextless" (m: ^Matcher, o: ^Search_Opt, s: string, at, limit: int, high: ^int, is_set: bool) -> (next: int, stop: bool) {
	sb, rem, ok := begin_matcher_budget(m)
	if !ok {
		return -1, true
	}
	next = next_window(o, s, at, limit, high, &sb)
	if charge_matcher_skip(m, &sb, rem, is_set) {
		return -1, true
	}
	return next, next < 0
}

@(private = "file", cold, require_results)
try_map_limited :: #force_no_inline proc "contextless" (m: ^Matcher, h: ^Search_Opt, s: string, at: int, is_set: bool) -> (next: int, stop: bool) {
	sb, rem, ok := begin_matcher_budget(m)
	if !ok {
		return -1, true
	}
	max_work, work_ok := budget_max_work(&sb)
	if !work_ok {
		m.err = STEPS_OUT
		return -1, true
	}
	scan_end := at + int(min(max_work, u64(len(s) - at)))
	res := next_head_byte(h, s[:scan_end], at)
	if res >= 0 {
		charge_skip_bytes(&sb, u64(res - at + 1))
		next = res
	} else {
		charge_skip_bytes(&sb, u64(scan_end - at))
		next = -1
	}
	if charge_matcher_skip(m, &sb, rem, is_set) {
		return -1, true
	}
	return next, next < 0
}

@(private = "file", require_results)
try_starts :: proc(m: ^Matcher, first_start, last_start: int, $EXT, $SET: bool) -> bool {
	return try_starts_in(m, first_start, last_start, EXT, SET, false)
}

@(private = "file", cold, require_results)
try_starts_limited :: #force_no_inline proc(m: ^Matcher, first_start, last_start: int, $EXT, $SET: bool) -> bool {
	return try_starts_in(m, first_start, last_start, EXT, SET, true)
}

@(private = "file", require_results)
try_starts_in :: #force_inline proc(m: ^Matcher, first_start, last_start: int, $EXT, $SET, $LIMITED: bool) -> bool {
	re, s, start := m.re, m.s, m.start
	first, last, limit, high := start, len(s), len(s), INFINITE_LEN
	if re.narrowed {
		ok: bool
		when LIMITED {
			first, last, limit, high, ok = try_starts_budget(m, re.opt, s, start, SET)
		} else {
			first, last, limit, high, ok = search_starts(re.opt, s, start)
		}
		if !ok {
			return false
		}
	}
	first, last = max(first, first_start), min(last, last_start)
	// A string or map the optimizer finds at a bounded distance gives each window of starts, low to high, a match
	// holding it there can have. Other searches try every start in a single window.
	windowed := high < last
	at := first
	starts: for at <= last {
		end := last
		if windowed {
			when LIMITED {
				stop: bool
				if at, stop = try_window_limited(m, re.opt, s, at, limit, &high, SET); stop {
					break
				}
			} else {
				if at = next_window(re.opt, s, at, limit, &high); at < 0 {
					break
				}
			}
			end = min(high, last)
		}
		for at <= end {
			when LIMITED {
				if re.head.kind == .Exact || re.head.kind == .Teddy {
					stop: bool
					if at, stop = try_skip_limited(m, re, s, at, SET); stop {
						if m.err.kind != .None {
							return false
						}
						break starts
					}
				} else if re.head.kind == .Map {
					stop: bool
					if at, stop = try_map_limited(m, re.head, s, at, SET); stop {
						if m.err.kind != .None {
							return false
						}
						break starts
					}
				}
			} else {
				if at = skip_head(re.head, s, at, nil, true); at < 0 {
					break starts
				}
			}
			if at > end {
				break
			}
			if run(m, at, EXT, SET) {
				return true
			}
			if m.err.kind != .None {
				return false
			}
			if at >= len(s) {
				break starts
			}
			at = max(at + spell.lead_width(s[at]), m.skip)
		}
		if !windowed {
			break
		}
	}
	return m.best_len >= 0
}
