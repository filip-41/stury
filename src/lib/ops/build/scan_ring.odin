package build

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Negative-index and slice-from-end ring tracking, element dropping, and rewalk replay for `Scanner`.

// Takes the demand nodes that pick element `index`, whose token is `t`, of the array `f` at depth `d`. Returns whether
// the walk goes on, which a refused growth or a stop at a cut ends.
// `#no_bounds_check` invariants: `f.live + f.n_live <= h.live.len`, `h.picks.cap >= len(h.demand.edges) + 1`, and when
// `index >= u64(f.u.arr.ring_k)` the ring holds `ring_k` entries starting at `f.u.arr.ring`.
@(private, require_results)
scan_element :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs, f: ^Scan_Frame, index: u64, t: tape.Token, d: u64) -> (hook.Regs, bool) #no_bounds_check {
	s := s
	h.picks.len = 0
	h.flags -= {.By_Place}
	// A replaying array's steps are all from the end, and pick at its close.
	if .Replays in f.flags {
		k := u64(f.u.arr.ring_k)
		if index >= k {
			h.tokens.data[f.u.arr.ring + u32(index % k)] = t
			return s, true
		}
		scan_push(h, &h.tokens, t)
		return s, h.b.err == nil
	}
	dm := h.demand
	for n in h.live.data[f.live:][:f.n_live] {
		node := dm.nodes[n]
		for edge in dm.edges[node.edges:][:node.n_edges] {
			#partial switch step in edge.step {
			case tape.Index:
				// Every element a negative index may take is kept, and the answers of those it does not take go.
				if step < 0 || u64(step) == index {
					scan_put(&h.picks, edge.to)
					h.flags += {.By_Place}
				}
			case tape.All:
				if all_takes(step.limit, index, false, h.dups) {
					scan_put(&h.picks, edge.to)
					// A step or path limit leaves the array partial, so each element it keeps holds its place.
					if step.limit > 0 || h.demand.limited {
						h.flags += {.By_Place}
					}
				} else if .Settles in h.flags && index == u64(step.limit) && !scan_cut(h, edge.to, d) {
					return s, false
				}
			case tape.Slice:
				if slice_takes(step, index, 0) {
					scan_put(&h.picks, edge.to)
					h.flags += {.By_Place}
				} else if .Settles in h.flags && index == tape.slice_cut(step) && !scan_cut(h, edge.to, d) {
					return s, false
				}
			}
		}
	}
	if f.u.arr.ring_k == 0 {
		return s, true
	}
	// The ring is at the end of its list while the elements arrive, because an inner frame's close cuts the list back,
	// so it grows with the elements up to its size.
	k := u64(f.u.arr.ring_k)
	if index < k {
		scan_push(h, &h.ring, scan_ring_mark(h, s))
		return s, h.b.err == nil
	}
	// Element `index - k` passes out of the ring, so no negative index or from-end slice takes it.
	rem := index % k
	slot := f.u.arr.ring + u32(rem)
	next := h.ring.data[f.u.arr.ring + u32(0 if rem + 1 == k else rem + 1)]
	hi := int(h.answers.len) if k == 1 else int(next.answers)
	scan_kill_negatives(h, f, int(h.ring.data[slot].answers), hi, max(u64))
	if .Drops in f.flags {
		s = scan_drop(h, s, f, h.ring.data[slot], builder_cursor(&h.b, s) if k == 1 else next.node)
	}
	h.ring.data[slot] = scan_ring_mark(h, s)
	return s, true
}

@(private = "file", require_results)
scan_ring_mark :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs) -> Scan_Ring {
	return {
		answers = h.answers.len,
		node    = builder_cursor(&h.b, s),
		kept    = h.kept.len,
		missing = h.missing.len,
		counts  = u32(len(h.b.counts)),
		facts   = u32(len(h.b.doc.facts)),
	}
}

// Whether the node `at` names stays when nodes `[lo, hi)` are dropped. Moves it down past the dropped nodes.
@(private = "file", require_results)
scan_node_moved :: #force_inline proc "contextless" (at: ^tape.Node_Index, lo, hi: tape.Node_Index) -> bool {
	if at^ == tape.NO_NODE || at^ < lo {
		return true
	}
	if at^ < hi {
		return false
	}
	at^ -= hi - lo
	return true
}

// Drops the element of the array `f` whose nodes run from `from.node` to `hi`, and what the scan holds of them, from
// the list lengths `from` records. The nodes past them move down, with every entry that names one, and so do the ring
// entries of the array's later elements.
// `#no_bounds_check` invariants: `from.node <= hi <= builder_cursor(&h.b, s)` and every list length recorded in `from`
// is `<=` the current list length.
@(private = "file", cold, require_results)
scan_drop :: #force_no_inline proc "contextless" (h: ^Scanner, s: hook.Regs, f: ^Scan_Frame, from: Scan_Ring, hi: tape.Node_Index, dropped: u64 = 1) -> hook.Regs #no_bounds_check {
	s := s
	lo := from.node
	gone := hi - lo
	// An element no step picked was not stored.
	if gone == 0 {
		return s
	}
	end := builder_cursor(&h.b, s)
	copy(h.b.doc.nodes[lo:], h.b.doc.nodes[hi:end])
	s.a -= u64(gone) * size_of(tape.Node)
	s.b -= dropped
	for &a in h.answers.data[from.answers:h.answers.len] {
		if a.pos >= 2 * u64(hi) {
			a.pos -= 2 * u64(gone)
		} else if a.pos >= 2 * u64(lo) && !a.dead {
			a.dead = true
			if h.made != nil && h.demand.paths[a.path].limit > 0 {
				h.made[a.path] -= 1
			}
		}
		if a.node >= hi {
			a.node -= gone
		}
	}
	compact_nodes :: #force_inline proc "contextless" (items: []$T, lo, hi: tape.Node_Index) -> int #no_bounds_check {
		w := 0
		for item in items {
			item := item
			if scan_node_moved(&item.node, lo, hi) {
				items[w] = item
				w += 1
			}
		}
		return w
	}
	kept := int(from.kept) + compact_nodes(h.kept.data[from.kept:h.kept.len], lo, hi)
	missing := int(from.missing) + compact_nodes(h.missing.data[from.missing:h.missing.len], lo, hi)
	counts := int(from.counts) + compact_nodes(h.b.counts[from.counts:], lo, hi)
	gone_kept, gone_missing, gone_counts := h.kept.len - u32(kept), h.missing.len - u32(missing), u32(len(h.b.counts) - counts)
	h.kept.len = u32(kept)
	h.missing.len = u32(missing)
	(^runtime.Raw_Dynamic_Array)(&h.b.counts).len = counts
	// Leading facts before any element arrive before `scan_ring_mark` records `from.facts`; rewind over them, stopping
	// at `NO_NODE` (which is `max(u32)` and would otherwise scan past earlier unwaited facts).
	facts_from := int(from.facts)
	for facts_from > 0 && h.b.doc.facts[facts_from - 1].node != tape.NO_NODE && h.b.doc.facts[facts_from - 1].node >= lo {
		facts_from -= 1
	}
	facts := facts_from + compact_nodes(h.b.doc.facts[facts_from:], lo, hi)
	gone_facts := u32(len(h.b.doc.facts) - facts)
	h.b.doc.facts = h.b.doc.facts[:facts]
	if facts == 0 {
		h.b.doc.present = {}
	}
	if !scan_node_moved(&h.b.closed, lo, hi) {
		h.b.closed = tape.NO_NODE
	}
	if !scan_node_moved(&h.passed, lo, hi) {
		h.passed = tape.NO_NODE
	}
	if !scan_node_moved(&h.wait_at, lo, hi) {
		h.wait_at = tape.NO_NODE
	} else if h.wait_at != tape.NO_NODE && h.wait_from >= facts_from {
		h.wait_from -= min(int(gone_facts), h.wait_from - facts_from)
	}
	for &r in h.ring.data[f.u.arr.ring:h.ring.len] {
		if r.node >= hi {
			r.node -= gone
			r.kept -= gone_kept
			r.missing -= gone_missing
			r.counts -= gone_counts
			// Clamp defensively: `facts_from` rewound past `from.facts` over leading element facts.
			r.facts -= min(r.facts, gone_facts)
		}
	}
	scan_shed(h, int(from.answers))
	return s
}

// Removes the answers taken back from the list from `from` on, so an array whose elements go as its ring passes them
// holds only the answers of the elements its ring keeps. A ring entry or mark past a removed answer stops counting it.
// Runs in O(len(answers) - from + len(ring) + len(marks)), or linear fallback per entry when `h.scratch` cannot
// allocate the prefix table past `len(prefix_buf)`.
// `#no_bounds_check` invariants: `0 <= from <= int(h.answers.len)`; `dead_before` is called only with `at > first_dead`,
// so `0 < at - first_dead < len(prefix)` whenever `at <= last_dead`.
@(private = "file")
scan_shed :: proc "contextless" (h: ^Scanner, from: int) #no_bounds_check {
	answers := list_slice(h.answers)
	first_dead, last_dead := len(answers), -1
	total_dead := u32(0)
	for i in from ..< len(answers) {
		if answers[i].dead {
			if first_dead == len(answers) {
				first_dead = i
			}
			last_dead = i
			total_dead += 1
		}
	}
	if total_dead == 0 {
		return
	}
	contiguous := total_dead == u32(last_dead - first_dead + 1)
	prefix_buf: [512]u32 = ---
	prefix: []u32
	prefix_alloc := false
	if !contiguous {
		span := last_dead - first_dead + 1
		if span <= len(prefix_buf) {
			prefix = prefix_buf[:span]
		} else if h.scratch.procedure != nil && span <= max(int) / size_of(u32) &&
			(h.b.budget == nil || u64(span) * size_of(u32) <= hook.memory_budget_left(h.b.budget)) {
			context = h.b.ctx
			if raw, err := runtime.mem_alloc_non_zeroed(span * size_of(u32), align_of(u32), h.scratch); hook.took(err, raw_data(raw), span) == nil {
				prefix = ([^]u32)(raw_data(raw))[:span]
				prefix_alloc = true
			}
		}
		if len(prefix) > 0 {
			acc := u32(0)
			for i in 0 ..< span {
				prefix[i] = acc
				acc += u32(answers[first_dead + i].dead)
			}
		}
	}
	defer if prefix_alloc {
		context = h.b.ctx
		runtime.mem_free_with_size(raw_data(prefix), len(prefix) * size_of(u32), h.scratch)
	}
	dead_before :: #force_inline proc "contextless" (answers: []Scan_Answer, first_dead, last_dead: int, total_dead: u32, contiguous: bool, prefix: []u32, at: int) -> u32 #no_bounds_check {
		if at > last_dead {
			return total_dead
		}
		if contiguous {
			return u32(at - first_dead)
		}
		if len(prefix) > 0 {
			return prefix[at - first_dead]
		}
		n := u32(0)
		for a in answers[first_dead:at] {
			n += u32(a.dead)
		}
		return n
	}
	for &r in list_slice(h.ring) {
		if int(r.answers) > first_dead {
			r.answers -= dead_before(answers, first_dead, last_dead, total_dead, contiguous, prefix, int(r.answers))
		}
	}
	for &m in h.marks {
		if at := int(u32(m)); at > first_dead {
			m -= u64(dead_before(answers, first_dead, last_dead, total_dead, contiguous, prefix, at))
		}
	}
	n := first_dead
	for a in answers[first_dead:] {
		if !a.dead {
			answers[n] = a
			n += 1
		}
	}
	h.answers.len = u32(n)
}

// Checks (or collects into `h.picks` when `collect`) demand nodes taking element `e` of array `f`.
// `#no_bounds_check` invariant: `f.live + f.n_live <= h.live.len` (and `h.picks.cap` fits edges when `collect`).
@(private = "file", require_results)
scan_ring_pick :: proc "contextless" (h: ^Scanner, f: ^Scan_Frame, e: u64, $COLLECT: bool) -> bool #no_bounds_check {
	when COLLECT {
		h.picks.len = 0
	}
	dm := h.demand
	for n in h.live.data[f.live:][:f.n_live] {
		node := dm.nodes[n]
		for edge in dm.edges[node.edges:][:node.n_edges] {
			if child_takes(edge.step, e, f.count, false, h.dups) {
				when !COLLECT {
					return true
				} else {
					scan_put(&h.picks, edge.to)
				}
			}
		}
	}
	when COLLECT {
		return h.picks.len > 0
	} else {
		return false
	}
}

// Settles, under `.Settles`, the paths through demand node `to` that a positional step at depth `d` takes no more
// elements for. A node reached through `Descend` (`.Deep`) can match again in deeper containers, so it never cuts
// early. Returns whether the scan takes more tokens.
@(private = "file", cold, require_results)
scan_cut :: #force_no_inline proc "contextless" (h: ^Scanner, to: u32, d: u64) -> bool {
	if d - 1 <= h.demand.reach && .Deep not_in h.demand.nodes[to].flags {
		scan_settle(h, to, d - 1)
		if h.pending == 0 {
			scan_settled(h)
			return false
		}
	}
	return true
}

// Takes back the answers from `lo` to `hi`, those of element `element` of the array `f`, that came through a step
// from the end that does not take it. `count` is the array's length, 0 while unknown. An element that has passed out of
// every reach from the end (`element` is `max(u64)`) is kept only by a `Slice` that starts from the start.
// `#no_bounds_check` invariant: `f.live + f.n_live <= h.live.len` and `0 <= lo <= hi <= int(h.answers.len)`.
@(private = "file")
scan_kill_negatives :: proc "contextless" (h: ^Scanner, f: ^Scan_Frame, lo, hi: int, element: u64, count: u64 = 0) #no_bounds_check {
	dm := h.demand
	for n in h.live.data[f.live:][:f.n_live] {
		node := dm.nodes[n]
		for edge in dm.edges[node.edges:][:node.n_edges] {
			#partial switch step in edge.step {
			case tape.Index:
				if at, in_array := tape.index_in(i64(step), count); step < 0 && (!in_array || element != at) {
					scan_kill(h, lo, hi, edge.to)
				}
			case tape.Slice:
				if count == 0 && step.lo < 0 || count > 0 && !slice_takes(step, element, count) {
					scan_kill(h, lo, hi, edge.to)
				}
			}
		}
	}
}

// Settles the elements the ring of the closing array at depth `d` holds, now that its count is known: reads again those
// a negative index or from-end slice of a replaying array takes, and else takes back the answers of those no step from
// the end takes, and drops their nodes when the array `.Drops`. True when a read again ended the scan's keeping.
// `#no_bounds_check` invariants: `1 <= d <= u64(h.frames.len)`, `f.u.arr.ring_k > 0`, and the ring holds
// `min(f.count, u64(ring_k))` entries starting at `f.u.arr.ring`.
@(private, cold, require_results)
scan_close_ring :: #force_no_inline proc "contextless" (h: ^Scanner, s: hook.Regs, d: u64) -> (hook.Regs, bool) #no_bounds_check {
	s := s
	f := &h.frames.data[d - 1]
	k := u64(f.u.arr.ring_k)
	start := max(f.count, k) - k
	if .Replays in f.flags {
		for e in start ..< f.count {
			s = scan_replay(h, s, f, e)
			f = &h.frames.data[d - 1]
			if .Stopped in h.flags || h.end_of == .Settled || h.b.err != nil {
				return s, true
			}
		}
		return s, false
	}
	for e in start ..< f.count {
		hi := int(h.answers.len) if e + 1 == f.count else int(h.ring.data[f.u.arr.ring + u32((e + 1) % k)].answers)
		scan_kill_negatives(h, f, int(h.ring.data[f.u.arr.ring + u32(e % k)].answers), hi, e, f.count)
	}
	if .Drops in f.flags {
		// Backwards, coalescing contiguous dropped runs so `scan_drop` shifts and sheds once per run.
		run_hi, run_stored := u64(0), u64(0)
		for e := f.count; e > start; {
			e -= 1
			dropped := !scan_ring_pick(h, f, e, false)
			if dropped {
				if run_hi == 0 {
					run_hi = e + 1
				}
				next := builder_cursor(&h.b, s) if e + 1 == f.count else h.ring.data[f.u.arr.ring + u32((e + 1) % k)].node
				run_stored += u64(next > h.ring.data[f.u.arr.ring + u32(e % k)].node)
			}
			if run_hi != 0 && (!dropped || e == start) {
				if run_stored > 0 {
					e_lo := e if dropped else e + 1
					hi := builder_cursor(&h.b, s) if run_hi == f.count else h.ring.data[f.u.arr.ring + u32(run_hi % k)].node
					s = scan_drop(h, s, f, h.ring.data[f.u.arr.ring + u32(e_lo % k)], hi, run_stored)
				}
				run_hi, run_stored = 0, 0
			}
		}
	}
	return s, false
}

// Reads element `e` of the replaying array `f` again when a negative index or from-end slice takes it, now that its
// count is known.
// `#no_bounds_check` invariants: `f.live + f.n_live <= h.live.len`, `h.picks.cap >= len(h.demand.edges) + 1`, and
// `f.u.arr.ring + u32(e % u64(f.u.arr.ring_k)) < h.tokens.len`.
@(private = "file", require_results)
scan_replay :: proc "contextless" (h: ^Scanner, s: hook.Regs, f: ^Scan_Frame, e: u64) -> hook.Regs #no_bounds_check {
	s := s
	// Its positional steps are all from the end, as it replays.
	if !scan_ring_pick(h, f, e, true) {
		return s
	}
	h.flags += {.By_Place, .Forced}
	h.forced_at = e
	t := h.tokens.data[f.u.arr.ring + u32(e % u64(f.u.arr.ring_k))]
	// `scan_ring_pick` left `h.picks.len > 0`, so `scanner_value` clears `.Forced` and `.By_Place`.
	if t.kind <= .Plain {
		s, _ = scanner_value(h, s, t, true)
		return s
	}
	h.flags += {.Replaying}
	// The first walk judged the element within depth and step limits, so `rewalk` exempts both and fails only for OOM.
	if r := h.rewalk(h, &s, t.lo); u8(r) == hook.WALK_NO_MEMORY && h.b.err == nil {
		h.b.err = .Out_Of_Memory
	}
	h.flags -= {.Replaying, .Forced, .By_Place}
	return s
}
