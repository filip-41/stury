package bstury

import "base:intrinsics"
import "base:runtime"

// Fast open-addressed string dictionary used during `.bstury` save (keys, repeated short strings,
// and columnar dictionary columns). Stores `{hash, id}` directly in slots so probing never chases
// `spans`/`bytes` on hash mismatch.

@(private)
Dict_Entry :: struct {
	lo: u32,
	n:  u32,
}

@(private)
Dict_Slot :: struct {
	hash: u32,
	id:   u32, // 0 = empty, else index + 1
}

@(private)
String_Dict :: struct {
	bytes:     [dynamic]u8,
	spans:     [dynamic]Dict_Entry,
	slots:     []Dict_Slot,
	mask:      u32,
	max_size:  u32,
	allocator: runtime.Allocator,
}

@(private)
dict_init :: proc(d: ^String_Dict, max_size: u32, init_cap: u32, allocator: runtime.Allocator) -> bool {
	cap_pow2 := u32(64)
	for cap_pow2 < init_cap && cap_pow2 < (1 << 24) {
		cap_pow2 <<= 1
	}
	slots, err := make([]Dict_Slot, int(cap_pow2), allocator)
	if err != nil {
		return false
	}
	d^ = String_Dict {
		bytes     = make([dynamic]u8, 0, int(cap_pow2) * 8, allocator),
		spans     = make([dynamic]Dict_Entry, 0, int(cap_pow2) / 2, allocator),
		slots     = slots,
		mask      = cap_pow2 - 1,
		max_size  = max_size,
		allocator = allocator,
	}
	return true
}

@(private)
dict_reset :: proc(d: ^String_Dict, max_size: u32) {
	clear(&d.bytes)
	clear(&d.spans)
	runtime.mem_zero(raw_data(d.slots), len(d.slots) * size_of(Dict_Slot))
	d.max_size = max_size
}

@(private)
dict_destroy :: proc(d: ^String_Dict) {
	delete(d.bytes)
	delete(d.spans)
	delete(d.slots, d.allocator)
	d^ = {}
}

@(private)
dict_str_hash :: #force_inline proc "contextless" (s: []u8) -> u32 #no_bounds_check {
	n := len(s)
	p := raw_data(s)
	h := u64(n) * 0x9E37_79B9_7F4A_7C15
	if n >= 8 {
		w0 := intrinsics.unaligned_load((^u64)(p))
		w1 := intrinsics.unaligned_load((^u64)(p[n - 8:]))
		h ~= w0 * 0xBF58_476D_1CE4_E5B9
		h ~= w1 * 0x94D0_49BB_1331_11EB
		if n > 16 {
			if n <= 24 {
				h = (h ~ intrinsics.unaligned_load((^u64)(p[8:]))) * 0x9E37_79B9_7F4A_7C15
			} else {
				for i := 8; i < n - 8; i += 8 {
					h = (h ~ intrinsics.unaligned_load((^u64)(p[i:]))) * 0x9E37_79B9_7F4A_7C15
				}
			}
		}
	} else if n >= 4 {
		w0 := u64(intrinsics.unaligned_load((^u32)(p)))
		w1 := u64(intrinsics.unaligned_load((^u32)(p[n - 4:])))
		h ~= (w0 | (w1 << 32)) * 0xBF58_476D_1CE4_E5B9
	} else if n > 0 {
		w := u64(p[0]) | (u64(p[n >> 1]) << 8) | (u64(p[n - 1]) << 16)
		h ~= w * 0xBF58_476D_1CE4_E5B9
	}
	h ~= h >> 33
	h *= 0xFF51_AFD7_ED55_8CCD
	h ~= h >> 33
	return u32(h)
}

@(private)
fast_bytes_eq :: #force_inline proc "contextless" (a, b: [^]u8, n: int) -> bool #no_bounds_check {
	if intrinsics.expect(n <= 32, true) {
		if n >= 16 {
			return intrinsics.unaligned_load((^u64)(a)) == intrinsics.unaligned_load((^u64)(b)) &&
				intrinsics.unaligned_load((^u64)(a[8:])) == intrinsics.unaligned_load((^u64)(b[8:])) &&
				intrinsics.unaligned_load((^u64)(a[n - 16:])) == intrinsics.unaligned_load((^u64)(b[n - 16:])) &&
				intrinsics.unaligned_load((^u64)(a[n - 8:])) == intrinsics.unaligned_load((^u64)(b[n - 8:]))
		}
		if n >= 8 {
			return intrinsics.unaligned_load((^u64)(a)) == intrinsics.unaligned_load((^u64)(b)) &&
				intrinsics.unaligned_load((^u64)(a[n - 8:])) == intrinsics.unaligned_load((^u64)(b[n - 8:]))
		}
		if n >= 4 {
			return intrinsics.unaligned_load((^u32)(a)) == intrinsics.unaligned_load((^u32)(b)) &&
				intrinsics.unaligned_load((^u32)(a[n - 4:])) == intrinsics.unaligned_load((^u32)(b[n - 4:]))
		}
		if n == 0 { return true }
		return a[0] == b[0] && a[n >> 1] == b[n >> 1] && a[n - 1] == b[n - 1]
	}
	return string(a[:n]) == string(b[:n])
}

@(private = "file", cold)
dict_grow :: #force_no_inline proc(d: ^String_Dict) -> bool #no_bounds_check {
	new_cap := u64(len(d.slots)) * 2
	if new_cap > (1 << 26) {
		return false
	}
	new_slots, err := make([]Dict_Slot, int(new_cap), d.allocator)
	if err != nil {
		return false
	}
	new_mask := u32(new_cap - 1)
	for s in d.slots {
		if s.id == 0 { continue }
		slot := s.hash & new_mask
		for new_slots[slot].id != 0 {
			slot = (slot + 1) & new_mask
		}
		new_slots[slot] = s
	}
	delete(d.slots, d.allocator)
	d.slots = new_slots
	d.mask = new_mask
	return true
}

// Interns `s` into `d`. Returns `(id, ok, oom)`. When `d` is at `max_size` and `s` is new, returns `ok = false`.
@(private)
dict_intern_hash :: #force_inline proc(d: ^String_Dict, s: []u8, h: u32) -> (id: u32, ok: bool, oom: bool) #no_bounds_check {
	n := len(s)
	p := raw_data(s)
	db := raw_data(d.bytes)
	slots := raw_data(d.slots)
	spans := raw_data(d.spans)
	mask := d.mask
	slot := h & mask
	for {
		cur := slots[slot]
		if cur.id == 0 {
			break
		}
		if cur.hash == h {
			ent := spans[cur.id - 1]
			if int(ent.n) == n && fast_bytes_eq(db[ent.lo:], p, n) {
				return cur.id - 1, true, false
			}
		}
		slot = (slot + 1) & mask
	}
	return dict_insert_slow(d, s, h, slot)
}

@(private = "file", cold)
dict_insert_slow :: #force_no_inline proc(d: ^String_Dict, s: []u8, h, slot_in: u32) -> (id: u32, ok: bool, oom: bool) #no_bounds_check {
	if u32(len(d.spans)) >= d.max_size || u64(len(d.bytes)) + u64(len(s)) > u64(max(u32)) {
		return 0, false, false
	}
	slot := slot_in
	if (len(d.spans) + 1) * 10 >= len(d.slots) * 7 {
		if !dict_grow(d) {
			return 0, false, true
		}
		slot = h & d.mask
		for d.slots[slot].id != 0 {
			slot = (slot + 1) & d.mask
		}
	}
	lo := u32(len(d.bytes))
	if !append_slice(&d.bytes, s) {
		return 0, false, true
	}
	new_id := u32(len(d.spans))
	if _, aerr := append(&d.spans, Dict_Entry{lo = lo, n = u32(len(s))}); aerr != nil {
		(^runtime.Raw_Dynamic_Array)(&d.bytes).len = int(lo)
		return 0, false, true
	}
	d.slots[slot] = {hash = h, id = new_id + 1}
	return new_id, true, false
}

@(private)
dict_intern :: #force_inline proc(d: ^String_Dict, s: []u8) -> (id: u32, ok: bool, oom: bool) {
	return dict_intern_hash(d, s, dict_str_hash(s))
}

// Encodes `d` into `STREAM_DICT` payload format: `[entry_count:u32][varint lens...][utf8 bytes...]`.
@(private)
dict_encode :: proc(d: ^String_Dict, out: ^[dynamic]u8) -> bool {
	if !append_u32(out, u32(len(d.spans))) {
		return false
	}
	for ent in d.spans {
		if !append_uvarint(out, u64(ent.n)) {
			return false
		}
	}
	return append_slice(out, d.bytes[:])
}
