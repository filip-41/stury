package build

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Cold negative-index / from-end `Slice` ring buffer and element replay helpers for `Finder`.

// Reads again the element of the open array whose span its ring holds at `slot`, as the one the path goes on through.
// Returns false (setting `h.refused` on OOM) when the inner walk does not finish cleanly.
@(private, require_results)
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
