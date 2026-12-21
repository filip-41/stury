package typed

import "base:runtime"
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

// How parallel workers allocate persistent result data from `caller`:
// - `.Serial`: unknown, tracking, stack, scratch, freestanding/wasm heap, or heap under `Budget.memory != 0`. Falls
//   back to serial without data races.
// - `.Blocks`: `.Free_All` without `.Free` (growing arenas, temp allocator). Per-worker doubling bump blocks under
//   `Block_Pool.lock`; frees on repeats are no-ops. Callers passing a tightly bounded fixed `mem.Arena` should either
//   set `opts.budget.memory` or omit `opts.runner`.
// - `.Direct`: thread-safe runtime heap (`hook.is_thread_safe_heap`) with `Budget.memory == 0`. Workers call `caller`
//   directly (exact 1 allocation per string/list as serial).
@(private)
Alloc_Class :: enum u8 {
	Serial,
	Blocks,
	Direct,
}

// Classifies `caller` under `opts` via `.Query_Features` and `hook.is_thread_safe_heap`.
@(private, require_results)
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

// Shared pool backing per-worker bump blocks in `.Blocks` mode and synchronized scratch under `Budget.memory`.
@(private)
Block_Pool :: struct {
	alloc_lock:   hook.Locked_Allocator,
	scratch_lock: hook.Locked_Allocator,
	budget:       hook.Memory_Budget,
	scratch_bud:  hook.Memory_Budget,
	backing:      runtime.Allocator,
	scratch:      runtime.Allocator,
}

@(private)
block_pool_init :: proc "contextless" (p: ^Block_Pool, caller: runtime.Allocator, opts: tape.Options, initial_held := u64(0)) {
	hook.locked_allocator_init(&p.alloc_lock, caller)
	locked_caller := hook.locked_allocator(&p.alloc_lock)
	scratch_backing := hook.scratch_backing(opts, caller)
	locked_scratch: runtime.Allocator
	if hook.same_backing(nil, scratch_backing, caller) {
		locked_scratch = locked_caller
	} else {
		hook.locked_allocator_init(&p.scratch_lock, scratch_backing)
		locked_scratch = hook.locked_allocator(&p.scratch_lock)
	}
	if opts.budget.memory != 0 {
		p.budget = {backing = locked_caller, limit = opts.budget.memory, held = initial_held, peer = &p.scratch_bud}
		p.scratch_bud = {backing = locked_scratch, limit = opts.budget.memory, peer = &p.budget}
		p.backing = hook.memory_budget(&p.budget)
		p.scratch = hook.memory_budget(&p.scratch_bud)
	} else {
		p.backing = locked_caller
		p.scratch = locked_scratch
	}
}

@(private, require_results)
block_pool_refused :: #force_inline proc "contextless" (p: ^Block_Pool) -> bool {
	return p.budget.refused || p.scratch_bud.refused
}

// Per-worker bump-block allocator for `.Blocks` mode. Frees are no-ops; refills double from `next` through `pool.backing`.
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
	data, err := runtime.mem_alloc_non_zeroed(grow, max(align, tape.CACHE_LINE), b.pool.backing)
	if err != nil || len(data) < size {
		if raw_data(data) != nil {
			runtime.mem_free_with_size(raw_data(data), len(data), b.pool.backing)
		}
		return nil, err if err != nil else .Out_Of_Memory
	}
	b.next = min(max(b.next * 2, BLOCK_INIT), BLOCK_MAX)
	b.chunk, b.last, b.used = data, 0, size
	// Invariant: `tape.bump_take` guarantees `size > 0`, and `len(data) >= size` is checked above.
	#no_bounds_check return b.chunk[:size], nil
}
