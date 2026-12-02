package hook

import "base:intrinsics"
import "base:runtime"

// Stack-backed inline buffers that spill to a heap allocator when capacity is exceeded.

// Doubles `stack` (holding `held^` items, of which the first `inline` are caller-owned and never freed) using
// `allocator`. Uses `non_zero_mem_resize` when already heap-backed (falling back to alloc+copy+free if resize is not
// implemented), and returns `.Out_Of_Memory` on overflow, nil allocator, or short allocation, leaving `stack^` and
// `held^` unchanged on failure.
@(cold, require_results)
grow_stack :: #force_no_inline proc(stack: ^[^]$T, held: ^int, inline: int, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	if size_of(T) == 0 || held^ <= 0 || held^ > max(int) / (2 * size_of(T)) {
		return .Out_Of_Memory
	}
	old_bytes := held^ * size_of(T)
	new_held := 2 * held^
	new_bytes := new_held * size_of(T)
	if held^ > inline {
		raw, err := runtime.non_zero_mem_resize(stack^, old_bytes, new_bytes, align_of(T), allocator)
		if err == nil {
			if raw_data(raw) == nil || len(raw) < new_bytes {
				if raw_data(raw) != nil && raw_data(raw) != rawptr(stack^) {
					runtime.mem_free_with_size(raw_data(raw), len(raw), allocator)
				}
				return .Out_Of_Memory
			}
			stack^, held^ = ([^]T)(raw_data(raw)), new_held
			return nil
		}
		if err != .Mode_Not_Implemented {
			return err
		}
	}
	raw, err := runtime.mem_alloc_non_zeroed(new_bytes, align_of(T), allocator)
	if err != nil {
		return err
	}
	if raw_data(raw) == nil || len(raw) < new_bytes {
		if raw_data(raw) != nil {
			runtime.mem_free_with_size(raw_data(raw), len(raw), allocator)
		}
		return .Out_Of_Memory
	}
	grown := ([^]T)(raw_data(raw))
	intrinsics.mem_copy_non_overlapping(grown, stack^, old_bytes)
	free_stack(stack^, held^, inline, allocator)
	stack^, held^ = grown, new_held
	return nil
}

// Frees a stack `grow_stack` grew past the caller's own `inline` items.
free_stack :: proc(stack: [^]$T, held, inline: int, allocator: runtime.Allocator) {
	if held > inline {
		runtime.mem_free_with_size(stack, held * size_of(T), allocator)
	}
}
