package hook

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "stury:lib/core/tape"

@(private = "file")
SINGLE_THREADED_WASM :: (ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32) && !intrinsics.has_target_feature("atomics")

// Returns `err`, or `.Out_Of_Memory` when `n < 0`, or when `p` is nil for a non-empty request `n > 0` (such as from
// a zero `runtime.Allocator{}` or a `Memory_Budget` with nil backing).
@(require_results)
took :: #force_inline proc "contextless" (err: runtime.Allocator_Error, p: rawptr, n: int) -> runtime.Allocator_Error {
	if err != nil {
		return err
	}
	if n < 0 || (n > 0 && p == nil) {
		return .Out_Of_Memory
	}
	return nil
}

// Whether `a` is the runtime's thread-safe heap allocator (always false on freestanding/Wasm).
@(require_results)
is_thread_safe_heap :: proc "contextless" (a: runtime.Allocator) -> bool {
	when ODIN_OS == .Freestanding || ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32 {
		return false
	} else {
		if a.procedure == runtime.heap_allocator_proc {
			return true
		}
		when !ODIN_DEFAULT_TO_NIL_ALLOCATOR && !ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
			if a.procedure == runtime.default_allocator_proc {
				return true
			}
		}
		return false
	}
}

// Whether `a` supports freeing individual blocks so sibling allocations do not pin a growing buffer.
@(require_results)
allocator_has_free :: proc(a: runtime.Allocator) -> bool {
	when !ODIN_DEFAULT_TO_NIL_ALLOCATOR && !ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
		if a.procedure == runtime.default_allocator_proc {
			return true
		}
	}
	if a.procedure == nil {
		return false
	}
	set: runtime.Allocator_Mode_Set
	_, err := a.procedure(a.data, .Query_Features, 0, 0, &set, 0)
	return err == nil && .Free in set
}

// Whether `a` and `c` are identical or the direct symmetric `Memory_Budget` pair `(budget, budget.peer)`
// over the same backing (for `doc.counts` ownership transfer; does not unwrap arbitrary wrapper chains).
@(require_results)
same_backing :: proc "contextless" (budget: ^Memory_Budget, a, c: runtime.Allocator) -> bool {
	if a == c {
		return true
	}
	if budget != nil && budget.peer != nil && budget.peer.peer == budget {
		main := memory_budget(budget)
		peer := memory_budget(budget.peer)
		if a == main && c == peer || a == peer && c == main {
			return budget.backing == budget.peer.backing
		}
	}
	return false
}

// Mutex-guarded wrapper around a caller allocator for parallel workers; skips locking on nil, already-locked, or
// thread-safe heap allocators, and compiles out locking on single-threaded Wasm. `l` must stay pinned at its address
// while any returned allocator is live; callers sharing one backing (or peered `Memory_Budget`s) across roles must
// share a single `Locked_Allocator`.
Locked_Allocator :: struct {
	backing:  runtime.Allocator,
	lock:     sync.Mutex,
	use_lock: bool,
}

// Initializes `l` over `backing`, enabling mutex guarding only when `backing` is non-nil and not already thread-safe.
locked_allocator_init :: proc "contextless" (l: ^Locked_Allocator, backing: runtime.Allocator) {
	when SINGLE_THREADED_WASM {
		l^ = {backing = backing}
	} else {
		l^ = {
			backing  = backing,
			use_lock = backing.procedure != nil && backing.procedure != locked_alloc_proc && !is_thread_safe_heap(backing),
		}
	}
}

// Returns the thread-safe allocator view of `l` (either `l.backing` directly or a mutex-guarded wrapper referencing `l`).
@(require_results)
locked_allocator :: proc "contextless" (l: ^Locked_Allocator) -> runtime.Allocator {
	when SINGLE_THREADED_WASM {
		return l.backing
	} else {
		return {locked_alloc_proc, l} if l.use_lock else l.backing
	}
}

when !SINGLE_THREADED_WASM {
	@(private = "file")
	locked_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		l := (^Locked_Allocator)(data)
		if l.backing.procedure == nil {
			return nil, .Out_Of_Memory
		}
		sync.mutex_guard(&l.lock)
		return l.backing.procedure(l.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
}

// Tracks bytes held by a read against `Budget.memory`. Allocations taken from `backing` through `memory_budget`
// fail with `.Out_Of_Memory` once they would exceed `limit`. Unsized frees remain counted as held. `held` and `refused`
// use atomic updates so peered or shared budgets are data-race-free across parallel workers.
Memory_Budget :: struct {
	backing: runtime.Allocator,
	limit:   u64,
	held:    u64,
	peer:    ^Memory_Budget, // paired budget sharing the same `limit` over a second backing; before `refused` to avoid 7 B interior padding
	refused: bool, // latched true once this budget refuses an allocation; never cleared by subsequent backing OOMs
}

#assert(size_of(Memory_Budget) == (48 when size_of(int) == 8 else 32))

// Returns an allocator over `m.backing` that caps live allocations at `m.limit` bytes. Thread-safe backings
// (runtime heap or `Locked_Allocator`) use atomic RMW accounting so concurrent workers share `m` without races;
// non-thread-safe backings (single-threaded or externally mutex-guarded) use relaxed atomic loads/stores so peered
// reads remain race-free without LL/SC or lock-prefix RMWs.
@(require_results)
memory_budget :: proc "contextless" (m: ^Memory_Budget) -> runtime.Allocator {
	when SINGLE_THREADED_WASM {
		return {memory_budget_proc, m}
	} else {
		if m != nil && (is_thread_safe_heap(m.backing) || m.backing.procedure == locked_alloc_proc) {
			return {memory_budget_atomic_proc, m}
		}
		return {memory_budget_proc, m}
	}
}

@(private = "file")
is_memory_budget_proc :: #force_inline proc "contextless" (p: runtime.Allocator_Proc) -> bool {
	when SINGLE_THREADED_WASM {
		return p == memory_budget_proc
	} else {
		return p == memory_budget_proc || p == memory_budget_atomic_proc
	}
}

// Stack-owned pair of budgets for a read under `Budget.memory`: `main` accounts for retained output blocks and
// `scratch` accounts for short-lived working buffers, both sharing one limit without mutating any caller budget.
Read_Budget :: struct {
	main:    Memory_Budget,
	scratch: Memory_Budget,
}

// Initializes `b` for a read under `opts` backed by `caller`, returning `(main, scratch)` allocators.
// When `opts.budget.memory == 0`, does not touch `b` and returns `(caller, resolved_scratch_or_caller)`.
// When `opts.budget.memory != 0` and no scratch backing exists (freestanding nil/panic default), returns `(main, main)`.
@(require_results)
read_budget :: #force_inline proc "contextless" (b: ^Read_Budget, opts: tape.Options, caller: runtime.Allocator) -> (main, scratch: runtime.Allocator) {
	backing, has_scratch := resolve_scratch_backing(opts)
	if opts.budget.memory == 0 {
		return caller, backing if has_scratch else caller
	}
	if has_scratch {
		b.main = {backing = caller, limit = opts.budget.memory, peer = &b.scratch}
		b.scratch = {backing = backing, limit = opts.budget.memory, peer = &b.main}
		return memory_budget(&b.main), memory_budget(&b.scratch)
	}
	b.main = {backing = caller, limit = opts.budget.memory}
	main = memory_budget(&b.main)
	return main, main
}

// Returns the allocator for working buffers freed before a read returns (see `scratch_backing`), falling back to
// `allocator` on freestanding targets with no default heap. Under `opts.budget.memory`, scratch shares the read's
// cap: reuses a symmetric peer or already-peered scratch budget with matching backing and limit <= `opts.budget.memory`
// (avoiding disconnected 3rd budgets on nested walks), otherwise wraps `local` pointing at `allocator`'s budget without
// mutating any caller-owned `Memory_Budget`. `budget_held` and `memory_budget_error` follow at most 2 peer hops.
// Callers needing a separate scratch budget under `Budget.memory` must pass a non-nil `local != m`.
@(require_results)
scratch :: proc "contextless" (opts: tape.Options, allocator: runtime.Allocator, local: ^Memory_Budget) -> runtime.Allocator {
	backing, ok := resolve_scratch_backing(opts)
	if !ok {
		return allocator
	}
	if opts.budget.memory == 0 {
		return backing
	}
	m := (^Memory_Budget)(allocator.data) if is_memory_budget_proc(allocator.procedure) else nil
	if m != nil && m.peer != nil {
		reuse_peer := m.peer.peer == m && m.peer.backing == backing && m.peer.limit <= opts.budget.memory
		if reuse_peer || (m.backing == backing && m.limit <= opts.budget.memory) {
			if local != nil && local != m && local != m.peer {
				local^ = {peer = m}
			}
			return memory_budget(m.peer) if reuse_peer else allocator
		}
	}
	if local == nil || local == m {
		return allocator
	}
	local^ = {backing = backing, limit = opts.budget.memory, peer = m}
	return memory_budget(local)
}

// Resolves the backing allocator for scratch memory: `opts.scratch` if provided, otherwise the runtime's default
// heap, or `fallback` on freestanding targets where the default allocator is nil or panic.
@(require_results)
scratch_backing :: #force_inline proc "contextless" (opts: tape.Options, fallback: runtime.Allocator) -> runtime.Allocator {
	backing, ok := resolve_scratch_backing(opts)
	return backing if ok else fallback
}

// Resolves the backing allocator for scratch memory: `opts.scratch` if provided, otherwise the runtime's default
// heap. Returns false when the default allocator is nil or panic (freestanding builds), keeping scratch on the
// read's own allocator.
@(private = "file")
resolve_scratch_backing :: #force_inline proc "contextless" (opts: tape.Options) -> (runtime.Allocator, bool) {
	if opts.scratch.procedure != nil {
		return opts.scratch, true
	}
	when ODIN_DEFAULT_TO_NIL_ALLOCATOR || ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
		return {}, false
	} else {
		return {runtime.default_allocator_proc, nil}, true
	}
}

@(private = "file")
budget_load_held :: #force_inline proc "contextless" (m: ^Memory_Budget) -> u64 {
	when SINGLE_THREADED_WASM {
		return m.held
	} else {
		return intrinsics.atomic_load_explicit(&m.held, .Relaxed)
	}
}

@(private = "file")
budget_store_held :: #force_inline proc "contextless" (m: ^Memory_Budget, v: u64) {
	when SINGLE_THREADED_WASM {
		m.held = v
	} else {
		intrinsics.atomic_store_explicit(&m.held, v, .Relaxed)
	}
}

@(private = "file")
budget_load_refused :: #force_inline proc "contextless" (m: ^Memory_Budget) -> bool {
	when SINGLE_THREADED_WASM {
		return m.refused
	} else {
		return intrinsics.atomic_load_explicit(&m.refused, .Acquire)
	}
}

@(private = "file")
budget_latch_refused :: #force_inline proc "contextless" (m: ^Memory_Budget) {
	when SINGLE_THREADED_WASM {
		m.refused = true
	} else {
		intrinsics.atomic_store_explicit(&m.refused, true, .Release)
	}
}

// Returns the remaining byte headroom in `m`, counting live bytes across its peer chain.
@(require_results)
memory_budget_left :: proc "contextless" (m: ^Memory_Budget) -> u64 {
	held := budget_held(m)
	return m.limit - min(held, m.limit)
}

// Sums bytes held by `m` and up to two peer hops without cycling on a symmetric pair.
@(private = "file")
budget_held :: #force_inline proc "contextless" (m: ^Memory_Budget) -> u64 {
	held := budget_load_held(m)
	if p := m.peer; p != nil {
		h1 := budget_load_held(p)
		held = max(u64) if h1 > max(u64) - held else held + h1
		if p2 := p.peer; p2 != nil && p2 != m {
			h2 := budget_load_held(p2)
			held = max(u64) if h2 > max(u64) - held else held + h2
		}
	}
	return held
}

// Translates `.Out_Of_Memory` to `tape.Exceeded{kind = .Memory}` when `m` or its 2-hop peer chain made a refusal
// (matching `budget_held`); passes all other errors through unchanged.
@(require_results)
memory_budget_error :: proc "contextless" (m: ^Memory_Budget, err: tape.Error) -> tape.Error {
	if ae, ok := err.(runtime.Allocator_Error); ok && ae == .Out_Of_Memory {
		if budget_load_refused(m) {
			return tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}
		}
		if p := m.peer; p != nil {
			if budget_load_refused(p) || (p.peer != nil && p.peer != m && budget_load_refused(p.peer)) {
				return tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}
			}
		}
	}
	return err
}

@(private = "file")
memory_budget_impl :: #force_inline proc($ATOMIC: bool, data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]byte, runtime.Allocator_Error) {
	m := (^Memory_Budget)(data)
	if m.backing.procedure == nil {
		return nil, .Out_Of_Memory
	}
	sub_u, add_u, grows: u64
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		add_u = u64(max(size, 0))
		grows = add_u
	case .Resize, .Resize_Non_Zeroed:
		add_u = u64(max(size, 0))
		sub_u = u64(max(old_size, 0))
		if add_u > sub_u {
			grows = add_u - sub_u
		}
	case .Free:
		sub_u = u64(max(old_size, 0))
	}
	when ATOMIC {
		prev: u64
		reserved := false
		if grows > 0 {
			cur := intrinsics.atomic_load_explicit(&m.held, .Relaxed)
			for {
				total := cur
				if p := m.peer; p != nil {
					h1 := budget_load_held(p)
					total = max(u64) if h1 > max(u64) - total else total + h1
					if p2 := p.peer; p2 != nil && p2 != m {
						h2 := budget_load_held(p2)
						total = max(u64) if h2 > max(u64) - total else total + h2
					}
				}
				if total > m.limit || grows > m.limit - total {
					budget_latch_refused(m)
					return nil, .Out_Of_Memory
				}
				ok: bool
				if cur, ok = intrinsics.atomic_compare_exchange_weak_explicit(&m.held, cur, cur + grows, .Relaxed, .Relaxed); ok {
					prev = cur
					reserved = true
					break
				}
			}
		}
	} else {
		if grows > 0 && grows > memory_budget_left(m) {
			budget_latch_refused(m)
			return nil, .Out_Of_Memory
		}
	}
	block, err := m.backing.procedure(m.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {
		when ATOMIC {
			if reserved {
				intrinsics.atomic_sub_explicit(&m.held, grows, .Relaxed)
			}
		}
		return block, err
	}
	if mode == .Free_All {
		budget_store_held(m, 0)
	} else {
		when ATOMIC {
			if reserved {
				if prev < sub_u {
					intrinsics.atomic_add_explicit(&m.held, sub_u - prev, .Relaxed)
				}
			} else if sub_u > 0 {
				budget_sub_saturating(&m.held, sub_u, add_u)
			}
		} else {
			if (sub_u | add_u) != 0 {
				cur := budget_load_held(m)
				budget_store_held(m, cur - min(cur, sub_u) + add_u)
			}
		}
	}
	return block, err
}

// CAS saturating update prevents transient `u64` wraparound if `held < sub_u` (e.g. concurrent `Free_All`).
@(private = "file")
budget_sub_saturating :: #force_inline proc "contextless" (held: ^u64, sub_u, add_u: u64) {
	cur := intrinsics.atomic_load_explicit(held, .Relaxed)
	for {
		next := cur - min(cur, sub_u) + add_u
		ok: bool
		if cur, ok = intrinsics.atomic_compare_exchange_weak_explicit(held, cur, next, .Relaxed, .Relaxed); ok {
			break
		}
	}
}

// Transfers `bytes` of accounted live memory atomically (saturating at 0 on `from`) between peered budgets.
memory_budget_transfer :: proc "contextless" (from, to: ^Memory_Budget, bytes: u64) {
	if from == nil || to == nil || from == to || bytes == 0 {
		return
	}
	when SINGLE_THREADED_WASM {
		from.held -= min(from.held, bytes)
		to.held += bytes
	} else {
		budget_sub_saturating(&from.held, bytes, 0)
		intrinsics.atomic_add_explicit(&to.held, bytes, .Relaxed)
	}
}

// Non-RMW budget allocator for single-threaded or externally mutex-guarded backings: relaxed atomic load/store on
// `m.held` keeps peer reads race-free without emitting LL/SC or lock-prefixed RMWs.
@(private = "file")
memory_budget_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	return memory_budget_impl(false, data, mode, size, alignment, old_memory, old_size, loc)
}

// Atomic RMW budget allocator for thread-safe backings (`heap_allocator`, `default_allocator`, `Locked_Allocator`)
// shared concurrently across worker threads. Strictly caps concurrent allocations on a single shared `Memory_Budget`
// via CAS reservation; concurrent allocations across symmetric peers (`m` vs `m.peer`) still load each other's
// `held` without a shared lock (soft cap across peers unless externally serialized).
when !SINGLE_THREADED_WASM {
	@(private = "file")
	memory_budget_atomic_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
		return memory_budget_impl(true, data, mode, size, alignment, old_memory, old_size, loc)
	}
}

// An allocator over `backing` that latches `refused` on the first failed or short alloc/resize, and fails subsequent
// alloc/resize requests immediately with `.Out_Of_Memory` while forwarding frees cleanly.
Refused_Gate :: struct {
	backing: runtime.Allocator,
	refused: bool,
}

@(require_results)
refused_gate :: #force_inline proc "contextless" (g: ^Refused_Gate) -> runtime.Allocator {
	return {refused_gate_proc, g}
}

@(private = "file", optimization_mode = "favor_size")
refused_gate_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	g := (^Refused_Gate)(data)
	if g.backing.procedure == nil {
		return nil, .Out_Of_Memory
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if g.refused {
			return nil, .Out_Of_Memory
		}
		res, err := g.backing.procedure(g.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err == .Out_Of_Memory || (err == nil && size > 0 && len(res) < size) {
			if err == nil && raw_data(res) != nil && raw_data(res) != old_memory {
				_, _ = g.backing.procedure(g.backing.data, .Free, 0, alignment, raw_data(res), len(res), loc)
			}
			g.refused = true
			return nil, .Out_Of_Memory
		}
		return res, err
	}
	return g.backing.procedure(g.backing.data, mode, size, alignment, old_memory, old_size, loc)
}
