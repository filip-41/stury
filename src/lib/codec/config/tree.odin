package config

import "base:intrinsics"
import "base:runtime"

// Shared tree primitives for configuration codecs (`toml`, `hcl`).

// 2-bit per-key Bloom mask for fast negative child-lookup filtering on small and medium containers.
// With `seed == 0`, output is bit-identical to HCL's streaming `key_bloom_bits_decoded`.
bloom_bits :: #force_inline proc "contextless" (name: string, seed: u64 = 0) -> u64 #no_bounds_check {
	n := len(name)
	p := raw_data(name)
	h: u64
	if n >= 4 {
		h = u64(intrinsics.unaligned_load((^u32)(p))) | (u64(intrinsics.unaligned_load((^u32)(p[n - 4:]))) << 32)
	} else if n > 0 {
		h = u64(p[0]) | (u64(p[n >> 1]) << 8) | (u64(p[n - 1]) << 16)
	}
	h = (h ~ u64(n) ~ seed) * 0x9e3779b97f4a7c15
	return (u64(1) << (h >> 58)) | (u64(1) << ((h >> 52) & 63))
}

// Word-at-a-time multiplicative hash of `(parent, name)`.
// With `seed == 0`, output is bit-identical to HCL's streaming `key_tag_decoded`.
name_hash :: #force_inline proc "contextless" (parent: u32, name: string, seed: u64 = 0) -> u64 #no_bounds_check {
	fold :: #force_inline proc "contextless" (x, y: u64) -> u64 {
		product := u128(x) * u128(y)
		return u64(product) ~ u64(product >> 64)
	}
	word :: #force_inline proc "contextless" (p: [^]u8, $T: typeid) -> u64 {
		return u64(intrinsics.unaligned_load((^T)(p)))
	}
	n := len(name)
	p := raw_data(name)
	h := (u64(parent) * 0x9e3779b97f4a7c15 + u64(n)) ~ seed
	a, b: u64
	switch {
	case n > 16:
		i := 0
		for ; n - i > 16; i += 16 {
			h = fold(word(p[i:], u64) ~ 0xa0761d6478bd642f, word(p[i + 8:], u64) ~ h)
		}
		a, b = word(p[n - 16:], u64), word(p[n - 8:], u64)
	case n >= 8:
		a, b = word(p, u64), word(p[n - 8:], u64)
	case n >= 4:
		a, b = word(p, u32), word(p[n - 4:], u32)
	case n > 0:
		a = u64(p[0]) << 16 | u64(p[n >> 1]) << 8 | u64(p[n - 1])
	}
	return fold(a ~ 0xe7037ed1a0b428db, b ~ h ~ 0x8ebc6af09c88c6e3)
}

// Doubles a hybrid inline/heap stack buffer, freeing partial/short allocations on error.
@(cold)
stack_grow :: #force_no_inline proc(data: ^[^]$T, capacity: ^int, heap: ^bool, count: int, alloc: runtime.Allocator) -> bool #no_bounds_check {
	new_cap := max(capacity^ * 2, 128)
	grown, err := make([]T, new_cap, alloc)
	if err != nil || len(grown) < new_cap {
		delete(grown, alloc)
		return false
	}
	intrinsics.mem_copy_non_overlapping(raw_data(grown), data^, count * size_of(T))
	if heap^ {
		delete(data^[:capacity^], alloc)
	}
	data^, capacity^, heap^ = raw_data(grown), new_cap, true
	return true
}

// Grows an open-addressing slice table (doubling length or starting at `init_slots`), freeing partial/short
// allocations on error and rehashing all non-empty slots with linear probing.
@(cold)
open_slot_grow :: #force_no_inline proc(
	table: ^[]$S,
	init_slots: int,
	alloc: runtime.Allocator,
	$slot_hash: proc "contextless" (s: S) -> u32,
	$slot_empty: proc "contextless" (s: S) -> bool,
) -> bool #no_bounds_check {
	old := table^
	size := 2 * len(old) if len(old) > 0 else init_slots
	grown, err := make([]S, size, alloc)
	if err != nil || len(grown) < size {
		delete(grown, alloc)
		return false
	}
	mask := size - 1
	for s in old {
		if !slot_empty(s) {
			i := int(slot_hash(s)) & mask
			for !slot_empty(grown[i]) {
				i = (i + 1) & mask
			}
			grown[i] = s
		}
	}
	delete(old, alloc)
	table^ = grown
	return true
}

// Doubles (or grows until load <= 3/4 for `indexed + need`) an open-addressed `(u64(tag) << 32) | u64(id + 1)` index.
@(cold)
tag_index_grow :: #force_no_inline proc(index: ^[]u64, indexed, need, init_slots: int, alloc: runtime.Allocator) -> bool #no_bounds_check {
	old := index^
	target := max(len(old) * 2, init_slots)
	for 4 * (indexed + need) > 3 * target {
		target *= 2
	}
	grown, err := make([]u64, target, alloc)
	if err != nil || len(grown) < target {
		delete(grown, alloc)
		return false
	}
	mask := target - 1
	for slot in old {
		if slot != 0 {
			i := int(u32(slot >> 32)) & mask
			for grown[i] != 0 {
				i = (i + 1) & mask
			}
			grown[i] = slot
		}
	}
	delete(old, alloc)
	index^ = grown
	return true
}

// Inserts `(tag, id)` into an open-addressed `[]u64` tag index, growing when load exceeds 3/4.
tag_index_put :: #force_inline proc(index: ^[]u64, indexed: ^int, id, tag: u32, init_slots: int, alloc: runtime.Allocator) -> bool #no_bounds_check {
	if len(index^) == 0 || 4 * (indexed^ + 1) > 3 * len(index^) {
		if !tag_index_grow(index, indexed^, 1, init_slots, alloc) {
			return false
		}
	}
	mask := len(index^) - 1
	i := int(tag) & mask
	for index^[i] != 0 {
		i = (i + 1) & mask
	}
	index^[i] = (u64(tag) << 32) | u64(id + 1)
	indexed^ += 1
	return true
}

// Hybrid inline/heap stack of walk frames (or wrapper around a persistent `[dynamic]F` for streaming pieces).
Frame_Stack :: struct($F: typeid) {
	data:  [^]F,
	len:   int,
	cap:   int,
	heap:  bool,
	dyn:   ^[dynamic]F,
	alloc: runtime.Allocator,
}

frame_stack_inline :: #force_inline proc "contextless" (buf: []$F, alloc: runtime.Allocator) -> Frame_Stack(F) {
	return {data = raw_data(buf), len = 0, cap = len(buf), alloc = alloc}
}

frame_stack_dyn :: #force_inline proc "contextless" (dyn: ^[dynamic]$F) -> Frame_Stack(F) {
	return {data = raw_data(dyn^), len = len(dyn^), cap = cap(dyn^), dyn = dyn}
}

frame_stack_sync_dyn :: #force_inline proc "contextless" (fs: ^Frame_Stack($F)) {
	if fs.dyn != nil {
		(^runtime.Raw_Dynamic_Array)(fs.dyn).len = fs.len
	}
}

frame_stack_destroy :: proc(fs: ^Frame_Stack($F)) {
	if fs.heap {
		delete(fs.data[:fs.cap], fs.alloc)
	}
}

frame_push :: #force_inline proc(fs: ^Frame_Stack($F), f: F) -> bool #no_bounds_check {
	if intrinsics.expect(fs.len < fs.cap, true) {
		fs.data[fs.len] = f
		fs.len += 1
		return true
	}
	return frame_push_grow(fs, f)
}

@(private = "file", cold)
frame_push_grow :: #force_no_inline proc(fs: ^Frame_Stack($F), f: F) -> bool #no_bounds_check {
	if fs.dyn != nil {
		(^runtime.Raw_Dynamic_Array)(fs.dyn).len = fs.len
		if n, err := append(fs.dyn, f); err != nil || n == 0 {
			return false
		}
		fs.data, fs.len, fs.cap = raw_data(fs.dyn^), len(fs.dyn^), cap(fs.dyn^)
		return true
	}
	if !stack_grow(&fs.data, &fs.cap, &fs.heap, fs.len, fs.alloc) {
		return false
	}
	fs.data[fs.len] = f
	fs.len += 1
	return true
}
