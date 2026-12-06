package typed

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Parallel typed unmarshal allocator classification and synchronized block/scratch pools.

// Initial, doubling-floor, and cap sizes for per-worker bump blocks in `.Blocks` mode.
@(private)
BLOCK_MIN :: 4 << 10
@(private)
BLOCK_INIT :: 64 << 10
@(private = "file")
BLOCK_MAX :: 4 << 20

@(private = "file")
SINGLE_THREADED_WASM :: (ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32) && !intrinsics.has_target_feature("atomics")

// How parallel workers allocate persistent result data from `caller`:
// - `.Serial`: unknown, tracking, stack, scratch, freestanding/wasm heap, or heap under `Budget.memory != 0` — falls
//   back to serial with zero data races.
// - `.Blocks`: `.Free_All` without `.Free` (growing arenas, temp allocator) — per-worker doubling bump blocks under
//   `Block_Pool.lock`; frees on repeats are no-ops. Callers passing a tightly bounded fixed `mem.Arena` should either
//   set `opts.budget.memory` or omit `opts.runner`.
// - `.Direct`: thread-safe runtime heap (`hook.is_thread_safe_heap`) with `Budget.memory == 0` — workers call `caller`
//   directly (exact 1 allocation per string/list as serial).
Alloc_Class :: enum u8 {
	Serial,
	Blocks,
	Direct,
}

// Classifies `caller` under `opts` via `.Query_Features` and `hook.is_thread_safe_heap`.
@(require_results)
parallel_alloc_class :: proc(caller: runtime.Allocator, opts: tape.Options) -> Alloc_Class {
	if caller.procedure == nil {
		return .Serial
	}
	features: runtime.Allocator_Mode_Set
	_, err := caller.procedure(caller.data, .Query_Features, 0, 0, &features, 0)
	if err == nil && .Free_All in features && .Free not_in features {
		// Under a tight memory budget smaller than two init blocks, stay serial so speculative worker blocks cannot
		// prematurely exhaust the budget before a serial retry.
		if opts.budget.memory != 0 && opts.budget.memory < BLOCK_INIT * 2 {
			return .Serial
		}
		return .Blocks
	}
	if hook.is_thread_safe_heap(caller) && opts.budget.memory == 0 {
		return .Direct
	}
	return .Serial
}

// Shared pool backing per-worker bump blocks in `.Blocks` mode, and shared lock for `opts.scratch` / `Budget.memory`.
@(private)
Block_Pool :: struct {
	lock:    sync.Mutex,
	backing: runtime.Allocator,
	limit:   u64,
	held:    u64,
	refused: bool,
}

@(private)
pool_alloc_locked :: proc(pool: ^Block_Pool, size, align: int) -> ([]u8, runtime.Allocator_Error) {
	if size <= 0 || pool.backing.procedure == nil {
		return nil, .Out_Of_Memory if size > 0 else nil
	}
	when !SINGLE_THREADED_WASM {
		sync.mutex_guard(&pool.lock)
	}
	size_u := u64(size)
	if pool.limit != 0 && size_u > pool.limit - min(pool.held, pool.limit) {
		pool.refused = true
		return nil, .Out_Of_Memory
	}
	data, err := runtime.mem_alloc_non_zeroed(size, align, pool.backing)
	if err != nil {
		return nil, err
	}
	pool.held += size_u
	return data, nil
}

// Per-worker bump-block allocator for `.Blocks` mode. Frees are no-ops; refills double from `next` under `pool.lock`.
@(private)
Worker_Block :: struct {
	using bump: tape.Bump_Block,
	pool:       ^Block_Pool,
	next:       int,
}

@(private)
worker_block_allocator :: proc "contextless" (b: ^Worker_Block) -> runtime.Allocator {
	return tape.bump_allocator(b, worker_block_grow)
}

@(private = "file", cold)
worker_block_grow :: proc(b: ^Worker_Block, size, align: int) -> ([]u8, runtime.Allocator_Error) {
	grow := max(b.next, size)
	data, err := pool_alloc_locked(b.pool, grow, max(align, 64))
	if err != nil || len(data) < size {
		return nil, err if err != nil else .Out_Of_Memory
	}
	b.next = min(max(b.next * 2, BLOCK_INIT), BLOCK_MAX)
	b.chunk, b.last, b.used = data, 0, size
	// Invariant: `tape.bump_take` guarantees `size > 0`, and `len(data) >= size` is checked above.
	#no_bounds_check return b.chunk[:size], nil
}

// Mutex-guarded scratch allocator sharing `pool.lock` (also counting against `pool.limit` when `pool.limit != 0`).
@(private)
Locked_Scratch :: struct {
	backing: runtime.Allocator,
	pool:    ^Block_Pool,
}

@(private)
locked_scratch_allocator :: proc "contextless" (s: ^Locked_Scratch) -> runtime.Allocator {
	return {locked_scratch_proc, s}
}

@(private = "file")
locked_scratch_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
	s := (^Locked_Scratch)(data)
	if s.backing.procedure == nil {
		return nil, .Out_Of_Memory if size > 0 else nil
	}
	when !SINGLE_THREADED_WASM {
		sync.mutex_guard(&s.pool.lock)
	}
	size_u := u64(max(size, 0))
	old_u := u64(max(old_size, 0))
	if s.pool.limit != 0 {
		grows: u64
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			grows = size_u
		case .Resize, .Resize_Non_Zeroed:
			if size_u > old_u {
				grows = size_u - old_u
			}
		}
		if grows > 0 && grows > s.pool.limit - min(s.pool.held, s.pool.limit) {
			s.pool.refused = true
			return nil, .Out_Of_Memory
		}
	}
	block, err := s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {
		return block, err
	}
	if s.pool.limit != 0 {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			s.pool.held += size_u
		case .Resize, .Resize_Non_Zeroed:
			s.pool.held = s.pool.held - min(s.pool.held, old_u) + size_u
		case .Free:
			s.pool.held -= min(s.pool.held, old_u)
		case .Free_All:
			s.pool.held = 0
		}
	}
	return block, nil
}
