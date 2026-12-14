// Shared freestanding WebAssembly probe runner and byte-comparison helpers.
package wasmutil

import "base:runtime"
import "core:mem"

Check_Proc :: #type proc() -> i32
Contextless_Check_Proc :: #type proc "contextless" () -> i32

// Sized for the largest format probe (`wasm_html` uses 4 MiB heap + 1 MiB temp).
@(private = "file")
_heap_buf: [4 * 1024 * 1024]u8

@(private = "file")
_temp_buf: [1 * 1024 * 1024]u8

@(private = "file")
_heap_arena: mem.Arena

@(private = "file")
_temp_arena: mem.Arena

// Resets both freestanding linear-memory arenas initialized by `run_probe` or `run_checks`.
reset :: proc() {
	mem.arena_free_all(&_heap_arena)
	mem.arena_free_all(&_temp_arena)
}

// Initializes freestanding linear-memory arenas for `context.allocator` and `context.temp_allocator`
// and runs `body`, returning its result code. Call `reset()` between independent phases.
run_probe :: proc "contextless" (body: Check_Proc) -> i32 {
	context = runtime.default_context()
	mem.arena_init(&_heap_arena, _heap_buf[:])
	mem.arena_init(&_temp_arena, _temp_buf[:])
	context.allocator = mem.arena_allocator(&_heap_arena)
	context.temp_allocator = mem.arena_allocator(&_temp_arena)
	return body()
}

// Initializes freestanding linear-memory arenas for `context.allocator` and `context.temp_allocator`,
// runs each check in order, and resets both arenas between checks. Returns 0 on pass or the first non-zero code.
run_checks :: proc "contextless" (checks: ..Check_Proc) -> i32 {
	context = runtime.default_context()
	mem.arena_init(&_heap_arena, _heap_buf[:])
	mem.arena_init(&_temp_arena, _temp_buf[:])
	context.allocator = mem.arena_allocator(&_heap_arena)
	context.temp_allocator = mem.arena_allocator(&_temp_arena)

	for check in checks {
		if rc := check(); rc != 0 {
			return rc
		}
		reset()
	}
	return 0
}

// Runs contextless probe checks in order, returning 0 on pass or the first non-zero code.
run_contextless :: proc "contextless" (checks: ..Contextless_Check_Proc) -> i32 {
	for check in checks {
		if rc := check(); rc != 0 {
			return rc
		}
	}
	return 0
}

// Reinterprets a string as a byte slice without copying.
bytes :: proc "contextless" (s: string) -> []u8 {
	return transmute([]u8)s
}

// Writes `prefix`, a single raw byte `mid`, and `suffix` into `dst`, returning the filled slice.
bytes_with_byte :: proc "contextless" (dst: []u8, prefix: string, mid: u8, suffix: string) -> []u8 {
	n := copy(dst, prefix)
	dst[n] = mid
	n += 1
	n += copy(dst[n:], suffix)
	return dst[:n]
}

bytes_eq :: proc "contextless" (a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

bytes_eq_str :: proc "contextless" (a: []u8, b: string) -> bool {
	return bytes_eq(a, transmute([]u8)b)
}

eq :: proc {
	bytes_eq,
	bytes_eq_str,
}

bytes_contains :: proc "contextless" (hay, needle: []u8) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(needle) > len(hay) {
		return false
	}
	for i in 0 ..= len(hay) - len(needle) {
		if bytes_eq(hay[i:i + len(needle)], needle) {
			return true
		}
	}
	return false
}

bytes_contains_str :: proc "contextless" (hay: []u8, needle: string) -> bool {
	return bytes_contains(hay, transmute([]u8)needle)
}

contains :: proc {
	bytes_contains,
	bytes_contains_str,
}
