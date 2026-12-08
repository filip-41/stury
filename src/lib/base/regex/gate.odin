#+private
package regex

import "core:mem"
import "core:slice"

// The bytes of a compile's or sample's stack that serve its allocations once the caller's allocator has failed.
SPARE_BYTES :: 8192

// The allocator every allocation of a compile or a search goes through. Code that allocates keeps going when an
// allocation fails, so a failure is latched here and served from `spare`, where the caller's allocator is no longer
// asked, and the phases of compile and search read `failed` between their steps and return an out-of-memory error. A
// request that `spare` cannot hold fails, which only the phases that check for it may meet. Wrap `Scratch_Arena` inside
// `Gate` (never `Gate` inside `Scratch_Arena`) so `gate_failed` sees it and `spare` serves individual allocations.
Gate :: struct {
	inner:  mem.Allocator,
	spare:  []byte, // a stack buffer of the compile, none for a search
	used:   int,
	failed: bool,
}

gate_allocator :: proc(g: ^Gate) -> mem.Allocator {
	return {procedure = gate_proc, data = g}
}

// Whether an allocation through the gate `a` has failed.
gate_failed :: #force_inline proc(a: mem.Allocator) -> bool {
	return a.procedure == gate_proc && (^Gate)(a.data).failed
}

// Compile-time helpers that allocate through `context.allocator` and report whether the gate stayed clean.
gate_ok :: #force_inline proc(a := context.allocator) -> bool {
	return !gate_failed(a)
}

gate_new :: #force_inline proc($T: typeid) -> (^T, bool) {
	p := new(T)
	return p, p != nil && !gate_failed(context.allocator)
}

gate_make :: #force_inline proc($T: typeid/[]$E, n: int) -> (T, bool) {
	s := make(T, n)
	return s, len(s) == n && !gate_failed(context.allocator)
}

gate_clone :: #force_inline proc(s: []$E) -> ([]E, bool) {
	c := slice.clone(s)
	return c, len(c) == len(s) && !gate_failed(context.allocator)
}

gate_append :: #force_inline proc(arr: ^[dynamic]$E, v: E) -> bool {
	append(arr, v)
	return !gate_failed(context.allocator)
}

// Inline-first work stack for iterative compile-time tree walks that follow `.Call`/`.Backref` chains up to
// `MAX_CAPTURES` deep without risking native/Wasm call-stack overflow. Spills to `reuse` (if given) or `owned`.
Small_Stack :: struct($T: typeid, $N: int) {
	inline: [N]T,
	spill:  ^[dynamic]T,
	owned:  [dynamic]T,
	len:    int,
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
	if a == 0 {
		return b
	}
	if b == 0 {
		return a
	}
	return min(a, b)
}

@(private = "file")
in_spare :: #force_inline proc(g: ^Gate, p: rawptr) -> bool {
	base := uintptr(raw_data(g.spare))
	return p != nil && uintptr(p) >= base && uintptr(p) < base + uintptr(len(g.spare))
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
	case .Free, .Free_All, .Query_Features, .Query_Info:
		if in_spare(g, old_ptr) {
			return nil, nil
		}
		if g.inner.procedure == nil {
			return nil, .Out_Of_Memory
		}
		return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
	}
	if !g.failed {
		if g.inner.procedure == nil {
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
			if err == nil && (size == 0 || result != nil) {
				return result, nil
			}
			g.failed = true
		}
	}
	block, spare_err := take_spare(g, size, alignment, old_ptr, old_size)
	if spare_err == nil && (mode == .Resize || mode == .Resize_Non_Zeroed) && old_ptr != nil && !in_spare(g, old_ptr) {
		if g.inner.procedure != nil {
			g.inner.procedure(g.inner.data, .Free, 0, 0, old_ptr, old_size, loc)
		}
	}
	return block, spare_err
}

@(private = "file")
take_spare :: proc(g: ^Gate, size, alignment: int, old_ptr: rawptr, old_size: int) -> ([]byte, mem.Allocator_Error) {
	base := uintptr(raw_data(g.spare))
	at := int(mem.align_forward_uintptr(base + uintptr(g.used), uintptr(max(alignment, 1))) - base)
	if size < 0 || at < 0 || at > len(g.spare) || size > len(g.spare) - at {
		return nil, .Out_Of_Memory
	}
	g.used = at + size
	block := g.spare[at:][:size]
	mem.zero_slice(block)
	if old_ptr != nil && old_size > 0 && size > 0 {
		mem.copy(raw_data(block), old_ptr, min(old_size, size))
	}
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

scratch_arena_init :: proc(a: ^Scratch_Arena, backing: mem.Allocator, block_size := 4096, initial: []byte = nil) {
	a^ = {backing = backing, block_size = max(block_size, 256)}
	if len(initial) > 0 {
		a.pos = uintptr(raw_data(initial))
		a.end = a.pos + uintptr(len(initial))
	}
}

scratch_arena_allocator :: proc(a: ^Scratch_Arena) -> mem.Allocator {
	return {procedure = scratch_arena_proc, data = a}
}

scratch_arena_destroy :: proc(a: ^Scratch_Arena) {
	if a.backing.procedure == nil {
		a^ = {}
		return
	}
	for b := a.head; b != nil; {
		next, size := b.next, b.size
		_, _ = a.backing.procedure(a.backing.data, .Free, 0, 0, b, size)
		b = next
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
	case .Free_All:
		backing, block_size := a.backing, a.block_size
		scratch_arena_destroy(a)
		a.backing, a.block_size = backing, block_size
		return nil, nil
	case .Query_Features:
		if old_ptr != nil {
			(^mem.Allocator_Mode_Set)(old_ptr)^ = {
				.Alloc,
				.Alloc_Non_Zeroed,
				.Free,
				.Free_All,
				.Resize,
				.Resize_Non_Zeroed,
				.Query_Features,
			}
		}
		return nil, nil
	case .Query_Info:
		return nil, .Mode_Not_Implemented
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
	}
	if size == 0 {
		return nil, nil
	}
	if size < 0 {
		return nil, .Out_Of_Memory
	}
	if (mode == .Resize || mode == .Resize_Non_Zeroed) && old_ptr != nil && size <= old_size {
		return ([^]byte)(old_ptr)[:size], nil
	}
	align := max(alignment, 1)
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
		if err != nil || raw_data(raw) == nil || len(raw) < need {
			if raw_data(raw) != nil {
				_, _ = a.backing.procedure(a.backing.data, .Free, 0, 0, raw_data(raw), len(raw), loc)
			}
			return nil, .Out_Of_Memory
		}
		blk := (^Arena_Block)(raw_data(raw))
		blk.next, blk.size, a.head = a.head, len(raw), blk
		base := uintptr(raw_data(raw))
		start := mem.align_forward_uintptr(base + uintptr(size_of(Arena_Block)), uintptr(align))
		out = ([^]byte)(start)[:size]
		if req == a.block_size {
			a.pos, a.end = start + uintptr(size), base + uintptr(len(raw))
		}
	}
	if mode == .Alloc || mode == .Resize {
		mem.zero_slice(out)
	}
	if (mode == .Resize || mode == .Resize_Non_Zeroed) && old_ptr != nil && old_size > 0 {
		mem.copy(raw_data(out), old_ptr, min(old_size, size))
	}
	return out, nil
}
