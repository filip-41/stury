package util

import "base:intrinsics"
import "base:runtime"
import "core:mem"

// Byte-counting wrapper over `mem.Dynamic_Arena` for tests comparing peak allocation bytes across arena configurations
// without invoking `core:mem/virtual` raw Linux syscalls.
Counting_Arena :: struct {
	arena: mem.Dynamic_Arena,
	used:  uint,
}

counting_arena_init :: proc(ca: ^Counting_Arena, backing := context.allocator) {
	mem.dynamic_arena_init(&ca.arena, backing, backing)
	intrinsics.atomic_store_explicit(&ca.used, 0, .Relaxed)
}

counting_arena_destroy :: proc(ca: ^Counting_Arena) {
	mem.dynamic_arena_destroy(&ca.arena)
	intrinsics.atomic_store_explicit(&ca.used, 0, .Relaxed)
}

@(require_results)
counting_arena_allocator :: proc(ca: ^Counting_Arena) -> mem.Allocator {
	return mem.Allocator{procedure = counting_arena_proc, data = ca}
}

@(private = "file")
counting_arena_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	ca := (^Counting_Arena)(allocator_data)
	data, err := mem.dynamic_arena_allocator_proc(&ca.arena, mode, size, alignment, old_memory, old_size, location)
	if err == nil {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			if size > 0 {
				intrinsics.atomic_add_explicit(&ca.used, uint(size), .Relaxed)
			}
		case .Resize, .Resize_Non_Zeroed:
			if raw_data(data) != old_memory {
				if size > 0 {
					intrinsics.atomic_add_explicit(&ca.used, uint(size), .Relaxed)
				}
			} else if size > old_size {
				intrinsics.atomic_add_explicit(&ca.used, uint(size - old_size), .Relaxed)
			}
		case .Free_All:
			intrinsics.atomic_store_explicit(&ca.used, 0, .Relaxed)
		}
	}
	return data, err
}
