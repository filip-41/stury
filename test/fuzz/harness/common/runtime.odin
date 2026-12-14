package fuzz_common

import "base:runtime"
import "core:c"
import "core:c/libc"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:sync"
import "stury:lib/core/tape"

REVALIDATE_BUDGET :: tape.Budget{
	depth     = 256,
	nodes     = 131072,
	memory    = 32 * 1024 * 1024,
	steps     = 500_000,
	expansion = 1024 * 1024,
}

@(private = "file")
Alloc_Info :: struct {
	size: int,
	loc:  runtime.Source_Code_Location,
}

// Per-iteration leak-tracking, memory-capping allocator for Odin fuzz harnesses.
// Catches memory leaks, bad/double frees, and unbounded allocations on every platform
// (including macOS where LeakSanitizer is unavailable). Single-threaded targets run
// lock-free (`MT = false`); multi-threaded targets (`parallel`) set `thread_safe = true`.
@(private = "file")
Fuzz_Allocator :: struct {
	mu:            sync.Mutex,
	backing:       runtime.Allocator,
	entries:       ^map[rawptr]Alloc_Info,
	current_bytes: int,
	max_bytes:     int,
}

// Reused per-thread map to avoid a heap alloc+free on every fuzz iteration.
@(private = "file", thread_local)
tl_alloc_entries: map[rawptr]Alloc_Info

@(private = "file", thread_local)
tl_alloc_entries_init: bool

@(private = "file")
stderr_print :: proc(s: string) {
	if len(s) > 0 {
		libc.fwrite(raw_data(s), 1, len(s), libc.stderr)
		libc.fflush(libc.stderr)
	}
}

@(private = "file")
report_and_trap :: proc(fmt_str: string, args: ..any) -> ! {
	context.allocator = runtime.heap_allocator()
	context.temp_allocator = runtime.heap_allocator()
	buf: [2048]u8
	msg := fmt.bprintf(buf[:], fmt_str, ..args)
	stderr_print("FUZZ INVARIANT VIOLATION: ")
	stderr_print(msg)
	stderr_print("\n")
	runtime.trap()
}

@(private = "file")
would_exceed_cap :: #force_inline proc(fa: ^Fuzz_Allocator, delta: int) -> bool {
	return fa.max_bytes > 0 && delta > 0 && (fa.current_bytes > fa.max_bytes || delta > fa.max_bytes - fa.current_bytes)
}

@(private = "file")
fuzz_allocator_proc_impl :: proc(
	$MT: bool,
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location: runtime.Source_Code_Location,
) -> (data: []byte, err: runtime.Allocator_Error) {
	fa := (^Fuzz_Allocator)(allocator_data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size < 0 {
			return nil, .Invalid_Argument
		}
		when MT { sync.mutex_lock(&fa.mu) }
		if would_exceed_cap(fa, size) {
			when MT { sync.mutex_unlock(&fa.mu) }
			return nil, .Out_Of_Memory
		}
		// Reserve `size` before releasing the lock to prevent a TOCTOU cap overshoot in MT mode.
		fa.current_bytes += size
		when MT { sync.mutex_unlock(&fa.mu) }

		data, err = fa.backing.procedure(fa.backing.data, mode, size, alignment, old_memory, old_size, location)
		when MT { sync.mutex_lock(&fa.mu) }
		if err == nil && raw_data(data) != nil {
			fa.entries[raw_data(data)] = Alloc_Info{size = size, loc = location}
		} else {
			fa.current_bytes -= size
		}
		when MT { sync.mutex_unlock(&fa.mu) }
		return data, err

	case .Free:
		if old_memory == nil {
			return nil, nil
		}
		when MT { sync.mutex_lock(&fa.mu) }
		prev, ok := fa.entries[old_memory]
		if !ok {
			when MT { sync.mutex_unlock(&fa.mu) }
			report_and_trap("bad/double free at %p (from %v)", old_memory, location)
		}
		delete_key(fa.entries, old_memory)
		fa.current_bytes -= prev.size
		when MT { sync.mutex_unlock(&fa.mu) }
		return fa.backing.procedure(fa.backing.data, mode, size, alignment, old_memory, old_size, location)

	case .Resize, .Resize_Non_Zeroed:
		if size < 0 {
			return nil, .Invalid_Argument
		}
		when MT { sync.mutex_lock(&fa.mu) }
		prev_size := 0
		if old_memory != nil {
			prev, ok := fa.entries[old_memory]
			if !ok {
				when MT { sync.mutex_unlock(&fa.mu) }
				report_and_trap("resize of untracked pointer %p (from %v)", old_memory, location)
			}
			prev_size = prev.size
		}
		if would_exceed_cap(fa, size - prev_size) {
			when MT { sync.mutex_unlock(&fa.mu) }
			return nil, .Out_Of_Memory
		}
		// Hold `fa.mu` across backing resize in MT mode so `old_memory` cannot be reused before removal.
		data, err = fa.backing.procedure(fa.backing.data, mode, size, alignment, old_memory, old_size, location)
		if err == nil {
			if old_memory != nil {
				delete_key(fa.entries, old_memory)
				fa.current_bytes -= prev_size
			}
			if raw_data(data) != nil {
				fa.entries[raw_data(data)] = Alloc_Info{size = size, loc = location}
				fa.current_bytes += size
			}
		}
		when MT { sync.mutex_unlock(&fa.mu) }
		return data, err

	case .Free_All:
		return nil, .Mode_Not_Implemented

	case .Query_Features:
		set := (^runtime.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Resize, .Resize_Non_Zeroed, .Query_Features}
		}
		return nil, nil

	case .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, .Mode_Not_Implemented
}

@(private = "file")
fuzz_allocator_proc_st :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	return fuzz_allocator_proc_impl(false, allocator_data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
fuzz_allocator_proc_mt :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	return fuzz_allocator_proc_impl(true, allocator_data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
poison_temp_allocator_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	_ = allocator_data
	_ = size
	_ = alignment
	_ = old_size
	if mode == .Query_Features {
		set := (^runtime.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {}
		}
		return nil, nil
	}
	report_and_trap("library used context.temp_allocator (mode=%v at %v)", mode, location)
}

fuzz_abort :: proc(fmt_str: string, args: ..any) -> ! {
	report_and_trap(fmt_str, ..args)
}

fuzz_dispatch :: proc "contextless" (
	ptr: [^]u8,
	n: c.size_t,
	label: string,
	body: proc(cur: ^Cursor, alloc: runtime.Allocator),
	max_bytes := 64 * 1024 * 1024,
	allow_temp := false,
	thread_safe := false,
) {
	context = runtime.default_context()
	if n > 0 && (ptr == nil || n > c.size_t(1 << 24)) {
		return
	}
	cur := Cursor{data = ptr[:int(n)] if n > 0 else nil}

	backing := runtime.heap_allocator()
	if !tl_alloc_entries_init {
		tl_alloc_entries = make(map[rawptr]Alloc_Info, 64, backing)
		tl_alloc_entries_init = true
	} else if cap(tl_alloc_entries) > 4096 {
		delete(tl_alloc_entries)
		tl_alloc_entries = make(map[rawptr]Alloc_Info, 64, backing)
	}

	fa := Fuzz_Allocator{
		backing   = backing,
		entries   = &tl_alloc_entries,
		max_bytes = max_bytes,
	}
	alloc := runtime.Allocator{
		procedure = fuzz_allocator_proc_mt if thread_safe else fuzz_allocator_proc_st,
		data      = &fa,
	}

	temp_arena: mem.Dynamic_Arena
	temp: runtime.Allocator
	if allow_temp {
		mem.dynamic_arena_init(&temp_arena, alloc, alloc, block_size = 4096, out_band_size = 1024)
		temp = mem.dynamic_arena_allocator(&temp_arena)
	} else {
		temp = runtime.Allocator{procedure = poison_temp_allocator_proc}
	}
	context.allocator = alloc
	context.temp_allocator = temp

	defer {
		if allow_temp {
			mem.dynamic_arena_destroy(&temp_arena)
		}
		leaked_count := len(fa.entries)
		leaked_bytes := fa.current_bytes
		if leaked_count != 0 || leaked_bytes != 0 {
			context.allocator = backing
			context.temp_allocator = backing
			buf: [1024]u8
			stderr_print(fmt.bprintf(buf[:], "FUZZ MEMORY LEAK (%s): leaked=%d allocs (%d bytes)\n", label, leaked_count, leaked_bytes))
			shown := 0
			for p, info in fa.entries^ {
				stderr_print(fmt.bprintf(buf[:], "  leak %p: %d bytes at %v\n", p, info.size, info.loc))
				shown += 1
				if shown >= 8 {
					break
				}
			}
			clear(fa.entries)
			runtime.trap()
		}
	}

	body(&cur, alloc)
}

Cursor :: struct {
	data: []u8,
	pos:  int,
}

cursor_remaining :: proc(cur: ^Cursor) -> int {
	return len(cur.data) - cur.pos
}

cursor_u8 :: proc(cur: ^Cursor) -> (v: u8, ok: bool) {
	if cur.pos >= len(cur.data) {
		return 0, false
	}
	v = cur.data[cur.pos]
	cur.pos += 1
	return v, true
}

cursor_u16 :: proc(cur: ^Cursor) -> (v: u16, ok: bool) {
	if cur.pos + 2 > len(cur.data) {
		return 0, false
	}
	v = u16(cur.data[cur.pos]) | (u16(cur.data[cur.pos + 1]) << 8)
	cur.pos += 2
	return v, true
}

cursor_rest :: proc(cur: ^Cursor) -> []u8 {
	out := cur.data[cur.pos:]
	cur.pos = len(cur.data)
	return out
}

// Binary-safe split using a 2-byte little-endian length prefix (clamped to remaining bytes).
// Avoids NUL-byte truncation for binary payloads (Zstd formatted dicts, CBOR, MsgPack).
cursor_split_len :: proc(cur: ^Cursor) -> (lhs: []u8, rhs: []u8) {
	n_u16, ok := cursor_u16(cur)
	rem := cursor_rest(cur)
	if !ok {
		mid := len(rem) / 2
		return rem[:mid], rem[mid:]
	}
	n := min(int(n_u16), len(rem))
	return rem[:n], rem[n:]
}

cursor_split_nul :: proc(cur: ^Cursor) -> (lhs: []u8, rhs: []u8) {
	rem := cursor_rest(cur)
	for b, i in rem {
		if b == 0 {
			return rem[:i], rem[i + 1:]
		}
	}
	mid := len(rem) / 2
	return rem[:mid], rem[mid:]
}

// Splits remaining bytes into three parts on the first two NUL bytes (or thirds).
cursor_split_3 :: proc(cur: ^Cursor) -> (a, b, c_part: []u8) {
	rem := cursor_rest(cur)
	n1 := -1
	n2 := -1
	for by, i in rem {
		if by == 0 {
			if n1 < 0 {
				n1 = i
			} else {
				n2 = i
				break
			}
		}
	}
	if n1 >= 0 && n2 > n1 {
		return rem[:n1], rem[n1 + 1:n2], rem[n2 + 1:]
	}
	if n1 >= 0 {
		rest := rem[n1 + 1:]
		mid := len(rest) / 2
		return rem[:n1], rest[:mid], rest[mid:]
	}
	t := len(rem) / 3
	return rem[:t], rem[t:2 * t], rem[2 * t:]
}

// Cycles all 6 duplicate-key policies (.Default, .Last, .First, .All, .Refuse, .Group).
cycle_dups :: proc(v: u8) -> tape.Duplicates {
	dups := [6]tape.Duplicates{.Default, .Last, .First, .All, .Refuse, .Group}
	return dups[v % 6]
}

fuzz_budget :: proc(flags: u8, query_mode := false) -> tape.Budget {
	if (flags & 0xF0) == 0xF0 {
		return tape.Budget{
			depth     = 1 + u32(flags & 0x07),
			nodes     = 4 + u32(flags & 0x0F) * 4,
			memory    = 4096 + u64(flags & 0x0F) * 2048,
			steps     = 64 + u64(flags & 0x0F) * 32,
			expansion = 128 + u64(flags & 0x0F) * 64,
		}
	}
	if query_mode {
		return tape.Budget{
			depth     = 128,
			nodes     = 32768,
			memory    = 16 * 1024 * 1024,
			steps     = 50_000,
			expansion = 256 * 1024,
		}
	}
	return tape.Budget{
		depth     = 128,
		nodes     = 65536,
		memory    = 32 * 1024 * 1024,
		steps     = 200_000,
		expansion = 512 * 1024,
	}
}

is_syntax_err :: proc(err: tape.Error) -> bool {
	if err == nil {
		return false
	}
	_, ok := err.(tape.Fault)
	return ok
}

is_bad_option :: proc(err: tape.Error) -> bool {
	if err == nil {
		return false
	}
	_, ok := err.(tape.Bad_Option)
	return ok
}

syntax_mismatch :: proc(a, b: tape.Error) -> bool {
	return (a == nil && is_syntax_err(b)) || (is_syntax_err(a) && b == nil)
}

@(private = "file")
null_stream_proc :: proc(
	stream_data: rawptr,
	mode: io.Stream_Mode,
	p: []byte,
	offset: i64,
	whence: io.Seek_From,
) -> (n: i64, err: io.Error) {
	_, _, _ = stream_data, offset, whence
	#partial switch mode {
	case .Write:
		return i64(len(p)), .None
	case .Flush:
		return 0, .None
	case .Query:
		return io.query_utility({.Write, .Flush})
	}
	return 0, .Empty
}

null_writer :: proc() -> io.Writer {
	return io.Writer{procedure = null_stream_proc}
}
