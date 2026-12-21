package hook

import "base:intrinsics"
import "base:runtime"

// Open-container stack management for walks that begin on a stack-allocated frame and spill to `w.allocator` when
// nesting exceeds it. Walk type `W` must provide fields `stack` (level pointer), `depth`, `limit`, `room`, `owned`,
// `allocator`, `ctx`, `hooks`, and `rooms`.

// Returns how many additional open levels the hook can accept right now, capped at `room`.
held_depth :: #force_inline proc "contextless" (h: ^$H, regs: ^Regs, room: u64) -> u64 {
	when .Levels in intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 0) {
		avail := u64(max(levels_held(h), 0))
		return min(room, avail - min(avail, regs.c))
	} else {
		return room
	}
}

// Doubles the level capacity of walk `w` and its hook (capped at `w.limit`), passing registers `hs` and byte offset
// `at`. Grows the hook to hold at least `held + new_depth` levels: walks with a 1:1 level mapping pass `open - depth`,
// while walks with extra non-hook levels (such as CBOR tags) pass `open`. Moves `w.stack` to `w.allocator` only once
// `want` exceeds `w.room`. Returns 0 on success, `WALK_TOO_DEEP` at `w.limit`, or `WALK_NO_MEMORY` on OOM.
@(cold)
deepen :: #force_no_inline proc "contextless" (w: ^$W, hs: ^Regs, held: int, at: u64) -> u8 {
	if w.depth >= w.limit {
		return WALK_TOO_DEEP
	}
	want := w.limit if w.depth >= w.limit / 2 else 2 * w.depth + 1
	if want > u64(max(int) - max(held, 0)) || !levels_need(w, held + int(want), hs, at) || want > w.room && !levels_room(w, want) {
		return WALK_NO_MEMORY
	}
	w.depth = want
	return 0
}

// Grows `h` to hold at least `want` open levels at offset `at` (preserving a local `grown` register copy) and refreshes
// `rooms^` when non-nil and `.Rooms in C`. Returns false on allocation failure.
levels_ensure :: #force_inline proc "contextless" (h: ^$H, want: int, hs: ^Regs, at: u64, rooms: ^uintptr) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 0)
	when .Levels in C {
		if levels_held(h) < want {
			grown := hs^
			ok := levels_grow(h, want, &grown, at)
			hs^ = grown
			if !ok {
				return false
			}
			when .Rooms in C {
				if rooms != nil {
					rooms^ = rooms_end(h)
				}
			}
		}
	}
	return true
}

// Grows `w.hooks` to hold at least `want` open levels at offset `at` and refreshes `w.rooms` in case growing the
// level stack relocated a shared node buffer. Returns false on allocation failure.
levels_need :: #force_inline proc "contextless" (w: ^$W, want: int, hs: ^Regs, at: u64) -> bool {
	return levels_ensure(w.hooks, want, hs, at, &w.rooms)
}

// Snapshot of walk `W`'s level stack state saved across `levels_scope` / `levels_leave`.
@(private = "file")
Levels_Saved :: struct($Stack: typeid) {
	stack:              Stack,
	depth, limit, room: u64,
	owned:              bool,
}

// Re-bases `w` onto the slice of its own stack starting at `skip` for an inner walk, returning the saved outer state
// for `levels_leave`.
levels_scope :: #force_inline proc "contextless" (w: ^$W, skip: u64) -> Levels_Saved(intrinsics.type_field_type(W, "stack")) {
	saved := Levels_Saved(intrinsics.type_field_type(W, "stack")){w.stack, w.depth, w.limit, w.room, w.owned}
	w.stack, w.depth, w.limit, w.room, w.owned = w.stack[skip:], w.depth - skip, w.limit - skip, w.room - skip, false
	return saved
}

// Restores `w` to `saved` after an inner walk, freeing any heap stack grown since `levels_scope`.
levels_leave :: #force_inline proc "contextless" (w: ^$W, saved: Levels_Saved($Stack)) {
	if w.owned {
		levels_free(w)
	}
	w.stack, w.depth, w.limit, w.room, w.owned = saved.stack, saved.depth, saved.limit, saved.room, saved.owned
}

// Frees any heap-allocated level stack on `w` and resets it to the caller's inline frame between records.
levels_reset :: #force_inline proc "contextless" (w: ^$W, stack: $S, room, depth: u64) {
	if intrinsics.expect(w.owned, false) {
		levels_free(w)
		w.stack, w.room, w.depth, w.owned = stack, room, depth, false
	}
}

// Allocates or resizes `w.stack` on `w.allocator` to hold `want` levels, returning false on overflow or OOM.
@(cold)
levels_room :: #force_no_inline proc "contextless" (w: ^$W, want: u64) -> bool {
	Level :: type_of(w.stack[0])
	when size_of(Level) == 0 {
		return false
	} else {
		if w.ctx == nil || want > u64(max(int) / size_of(Level)) {
			return false
		}
		stack := rawptr(w.stack)
		if !levels_block(&stack, int(w.room) * size_of(Level), int(want) * size_of(Level), align_of(Level), int(w.depth) * size_of(Level), w.owned, w.allocator, w.ctx) {
			return false
		}
		w.stack, w.owned, w.room = ([^]Level)(stack), true, want
		return true
	}
}

// Frees `w`'s heap-allocated level stack back to `w.allocator`.
@(cold)
levels_free :: #force_no_inline proc "contextless" (w: ^$W) {
	levels_release(w.stack, int(w.room) * size_of(type_of(w.stack[0])), w.allocator, w.ctx)
}

@(private = "file")
levels_block :: proc "contextless" (stack: ^rawptr, old_bytes, new_bytes, elem_align, copy_bytes: int, owned: bool, allocator: runtime.Allocator, ctx: ^runtime.Context) -> bool {
	context = ctx^
	return grow_stack_to_bytes(stack, old_bytes, new_bytes, elem_align, copy_bytes, owned, allocator) == nil
}

@(private = "file")
levels_release :: proc "contextless" (stack: rawptr, size: int, allocator: runtime.Allocator, ctx: ^runtime.Context) {
	context = ctx^
	runtime.mem_free_with_size(stack, size, allocator)
}

// Default stack probe budget shared by format entry points.
READ_STACK :: 48 * 1024

// Stack guard page step: 16 KiB on macOS arm64, 4 KiB elsewhere.
@(private = "file")
STACK_PAGE :: 16 * 1024 when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 else 4 * 1024

// Touches stack pages top-down for `BYTES` below the stack pointer so small-stack threads hit the guard page cleanly
// instead of jumping over it. No-op on WebAssembly, whose shadow stack traps directly at its base.
@(no_sanitize_address)
probe_stack :: #force_no_inline proc "contextless" ($BYTES: uintptr) {
	#assert(BYTES % STACK_PAGE == 0)
	when ODIN_ARCH != .wasm32 && ODIN_ARCH != .wasm64p32 {
		sp := uintptr(intrinsics.stack_pointer())
		for k := uintptr(STACK_PAGE); k <= BYTES; k += STACK_PAGE {
			_ = intrinsics.volatile_load((^u8)(sp - k))
		}
	}
}

// Doubles `stack` (holding `held^` items, of which the first `inline` are caller-owned and never freed) using
// `allocator`. Uses `non_zero_mem_resize` when already heap-backed (falling back to alloc+copy+free if resize is not
// implemented), and returns `.Out_Of_Memory` on overflow, nil allocator, or short allocation, leaving `stack^` and
// `held^` unchanged on failure.
@(cold, require_results)
grow_stack :: #force_inline proc(stack: ^[^]$T, held: ^int, inline: int, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	#assert(size_of([^]T) == size_of(rawptr))
	when size_of(T) == 0 {
		return .Out_Of_Memory
	} else {
		return grow_stack_bytes((^rawptr)(stack), held, inline, size_of(T), align_of(T), allocator)
	}
}

@(private = "file", cold, require_results)
grow_stack_bytes :: #force_no_inline proc(stack: ^rawptr, held: ^int, inline, elem_size, elem_align: int, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	if elem_size <= 0 || held^ <= 0 || held^ > max(int) / (2 * elem_size) {
		return .Out_Of_Memory
	}
	old_bytes := held^ * elem_size
	new_held := 2 * held^
	err := grow_stack_to_bytes(stack, old_bytes, new_held * elem_size, elem_align, old_bytes, held^ > inline, allocator)
	if err == nil {
		held^ = new_held
	}
	return err
}

@(private = "file", cold, require_results)
grow_stack_to_bytes :: #force_inline proc(stack: ^rawptr, old_bytes, new_bytes, elem_align, copy_bytes: int, owned: bool, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	if intrinsics.expect(new_bytes <= 0 || old_bytes < 0 || copy_bytes < 0, false) {
		return .Out_Of_Memory
	}
	if owned {
		raw, err := runtime.non_zero_mem_resize(stack^, old_bytes, new_bytes, elem_align, allocator)
		if intrinsics.expect(err == nil, true) {
			if intrinsics.expect(raw_data(raw) == nil || len(raw) < new_bytes, false) {
				if raw_data(raw) != nil && raw_data(raw) != stack^ {
					runtime.mem_free_with_size(raw_data(raw), len(raw), allocator)
				}
				return .Out_Of_Memory
			}
			stack^ = raw_data(raw)
			return nil
		}
		if err != .Mode_Not_Implemented {
			return err
		}
	}
	raw, err := runtime.mem_alloc_non_zeroed(new_bytes, elem_align, allocator)
	if intrinsics.expect(err != nil, false) {
		return err
	}
	if intrinsics.expect(raw_data(raw) == nil || len(raw) < new_bytes, false) {
		if raw_data(raw) != nil {
			runtime.mem_free_with_size(raw_data(raw), len(raw), allocator)
		}
		return .Out_Of_Memory
	}
	grown := raw_data(raw)
	to_copy := min(copy_bytes, new_bytes)
	if owned {
		to_copy = min(to_copy, old_bytes)
	}
	intrinsics.mem_copy_non_overlapping(grown, stack^, to_copy)
	if owned {
		runtime.mem_free_with_size(stack^, old_bytes, allocator)
	}
	stack^ = grown
	return nil
}

// Frees a stack `grow_stack` grew past the caller's own `inline` items.
free_stack :: proc(stack: [^]$T, held, inline: int, allocator: runtime.Allocator) {
	if held > inline {
		runtime.mem_free_with_size(stack, held * size_of(T), allocator)
	}
}
