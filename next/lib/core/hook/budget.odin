package hook

import "base:runtime"
import "stury:lib/core/tape"

// Tracks bytes held by a read against `Budget.memory`. Allocations taken from `backing` through `memory_budget`
// fail with `.Out_Of_Memory` once they would exceed `limit`. Unsized frees remain counted as held.
Memory_Budget :: struct {
	backing: runtime.Allocator,
	limit:   u64,
	held:    u64,
	peer:    ^Memory_Budget, // paired budget sharing the same `limit` over a second backing; adjacent to `held` for pair loads
	refused: bool, // true when the last allocation failed due to this budget rather than `backing`; kept across `.Free` during unwind
}

// Returns an allocator over `m.backing` that caps live allocations at `m.limit` bytes.
memory_budget :: proc "contextless" (m: ^Memory_Budget) -> runtime.Allocator {
	return {memory_budget_proc, m}
}

// Stack-owned pair of budgets for a read under `Budget.memory`: `main` accounts for retained output blocks and
// `scratch` accounts for short-lived working buffers, both sharing one limit without mutating any caller budget.
Read_Budget :: struct {
	main:    Memory_Budget,
	scratch: Memory_Budget,
}

// Initializes `b` for a read under `opts` backed by `caller`, returning the allocator for the read's own blocks.
// Returns `caller` unchanged when `opts.budget.memory == 0`.
read_budget :: #force_inline proc "contextless" (b: ^Read_Budget, opts: tape.Options, caller: runtime.Allocator) -> runtime.Allocator {
	if opts.budget.memory == 0 {
		return caller
	}
	if backing, ok := scratch_backing(opts); ok {
		b.main = {backing = caller, limit = opts.budget.memory, peer = &b.scratch}
		b.scratch = {backing = backing, limit = opts.budget.memory, peer = &b.main}
	} else {
		b.main = {backing = caller, limit = opts.budget.memory}
	}
	return memory_budget(&b.main)
}

// Returns the allocator for working buffers freed before a read returns (see `scratch_backing`), falling back to
// `allocator` on freestanding targets with no default heap. Under `opts.budget.memory`, scratch shares the read's
// cap: reuses `allocator`'s peer when it already backs scratch with a limit <= `opts.budget.memory`, otherwise
// wraps `local` pointing at `allocator`'s budget without mutating any caller-owned `Memory_Budget`.
scratch :: proc "contextless" (opts: tape.Options, allocator: runtime.Allocator, local: ^Memory_Budget) -> runtime.Allocator {
	backing, ok := scratch_backing(opts)
	if !ok {
		return allocator
	}
	if opts.budget.memory == 0 {
		return backing
	}
	m := (^Memory_Budget)(allocator.data) if allocator.procedure == memory_budget_proc else nil
	if m != nil && m.peer != nil && m.peer.backing == backing && m.peer.limit <= opts.budget.memory {
		return memory_budget(m.peer)
	}
	local^ = {backing = backing, limit = opts.budget.memory, peer = m}
	return memory_budget(local)
}

// Resolves the backing allocator for scratch memory: `opts.scratch` if provided, otherwise the runtime's default
// heap. Returns false when the default allocator is nil or panic (freestanding builds), keeping scratch on the
// read's own allocator.
@(private = "file")
scratch_backing :: #force_inline proc "contextless" (opts: tape.Options) -> (runtime.Allocator, bool) {
	if opts.scratch.procedure != nil {
		return opts.scratch, true
	}
	when ODIN_DEFAULT_TO_NIL_ALLOCATOR || ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
		return {}, false
	} else {
		return {runtime.default_allocator_proc, nil}, true
	}
}

// Returns the remaining byte headroom in `m`, counting live bytes across its peer chain.
memory_budget_left :: proc "contextless" (m: ^Memory_Budget) -> u64 {
	held := budget_held(m)
	return m.limit - min(held, m.limit)
}

// Sums bytes held by `m` and up to two peer hops without cycling on a symmetric pair.
@(private = "file")
budget_held :: #force_inline proc "contextless" (m: ^Memory_Budget) -> u64 {
	held := m.held
	if p := m.peer; p != nil {
		held += p.held
		if p.peer != nil && p.peer != m {
			held += p.peer.held
		}
	}
	return held
}

// Translates `.Out_Of_Memory` to `tape.Exceeded{kind = .Memory}` when `m` or its 2-hop peer chain made the
// refusal (matching `budget_held`); passes all other errors through unchanged.
memory_budget_error :: proc "contextless" (m: ^Memory_Budget, err: tape.Error) -> tape.Error {
	if ae, ok := err.(runtime.Allocator_Error); ok && ae == .Out_Of_Memory {
		p := m.peer
		if m.refused || p != nil && (p.refused || p.peer != nil && p.peer.refused) {
			return tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}
		}
	}
	return err
}

@(private = "file")
memory_budget_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	m := (^Memory_Budget)(data)
	if m.backing.procedure == nil {
		return nil, nil
	}
	size_u := u64(max(size, 0))
	old_u := u64(max(old_size, 0))
	grows: u64
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		grows = size_u
	case .Resize, .Resize_Non_Zeroed:
		if size_u > old_u {
			grows = size_u - old_u
		}
	}
	if grows > 0 && grows > memory_budget_left(m) {
		m.refused = true
		return nil, .Out_Of_Memory
	}
	block, err := m.backing.procedure(m.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {
		m.refused = false
		return block, err
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		m.held += size_u
	case .Resize, .Resize_Non_Zeroed:
		m.held = m.held - min(m.held, old_u) + size_u
	case .Free:
		m.held -= min(m.held, old_u)
	case .Free_All:
		m.held = 0
	}
	return block, err
}
