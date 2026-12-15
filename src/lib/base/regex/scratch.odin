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

// Stack-first scratch allocator (used by `scratch_make` and general scratch buffers): serves from `room` first and
// spills to `fallback` past it. `sa` and `room` must outlive all allocations; `.Free_All` is unsupported. Freeing a
// block inside `room` is a no-op, and until `spilled` is set nothing is held in `fallback` (so `scratch_destroy` may
// be skipped).
Spill_Arena :: struct {
	stack:    mem.Arena,
	fallback: mem.Allocator,
	spilled:  bool,
}

spill_arena_init :: #force_inline proc "contextless" (sa: ^Spill_Arena, room: []u8, fallback: mem.Allocator) {
	sa^ = {stack = {data = room}, fallback = fallback}
}

@(require_results)
spill_allocator :: #force_inline proc "contextless" (sa: ^Spill_Arena) -> mem.Allocator {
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
	inside := old != nil && uintptr(old) - base < uintptr(len(sa.stack.data))
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size < 0 || (size > 0 && (alignment <= 0 || alignment & (alignment - 1) != 0)) {
			return nil, .Invalid_Argument
		}
		if old != nil && !inside {
			if sa.fallback.procedure == nil {
				return nil, .Out_Of_Memory
			}
			got, err := sa.fallback.procedure(sa.fallback.data, mode, size, alignment, old, old_size, loc)
			if err != nil || (size > 0 && (raw_data(got) == nil || len(got) < size)) {
				return nil, .Out_Of_Memory if err == nil else err
			}
			return got, nil
		}
		if size == 0 {
			return nil, nil
		}
		if len(sa.stack.data) > 0 {
			if got, err := mem.arena_allocator_proc(&sa.stack, mode, size, alignment, old, old_size, loc); err != .Out_Of_Memory {
				return got, err
			}
		}
		if sa.fallback.procedure == nil {
			return nil, .Out_Of_Memory
		}
		got, err := mem.alloc_bytes(size, alignment, sa.fallback, loc)
		if err != nil || raw_data(got) == nil || len(got) < size {
			return nil, .Out_Of_Memory if err == nil else err
		}
		sa.spilled = true
		if old != nil && old_size > 0 {
			copy(got, mem.byte_slice(old, min(old_size, size)))
		}
		return got, nil
	case .Free:
		if inside || old == nil {
			return nil, nil
		}
		if sa.fallback.procedure == nil {
			return nil, .Out_Of_Memory
		}
		return sa.fallback.procedure(sa.fallback.data, mode, size, alignment, old, old_size, loc)
	case .Free_All, .Query_Info:
		return nil, .Mode_Not_Implemented
	case .Query_Features:
		if old != nil {
			(^mem.Allocator_Mode_Set)(old)^ = {
				.Alloc, .Alloc_Non_Zeroed, .Free, .Resize, .Resize_Non_Zeroed, .Query_Features,
			}
		}
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}
