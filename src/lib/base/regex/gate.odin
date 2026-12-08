#+private
package regex

import "core:mem"

// Stack buffer that serves allocations during compile, automaton build, or sampling once the caller's allocator fails.
SPARE_BYTES :: 8192

// The allocator every allocation of a compile or a search goes through. Code that allocates keeps going when an
// allocation fails, so a failure is latched here and served from `spare`, where the caller's allocator is no longer
// asked, and the phases of compile and search read `failed` between their steps and return an out-of-memory error. A
// request that `spare` cannot hold fails, which only the phases that check for it may meet. Wrap `Scratch_Arena` inside
// `Gate` (never `Gate` inside `Scratch_Arena`) so `gate_failed` sees it and `spare` serves individual allocations.
Gate :: struct {
	inner:  mem.Allocator,
	spare:  []byte, // stack buffer for compile, automaton build, or sample; nil for search
	used:   int,
	failed: bool,
}

gate_allocator :: proc "contextless" (g: ^Gate) -> mem.Allocator {
	return {procedure = gate_proc, data = g}
}

// Whether an allocation through the gate `a` has failed.
gate_failed :: #force_inline proc "contextless" (a: mem.Allocator) -> bool {
	return a.procedure == gate_proc && (^Gate)(a.data).failed
}

// Compile-time helpers that allocate through `context.allocator` and report whether the gate stayed clean.
gate_ok :: #force_inline proc(a := context.allocator) -> bool {
	return !gate_failed(a)
}

@(require_results)
gate_new :: #force_inline proc($T: typeid) -> (^T, bool) {
	p := new(T)
	return p, p != nil && !gate_failed(context.allocator)
}

@(require_results)
gate_make :: #force_inline proc($T: typeid/[]$E, n: int) -> (T, bool) {
	s := make(T, n)
	return s, len(s) == n && !gate_failed(context.allocator)
}

@(require_results)
gate_append :: #force_inline proc(arr: ^[dynamic]$E, v: E) -> bool {
	n, err := append(arr, v)
	return err == nil && n == 1 && !gate_failed(arr.allocator) && !gate_failed(context.allocator)
}

@(private = "file")
in_spare :: #force_inline proc "contextless" (g: ^Gate, p: rawptr) -> bool {
	return p != nil && uintptr(p) - uintptr(raw_data(g.spare)) < uintptr(len(g.spare))
}

@(private = "file")
gate_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size,
	alignment: int,
	old_ptr: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	g := (^Gate)(data)
	#partial switch mode {
	case .Free:
		if old_ptr == nil || in_spare(g, old_ptr) {
			return nil, nil
		}
		if g.inner.procedure == nil {
			return nil, .Out_Of_Memory
		}
		return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
	case .Free_All, .Query_Features, .Query_Info:
		if g.inner.procedure == nil {
			return nil, .Mode_Not_Implemented if mode == .Query_Features || mode == .Query_Info else .Out_Of_Memory
		}
		return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
	}
	if !g.failed {
		if g.inner.procedure == nil || size < 0 {
			g.failed = true
		} else {
			result, err := g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
			if err == .Mode_Not_Implemented {
				if mode == .Alloc_Non_Zeroed {
					result, err = g.inner.procedure(g.inner.data, .Alloc, size, alignment, old_ptr, old_size, loc)
				} else if mode == .Resize_Non_Zeroed {
					result, err = g.inner.procedure(g.inner.data, .Resize, size, alignment, old_ptr, old_size, loc)
				}
			}
			if err == .Mode_Not_Implemented && (mode == .Resize || mode == .Resize_Non_Zeroed) {
				alloc_mode: mem.Allocator_Mode = .Alloc_Non_Zeroed if mode == .Resize_Non_Zeroed else .Alloc
				result, err = g.inner.procedure(g.inner.data, alloc_mode, size, alignment, nil, 0, loc)
				if err == .Mode_Not_Implemented && alloc_mode == .Alloc_Non_Zeroed {
					result, err = g.inner.procedure(g.inner.data, .Alloc, size, alignment, nil, 0, loc)
				}
				if err == nil && (size == 0 || (raw_data(result) != nil && len(result) >= size)) {
					if old_ptr != nil && old_size > 0 && size > 0 {
						mem.copy(raw_data(result), old_ptr, min(old_size, size))
					}
					if old_ptr != nil {
						_, _ = g.inner.procedure(g.inner.data, .Free, 0, 0, old_ptr, old_size, loc)
					}
					return result, nil
				}
			}
			if err == nil && (size == 0 || (raw_data(result) != nil && len(result) >= size)) {
				return result, nil
			}
			g.failed = true
		}
	}
	block, spare_err := take_spare(g, size, alignment, old_ptr, old_size)
	if spare_err == nil && (mode == .Resize || mode == .Resize_Non_Zeroed) && old_ptr != nil && !in_spare(g, old_ptr) {
		if g.inner.procedure != nil {
			_, _ = g.inner.procedure(g.inner.data, .Free, 0, 0, old_ptr, old_size, loc)
		}
	}
	return block, spare_err
}

@(private = "file")
take_spare :: proc(g: ^Gate, size, alignment: int, old_ptr: rawptr, old_size: int) -> ([]byte, mem.Allocator_Error) {
	if size < 0 {
		return nil, .Out_Of_Memory
	}
	if size == 0 {
		return nil, nil
	}
	base := uintptr(raw_data(g.spare))
	cur := base + uintptr(g.used)
	aligned := mem.align_forward_uintptr(cur, uintptr(max(alignment, 1)))
	if aligned < cur || aligned - base > uintptr(len(g.spare)) {
		return nil, .Out_Of_Memory
	}
	at := int(aligned - base)
	if size > len(g.spare) - at {
		return nil, .Out_Of_Memory
	}
	g.used = at + size
	block := g.spare[at:][:size]
	copied := 0
	if old_ptr != nil && old_size > 0 {
		copied = min(old_size, size)
		mem.copy(raw_data(block), old_ptr, copied)
	}
	mem.zero_slice(block[copied:])
	return block, nil
}

@(private = "file")
Arena_Block :: struct {
	next: ^Arena_Block,
	size: int,
}

// Bump arena with intrusive block headers so cycling blocks never allocates a tracking array and an OOM from
// `backing` never leaks prior blocks or corrupts the bump cursor.
Scratch_Arena :: struct {
	backing:    mem.Allocator,
	head:       ^Arena_Block,
	pos:        uintptr,
	end:        uintptr,
	block_size: int,
}

scratch_arena_init :: proc "contextless" (a: ^Scratch_Arena, backing: mem.Allocator, block_size := 4096, initial: []byte = nil) {
	a^ = {backing = backing, block_size = max(block_size, 256)}
	if len(initial) > 0 {
		a.pos = uintptr(raw_data(initial))
		a.end = a.pos + uintptr(len(initial))
	}
}

scratch_arena_allocator :: proc "contextless" (a: ^Scratch_Arena) -> mem.Allocator {
	return {procedure = scratch_arena_proc, data = a}
}

scratch_arena_destroy :: proc(a: ^Scratch_Arena) {
	if a.backing.procedure != nil {
		for b := a.head; b != nil; {
			next, size := b.next, b.size
			_, _ = a.backing.procedure(a.backing.data, .Free, 0, 0, b, size)
			b = next
		}
	}
	a^ = {}
}

@(private = "file")
scratch_arena_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size,
	alignment: int,
	old_ptr: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	a := (^Scratch_Arena)(data)
	switch mode {
	case .Free:
		return nil, nil
	case .Free_All, .Query_Features, .Query_Info:
		return nil, .Mode_Not_Implemented
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
	}
	if size == 0 {
		return nil, nil
	}
	if size < 0 {
		return nil, .Out_Of_Memory
	}
	align := max(alignment, 1)
	if (mode == .Resize || mode == .Resize_Non_Zeroed) &&
	   old_ptr != nil &&
	   size <= old_size &&
	   uintptr(old_ptr) & uintptr(align - 1) == 0 {
		return ([^]byte)(old_ptr)[:size], nil
	}
	out: []byte
	if a.pos != 0 {
		aligned := mem.align_forward_uintptr(a.pos, uintptr(align))
		if aligned >= a.pos && aligned <= a.end && uintptr(size) <= a.end - aligned {
			a.pos = aligned + uintptr(size)
			out = ([^]byte)(aligned)[:size]
		}
	}
	if out == nil {
		if a.backing.procedure == nil {
			return nil, .Out_Of_Memory
		}
		block_align := max(align, align_of(Arena_Block))
		hdr := mem.align_forward_int(size_of(Arena_Block), block_align)
		if hdr < 0 || size > max(int) - hdr {
			return nil, .Out_Of_Memory
		}
		need := hdr + size
		req := max(a.block_size, need)
		raw, err := a.backing.procedure(a.backing.data, .Alloc_Non_Zeroed, req, block_align, nil, 0, loc)
		if err == .Mode_Not_Implemented {
			raw, err = a.backing.procedure(a.backing.data, .Alloc, req, block_align, nil, 0, loc)
		}
		if err != nil || raw_data(raw) == nil || len(raw) < need || uintptr(raw_data(raw)) & uintptr(block_align - 1) != 0 {
			if raw_data(raw) != nil {
				_, _ = a.backing.procedure(a.backing.data, .Free, 0, 0, raw_data(raw), len(raw), loc)
			}
			return nil, .Out_Of_Memory
		}
		blk := (^Arena_Block)(raw_data(raw))
		blk.next, blk.size, a.head = a.head, len(raw), blk
		base := uintptr(raw_data(raw))
		start := base + uintptr(hdr)
		out = ([^]byte)(start)[:size]
		new_pos, new_end := start + uintptr(size), base + uintptr(len(raw))
		if new_end - new_pos > a.end - a.pos {
			a.pos, a.end = new_pos, new_end
		}
	}
	copied := 0
	if (mode == .Resize || mode == .Resize_Non_Zeroed) && old_ptr != nil && old_size > 0 {
		copied = min(old_size, size)
		mem.copy(raw_data(out), old_ptr, copied)
	}
	if mode == .Alloc || mode == .Resize {
		mem.zero_slice(out[copied:])
	}
	return out, nil
}

// Inline-first work stack for iterative compile-time tree walks that follow `.Call`/`.Backref` chains up to
// `MAX_CAPTURES` deep without risking call-stack overflow. Spills to `reuse` (if given) or `owned`.
// Non-movable after `stack_init` (when `reuse == nil`, `spill` points into `owned`); abandon or re-init if
// `stack_push` returns false.
Small_Stack :: struct($T: typeid, $N: int) {
	len:    int,
	spill:  ^[dynamic]T,
	inline: [N]T,
	owned:  [dynamic]T,
}

stack_init :: #force_inline proc(s: ^Small_Stack($T, $N), reuse: ^[dynamic]T = nil) {
	s.owned = {}
	s.spill = reuse if reuse != nil else &s.owned
	if reuse != nil {
		clear(reuse)
	}
	s.len = 0
}

stack_destroy :: #force_inline proc(s: ^Small_Stack($T, $N)) {
	delete(s.owned)
}

@(require_results)
stack_push :: #force_inline proc(s: ^Small_Stack($T, $N), v: T) -> bool {
	if s.len < N {
		s.inline[s.len] = v
		s.len += 1
		return true
	}
	gate_append(s.spill, v) or_return
	s.len += 1
	return true
}

stack_top :: #force_inline proc(s: ^Small_Stack($T, $N)) -> ^T {
	return &s.inline[s.len - 1] if s.len <= N else &s.spill[s.len - N - 1]
}

stack_at :: #force_inline proc(s: ^Small_Stack($T, $N), i: int) -> ^T {
	return &s.inline[i] if i < N else &s.spill[i - N]
}

stack_pop :: #force_inline proc(s: ^Small_Stack($T, $N)) {
	if s.len > N {
		pop(s.spill)
	}
	s.len -= 1
}

// Combines two positive cycle-dependency depths (0 means no dependency), keeping the shallowest.
merge_dep :: #force_inline proc "contextless" (a, b: int) -> int {
	return a | b if a == 0 || b == 0 else min(a, b)
}
