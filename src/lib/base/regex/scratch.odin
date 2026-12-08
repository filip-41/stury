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
	counts: [dynamic]int,
	// a linear search's visited pairs, one bit per instruction and position, or the counting search's sets
	seen:   [dynamic]u64,
	good:   [dynamic]u64, // the pairs inside a look-ahead whose body is known to match from there
	log:    [dynamic]u32, // the pairs first visited on the way through the look-aheads being matched
	// under counter loops, the visited set's rows and then each loop's counts, or the counting search's layout
	rows:   [dynamic]int,
}

// The matcher's stack and slots. A caller keeps one for its next search, and two searches running at once must not
// share one. `scratch_make` makes it and `scratch_destroy` frees it, and a zero `Scratch` is no scratch: `search`
// refuses it.
Scratch :: struct {
	spent: u64, // the steps the last search took, as `steps` counts them
	held:  Held,
}

// A scratch that allocates from `allocator`. `err` is `.Memory` when it cannot.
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
	gate := scratch.held.gate
	if gate == nil {
		return
	}
	context.allocator = gate_allocator(gate)
	h := &scratch.held
	delete(h.stack)
	delete(h.slots)
	delete(h.counts)
	delete(h.seen)
	delete(h.good)
	delete(h.log)
	delete(h.rows)
	free(gate, gate.inner)
	scratch^ = {}
}

// An allocator for `scratch_make` that takes `room`, often the caller's stack, first and `fallback` past it.
// `spill_arena_init` sets it up and `spill_allocator` hands it out. Freeing a block inside `room` does nothing, and
// until `spilled` is set nothing outside it is held, so the scratch needs no `scratch_destroy`.
Spill_Arena :: struct {
	stack:    mem.Arena,
	fallback: mem.Allocator,
	spilled:  bool,
}

spill_arena_init :: #force_inline proc "contextless" (sa: ^Spill_Arena, room: []u8, fallback: mem.Allocator) {
	sa^ = {stack = {data = room}, fallback = fallback}
}

spill_allocator :: proc(sa: ^Spill_Arena) -> mem.Allocator {
	return {spill_proc, sa}
}

@(private = "file")
spill_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	sa := (^Spill_Arena)(data)
	base := uintptr(raw_data(sa.stack.data))
	inside := old != nil && uintptr(old) >= base && uintptr(old) < base + uintptr(len(sa.stack.data))
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if old != nil && !inside {
			break
		}
		if got, err := mem.arena_allocator_proc(&sa.stack, mode, size, alignment, old, old_size, loc); err != .Out_Of_Memory {
			return got, err
		}
		if sa.fallback.procedure == nil {
			return nil, .Out_Of_Memory
		}
		sa.spilled = true
		got, err := mem.alloc_bytes(size, alignment, sa.fallback, loc)
		if err != nil || (size > 0 && got == nil) {
			return nil, .Out_Of_Memory if err == nil else err
		}
		if old != nil {
			copy(got, mem.byte_slice(old, min(old_size, size)))
		}
		return got, nil
	case .Free:
		if inside || old == nil {
			return nil, nil
		}
	case .Free_All:
		return nil, .Mode_Not_Implemented
	}
	if sa.fallback.procedure == nil {
		return nil, .Mode_Not_Implemented if mode == .Query_Info || mode == .Query_Features else .Out_Of_Memory
	}
	return sa.fallback.procedure(sa.fallback.data, mode, size, alignment, old, old_size, loc)
}
