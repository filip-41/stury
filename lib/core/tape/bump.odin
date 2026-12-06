// `intrinsics` is unused when `kernel.NO_SIMD` is true, where small zeroing takes the slow path.
#+vet !unused-imports
package tape

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"

// Reusable batch bump allocators (`Bump_Block`, `Record_Block`) shared by record scans and per-worker typed decode.

// Shared bump-block state embedded by `Record_Block` and per-worker typed result blocks (`typed.Worker_Block`).
Bump_Block :: struct {
	chunk: []u8,
	used:  int,
	last:  int, // where the last allocation starts, which grows in place (-1 for none)
}

// The memory the documents of a batch of a scan of records are in, which the next batch reuses: a document a batch
// gives is valid until the next batch or `destroy_records`, its free does nothing, and a caller that keeps it clones
// it. Its chunks come from the allocator the first batch was given. A batch that outgrew the chunk sizes the next
// batch's first chunk to what it used, allocated lazily on first take.
Record_Block :: struct {
	using bump: Bump_Block,
	spent:      int, // the bytes of the chunks outgrown in this batch, which `outgrown` holds
	want:       int, // deferred single-chunk size for the next batch after outgrowing
	outgrown:   [dynamic][]u8,
	backing:    runtime.Allocator,
	borrowed:   bool, // when true, `chunk` is a sub-slice of a parent slab and must not be freed or pushed to `outgrown`
}

// Frees the chunks of `b` and leaves it zero.
@(private)
record_block_free :: proc(b: ^Record_Block) {
	if b.backing.procedure == nil {
		return
	}
	for c in b.outgrown {
		runtime.mem_free_with_size(raw_data(c), len(c), b.backing)
	}
	delete(b.outgrown)
	if b.chunk != nil && !b.borrowed {
		runtime.mem_free_with_size(raw_data(b.chunk), len(b.chunk), b.backing)
	}
	b^ = {}
}

// The allocator of the documents of the next batch of `b`, whose last batch's documents it frees. `caller` gives the
// chunks when `b` has none.
@(require_results)
record_block_batch :: proc(b: ^Record_Block, caller: runtime.Allocator) -> runtime.Allocator {
	if b.backing.procedure == nil {
		b.backing = caller
		b.outgrown.allocator = caller
	}
	if len(b.outgrown) > 0 {
		want := max(int) if b.used > max(int) - b.spent else b.spent + b.used
		for c in b.outgrown {
			runtime.mem_free_with_size(raw_data(c), len(c), b.backing)
		}
		clear(&b.outgrown)
		if b.chunk != nil && !b.borrowed {
			runtime.mem_free_with_size(raw_data(b.chunk), len(b.chunk), b.backing)
		}
		b.chunk, b.spent, b.want, b.borrowed = nil, 0, want, false
	}
	b.used, b.last = 0, -1
	return bump_allocator(b, record_block_grow)
}

// Returns the bump allocator for `b` without resetting `b.used` or freeing `b.outgrown`, allowing a parallel worker
// to keep allocating into its own `Record_Block` across multiple chunks within one batch.
@(require_results)
record_block_allocator :: #force_inline proc "contextless" (b: ^Record_Block) -> runtime.Allocator {
	return bump_allocator(b, record_block_grow)
}

@(private = "file")
RECORD_CHUNK :: 64 * 1024

when !kernel.NO_SIMD {
	// Loop-free overlapping head/tail zeroing for 1..256 byte bump allocations.
	@(private = "file")
	bump_zero_small :: #force_inline proc "contextless" (p: [^]u8, n: int) #no_bounds_check {
		z: #simd[16]u8
		switch {
		case n >= 128:
			#unroll for k in 0 ..< 8 {
				intrinsics.unaligned_store((^#simd[16]u8)(p[k * 16:]), z)
			}
			t := p[n - 128:]
			#unroll for k in 0 ..< 8 {
				intrinsics.unaligned_store((^#simd[16]u8)(t[k * 16:]), z)
			}
		case n >= 64:
			#unroll for k in 0 ..< 4 {
				intrinsics.unaligned_store((^#simd[16]u8)(p[k * 16:]), z)
			}
			t := p[n - 64:]
			#unroll for k in 0 ..< 4 {
				intrinsics.unaligned_store((^#simd[16]u8)(t[k * 16:]), z)
			}
		case n >= 32:
			intrinsics.unaligned_store((^#simd[16]u8)(p), z)
			intrinsics.unaligned_store((^#simd[16]u8)(p[16:]), z)
			intrinsics.unaligned_store((^#simd[16]u8)(p[n - 32:]), z)
			intrinsics.unaligned_store((^#simd[16]u8)(p[n - 16:]), z)
		case n >= 16:
			intrinsics.unaligned_store((^#simd[16]u8)(p), z)
			intrinsics.unaligned_store((^#simd[16]u8)(p[n - 16:]), z)
		case n >= 8:
			intrinsics.unaligned_store((^u64)(p), 0)
			intrinsics.unaligned_store((^u64)(p[n - 8:]), 0)
		case n >= 4:
			intrinsics.unaligned_store((^u32)(p), 0)
			intrinsics.unaligned_store((^u32)(p[n - 4:]), 0)
		case n >= 2:
			intrinsics.unaligned_store((^u16)(p), 0)
			p[n - 1] = 0
		case:
			p[0] = 0
		}
	}
}

// Fast in-chunk bump allocation for positive `size`; returns the aligned pointer when the chunk has room, else nil.
bump_take_fast :: #force_inline proc "contextless" (b: ^$B, size, alignment: int) -> [^]u8 #no_bounds_check {
	if b.chunk == nil {
		return nil
	}
	base := uintptr(raw_data(b.chunk))
	ptr, u_at: uintptr
	if alignment <= 1 {
		u_at = uintptr(b.used)
		ptr = base + u_at
	} else {
		mask := uintptr(alignment - 1)
		ptr = (base + uintptr(b.used) + mask) &~ mask
		u_at = ptr - base
	}
	u_len := uintptr(len(b.chunk))
	if u_at <= u_len && uintptr(size) <= u_len - u_at {
		at := int(u_at)
		b.last, b.used = at, at + size
		return ([^]u8)(ptr)
	}
	return nil
}

// Returns a bump `runtime.Allocator` for `b` (embedding `Bump_Block`), refilling via cold `$grow`.
@(require_results)
bump_allocator :: proc "contextless" (b: ^$B, $grow: proc(b: ^B, size, align: int) -> ([]u8, runtime.Allocator_Error)) -> runtime.Allocator {
	p :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) #no_bounds_check {
		b := (^B)(data)
		if mode == .Alloc {
			when !kernel.NO_SIMD {
				if uint(size - 1) < 256 {
					if out := bump_take_fast(b, size, alignment); out != nil {
						bump_zero_small(out, size)
						return out[:size], nil
					}
				}
			}
		} else if mode == .Alloc_Non_Zeroed && size > 0 {
			if out := bump_take_fast(b, size, alignment); out != nil {
				return out[:size], nil
			}
		}
		return bump_slow(b, mode, size, alignment, old_memory, old_size, grow)
	}
	return {p, b}
}

@(private = "file", cold)
bump_slow :: #force_no_inline proc(b: ^$B, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, $grow: proc(b: ^B, size, align: int) -> ([]u8, runtime.Allocator_Error)) -> ([]u8, runtime.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		out, err := bump_take(b, size, alignment, grow)
		if err == nil && mode == .Alloc && size > 0 {
			runtime.mem_zero(raw_data(out), size)
		}
		return out, err
	case .Resize, .Resize_Non_Zeroed:
		if old_memory == nil {
			out, err := bump_take(b, size, alignment, grow)
			if err == nil && mode == .Resize && size > 0 {
				runtime.mem_zero(raw_data(out), size)
			}
			return out, err
		}
		if size <= 0 {
			return nil, nil
		}
		align := max(alignment, 1)
		old_p, buf_p := uintptr(old_memory), uintptr(raw_data(b.chunk))
		if b.chunk != nil && old_p >= buf_p && old_p - buf_p <= uintptr(len(b.chunk)) {
			at := int(old_p - buf_p)
			if at == b.last && (old_p & uintptr(align - 1)) == 0 && size <= len(b.chunk) - at {
				// The last allocation grows or shrinks where it is.
				b.used = at + size
				#no_bounds_check if mode == .Resize && size > old_size {
					z := max(old_size, 0)
					runtime.mem_zero(&b.chunk[at + z], size - z)
				}
				#no_bounds_check return b.chunk[at:at + size], nil
			}
		}
		if size <= old_size && (old_p & uintptr(align - 1)) == 0 {
			#no_bounds_check return ([^]u8)(old_memory)[:size], nil
		}
		out, err := bump_take(b, size, alignment, grow)
		if err != nil {
			return nil, err
		}
		n := min(max(old_size, 0), size)
		if n > 0 {
			runtime.mem_copy_non_overlapping(raw_data(out), old_memory, n)
		}
		#no_bounds_check if mode == .Resize && size > n {
			runtime.mem_zero(&out[n], size - n)
		}
		return out, nil
	case .Free, .Free_All:
		return nil, nil
	case .Query_Features:
		if set := (^runtime.Allocator_Mode_Set)(old_memory); set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free, .Free_All, .Query_Features}
		}
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

// Takes `size` bytes aligned to power-of-two `alignment` from `b`, refilling via `$grow` when full.
@(private = "file")
bump_take :: #force_inline proc(b: ^$B, size, alignment: int, $grow: proc(b: ^B, size, align: int) -> ([]u8, runtime.Allocator_Error)) -> ([]u8, runtime.Allocator_Error) #no_bounds_check {
	if size <= 0 {
		return nil, nil
	}
	if out := bump_take_fast(b, size, alignment); out != nil {
		return out[:size], nil
	}
	return grow(b, size, max(alignment, 1))
}

// Allocates a larger chunk for `b`, stashing the previous chunk in `outgrown` until the next batch.
@(private = "file", cold)
record_block_grow :: proc(b: ^Record_Block, size, align: int) -> ([]u8, runtime.Allocator_Error) {
	doubled := max(int) if len(b.chunk) > max(int) / 2 else 2 * len(b.chunk)
	grown := max(doubled, b.want, RECORD_CHUNK, size)
	data, err := runtime.mem_alloc_non_zeroed(grown, max(align, 64), b.backing)
	if err != nil || len(data) < size {
		if data != nil {
			runtime.mem_free_with_size(raw_data(data), len(data), b.backing)
		}
		return nil, err if err != nil else .Out_Of_Memory
	}
	if b.chunk != nil {
		if !b.borrowed {
			if _, err = append(&b.outgrown, b.chunk); err != nil {
				runtime.mem_free_with_size(raw_data(data), len(data), b.backing)
				return nil, err
			}
		}
		b.spent = max(int) if b.used > max(int) - b.spent else b.spent + b.used
	}
	b.chunk, b.last, b.used, b.want, b.borrowed = data, 0, size, 0, false
	// Guarded by `0 < size <= len(data)` checked above.
	#no_bounds_check return b.chunk[:size], nil
}
