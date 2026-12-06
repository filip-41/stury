package build

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Cold negative-index / from-end `Slice` ring buffer, element replay, and streaming hold helpers for `Finder`.

// Returns the lowest offset of a span the finder holds that may still be its answer, or `max(u64)` for none. The spans
// are the answer whose `End` is to come, the element whose span a ring keeps at its `End`, the spans written to its
// rings, open containers that may still close into `.Wrong_Kind` via `finder_miss`, and, under a ring, the answer of
// the element last read, which the ring takes at the next element.
// `#no_bounds_check` invariant: `0 <= f.entered <= len(f.steps)`, and for every entered level `lv`,
// `lv.ring + lv.have <= f.answers_cap`.
@(private)
finder_holds :: proc "contextless" (f: ^Finder) -> u64 #no_bounds_check {
	lo := max(u64)
	if f.pending {
		lo = f.held.lo if f.ringing else f.answer.lo
	}
	rings := false
	for i in 0 ..< f.entered {
		lv := &f.levels[i]
		step := f.steps[i]
		if i + 1 < f.alls_end {
			#partial switch s in step {
			case tape.Name:
				if !lv.chosen {
					lo = min(lo, f.opens[i])
				}
			case tape.Index:
				if s >= 0 ? !lv.chosen : lv.count < step_reach(step) {
					lo = min(lo, f.opens[i])
				}
			}
		}
		if lv.size > 0 && !lv.cut {
			rings = true
			// In non-replaying rings (`!lv.replays`), the latest element's answer stays in `f.answer` until the next
			// element arrives, so only `lv.count - 1` slots have been written so far.
			written := lv.count if lv.replays else (lv.count - 1 if lv.count > 0 else 0)
			if lv.replays && f.ringing && i == f.entered - 1 && written > 0 {
				written -= 1
			}
			for e in f.answers[lv.ring:][:min(written, u64(lv.have))] {
				if e.outcome != .Not_Loaded && e.hi > e.lo {
					lo = min(lo, e.lo)
				}
			}
		}
	}
	if a := f.answer; rings && a.outcome != .Not_Loaded && a.hi > a.lo {
		lo = min(lo, a.lo)
	}
	return lo
}

// Replays the selected trailing element(s) of replaying array `picked` at close. Returns false when replay stops.
@(private, require_results)
finder_close_replay :: #force_inline proc "contextless" (h: ^Finder, picked: ^Find_Level) -> bool #no_bounds_check {
	#partial switch step in h.steps[h.entered - 1] {
	case tape.Index:
		from_end := step_reach(step)
		if picked.count >= from_end {
			picked.chosen = true
			e := picked.count - from_end
			if e < FIND_WALK_IN {
				// The picked element was read as it passed. The last element's answer is in hand, an earlier
				// one's is in the ring.
				if e + 1 < picked.count {
					h.answer = h.answers[picked.ring + u32(e % u64(picked.size))]
				}
			} else if !finder_replay(h, picked.slot) {
				return false
			}
		}
	case tape.Slice:
		// The first of the elements the slice takes that gives an answer is the slice's.
		k, count := u64(picked.size), picked.count
		for e in max(count, k) - k ..< count {
			if slice_takes(step, e, count) {
				if !finder_replay(h, e % k) {
					return false
				}
				if h.answer.outcome != .Not_Loaded {
					break
				}
			}
		}
	}
	return true
}

// Reads again the element of the open array whose span its ring holds at `slot`, as the one the path goes on through.
// Returns false (setting `h.refused` on OOM) when the inner walk does not finish cleanly.
@(private = "file", require_results)
finder_replay :: proc "contextless" (h: ^Finder, slot: u64) -> bool {
	lv := &h.levels[h.entered - 1]
	h.want, h.replay, h.replaying, h.answer = true, true, true, FIND_NONE
	r := h.rewalk(h, h.answers[lv.ring + u32(slot)].lo)
	h.replaying = false
	if u8(r) == hook.WALK_NO_MEMORY {
		h.refused = true
	}
	return !h.refused && u8(r) == 0
}

// Handles element `e` of level `lv`, a `Slice` with an end from the end.
@(private, require_results)
finder_slice_element :: proc "contextless" (h: ^Finder, lv: ^Find_Level, step: tape.Slice, e: u64) -> hook.Action {
	if lv.cut {
		return .Next
	}
	if e > 0 && !finder_ring_put(h, lv, h.answer) {
		return .Stop
	}
	if step.lo >= 0 && e >= u64(lv.size) {
		if a := h.answers[lv.ring + u32(lv.slot)]; a.outcome != .Not_Loaded {
			h.answer, lv.cut = a, true
			h.replacers -= 1
			return finder_settle(h)
		}
	}
	if slice_takes(step, e, 0) {
		finder_take(h, lv)
	} else {
		h.answer = FIND_NONE
	}
	return .Next
}

// Finalizes level `lv`, a `Slice` with an end from the end, once the array's full count is known at close.
@(private)
finder_slice_close :: proc "contextless" (h: ^Finder, lv: ^Find_Level, step: tape.Slice) {
	h.replacers -= 1
	k, count := u64(lv.size), lv.count
	if count > 0 {
		h.answers[lv.ring + u32(lv.slot)] = h.answer
	}
	h.answer = FIND_NONE
	for e in max(count, k) - k ..< count {
		if slice_takes(step, e, count) {
			if a := h.answers[lv.ring + u32(e % k)]; a.outcome != .Not_Loaded {
				h.answer = a
				return
			}
		}
	}
}

// Stores `entry` in `lv`'s ring and advances `lv.slot`, growing the ring if needed.
@(private, require_results)
finder_ring_put :: #force_inline proc "contextless" (h: ^Finder, lv: ^Find_Level, entry: tape.Span_Answer) -> bool {
	h.answers[lv.ring + u32(lv.slot)] = entry
	next := lv.slot + 1
	next = 0 if next == u64(lv.size) else next
	if next == u64(lv.have) {
		return finder_ring_grow(h, lv)
	}
	lv.slot = next
	return true
}

@(private = "file", cold, require_results)
finder_ring_grow :: #force_no_inline proc "contextless" (h: ^Finder, lv: ^Find_Level) -> bool {
	have := u32(min(u64(lv.size), 2 * u64(lv.have)))
	need := u64(lv.ring) + u64(have)
	if !finder_answers_reserve(h, need) {
		return false
	}
	lv.slot, lv.have, h.ring_top = u64(lv.have), have, u32(need)
	return true
}

@(private, cold, require_results)
finder_answers_reserve :: #force_no_inline proc "contextless" (h: ^Finder, entries: u64) -> bool {
	if entries <= u64(h.answers_cap) {
		return true
	}
	// An entry's index is a `u32`, and its total byte size must fit an `int` (including on `wasm32`).
	MAX_CAP :: min(u64(max(u32)), u64(max(int) / size_of(tape.Span_Answer)))
	if entries > MAX_CAP {
		h.refused = true
		return false
	}
	context = h.ctx
	new_cap := int(min(max(2 * u64(h.answers_cap), entries), MAX_CAP))
	old := raw_data(h.ring_block) if h.ring_block != nil else nil
	block, _, err := alloc_backoff(old, int(h.answers_cap), new_cap, new_cap, size_of(tape.Span_Answer), align_of(tape.Span_Answer), h.allocator)
	if err != nil {
		h.refused = true
		return false
	}
	if old == nil && h.ring_top > 0 {
		runtime.mem_copy_non_overlapping(raw_data(block), h.answers, int(h.ring_top) * size_of(tape.Span_Answer))
	}
	h.ring_block, h.answers, h.answers_cap = block, ([^]tape.Span_Answer)(raw_data(block)), u32(new_cap)
	return true
}

// Ring entries required for a negative `Index` or from-end `Slice` at `steps[at]`.
@(private, require_results)
finder_ring_size :: #force_inline proc "contextless" (steps: []tape.Step, at: int, src: []u8, bounded, rewalks: bool) -> u32 {
	reach := step_reach(steps[at])
	if _, index := steps[at].(tape.Index); index && reach == 1 && !step_replays(steps, at, rewalks) {
		return 0
	}
	return u32(min(ring_entries(reach, src, bounded), u64(max(u32))))
}
