package hook

import "core:mem"

// Stack-first scratch allocator: serves from `room` first and spills to `fallback` past it.
// `sa` and `room` must outlive all allocations; `.Free_All` is unsupported. Freeing a block inside `room` is a no-op,
// and until `spilled` is set nothing is held in `fallback` (so caller cleanup on the fallback may be skipped).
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
