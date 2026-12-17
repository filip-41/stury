package regex

// Reusable per-search scratch buffers (`Scratch`) and stack-first spill allocator (`Spill_Arena`).

import "core:mem"

@(private)
KEEP_BYTES :: 1 << 20 // scratch grown past this is freed after the search rather than kept

// What a `Scratch` keeps between searches.
@(private = "file")
Held :: struct {
	gate:   ^Gate,
	stack:  [dynamic]Entry,
	slots:  [dynamic]int,
	counts: [dynamic]i64,
	// a linear search's visited pairs, one bit per instruction and position, or the counting search's sets
	seen:   [dynamic]u64,
	good:   [dynamic]u64, // the pairs inside a look-around whose body is known to match from there
	log:    [dynamic]u32, // the pairs first visited on the way through the look-arounds being matched
	// under counter loops, the visited set's rows and then each loop's counts, or the counting search's layout
	rows:   [dynamic]int,
	lazy:   ^Lazy_Cache, // allocated lazily on first lazy-DFA search and freed in `scratch_destroy`
}

// The matcher's stack and slots. A caller keeps one for its next search, and two searches running at once must not
// share one. `scratch_make` makes it and `scratch_destroy` frees it; a zero `Scratch` is invalid and `search`
// asserts (`ensure`) against it.
Scratch :: struct {
	spent: u64, // the steps the last search took, as `steps` counts them
	held:  Held,
}

// A scratch that allocates from `allocator`. `err` is `.Memory` when it cannot.
@(require_results)
scratch_make :: proc(allocator: mem.Allocator) -> (scratch: Scratch, err: Error) {
	if allocator.procedure == nil {
		return {}, MEMORY_OUT
	}
	gate, allocated := new(Gate, allocator)
	if allocated != nil || gate == nil {
		return {}, MEMORY_OUT
	}
	gate.inner = allocator
	return {held = {gate = gate}}, {}
}

scratch_destroy :: proc(scratch: ^Scratch) {
	if scratch == nil || scratch.held.gate == nil {
		return
	}
	gate := scratch.held.gate
	h := &scratch.held
	delete(h.stack)
	delete(h.slots)
	delete(h.counts)
	delete(h.seen)
	delete(h.good)
	delete(h.log)
	delete(h.rows)
	if h.lazy != nil {
		lazy_cache_destroy(h.lazy)
		free(h.lazy, gate.inner)
	}
	free(gate, gate.inner)
	scratch^ = {}
}
