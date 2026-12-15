package parquet

import "base:intrinsics"
import "base:runtime"

// Parquet RLE/Bit-Packed hybrid, deprecated BIT_PACKED, DELTA_BINARY_PACKED, and BYTE_STREAM_SPLIT codecs.

// Decodes `count` unsigned integers of `bit_width` bits (`0..=32`) from an RLE/Bit-Packed stream in `src` into `dst`.
@(private, require_results)
rle_decode :: proc "contextless" (dst: []u32, src: []u8, bit_width: u8) -> bool {
	_, ok := rle_decode_consumed(dst, src, bit_width)
	return ok
}

@(private, require_results)
rle_read_hdr :: #force_inline proc "contextless" (src_p: [^]u8, src_len: int, pos: ^int) -> (hdr: u64, ok: bool) #no_bounds_check {
	shift := uint(0)
	p := pos^
	for {
		if p >= src_len || shift >= 64 || (shift == 63 && src_p[p] > 1) {
			return 0, false
		}
		b := src_p[p]
		p += 1
		hdr |= u64(b & 0x7F) << shift
		if b & 0x80 == 0 {
			pos^ = p
			return hdr, true
		}
		shift += 7
	}
}

@(private, require_results)
rle_read_val :: #force_inline proc "contextless" (src_p: [^]u8, src_len: int, pos: ^int, byte_width: int) -> (val: u32, ok: bool) #no_bounds_check {
	p := pos^
	if byte_width > src_len - p {
		return 0, false
	}
	for k in 0 ..< byte_width {
		val |= u32(src_p[p + k]) << uint(8 * k)
	}
	pos^ = p + byte_width
	return val, true
}

@(private, require_results)
rle_decode_consumed :: proc "contextless" (dst: []u32, src: []u8, bit_width: u8) -> (consumed: int, ok: bool) #no_bounds_check {
	count := len(dst)
	if count == 0 {
		return 0, true
	}
	if bit_width == 0 {
		for i in 0 ..< count {
			dst[i] = 0
		}
		return 0, true
	}
	if bit_width > 32 {
		return 0, false
	}
	bw := uint(bit_width)
	mask := u64(0xFFFF_FFFF) if bw == 32 else (u64(1) << bw) - 1
	byte_width := int((bw + 7) >> 3)
	src_p := raw_data(src)
	src_len := len(src)

	pos := 0
	out := 0
	for out < count {
		hdr := rle_read_hdr(src_p, src_len, &pos) or_return
		if hdr & 1 == 0 {
			// RLE run: `hdr >> 1` repetitions of `byte_width` little-endian bytes.
			run_u64 := hdr >> 1
			if run_u64 == 0 {
				return 0, false
			}
			val := rle_read_val(src_p, src_len, &pos, byte_width) or_return
			take := int(min(run_u64, u64(count - out)))
			for i in 0 ..< take {
				dst[out + i] = val
			}
			out += take
		} else {
			// Bit-packed run: `(hdr >> 1) * 8` values packed LSB-first.
			groups_u64 := hdr >> 1
			if groups_u64 == 0 || groups_u64 > max(u64) / 8 {
				return 0, false
			}
			if groups_u64 > u64(src_len - pos) / u64(bw) {
				return 0, false
			}
			need_bytes := int(groups_u64 * u64(bw))
			total_vals_u64 := groups_u64 * 8
			take := int(min(total_vals_u64, u64(count - out)))
			bit_buf := u64(0)
			bits_in := uint(0)
			bp := pos
			bp_end := pos + need_bytes
			for i in 0 ..< take {
				for bits_in < bw {
					if bp >= bp_end {
						return 0, false
					}
					bit_buf |= u64(src_p[bp]) << bits_in
					bp += 1
					bits_in += 8
				}
				dst[out + i] = u32(bit_buf & mask)
				bit_buf >>= bw
				bits_in -= bw
			}
			out += take
			pos += need_bytes
		}
	}
	return pos, true
}

// Evaluates an RLE/Bit-Packed dictionary ID stream directly against `dict_pass`:
// RLE runs check `u32(val) < u32(len(dict_pass))` and `dict_pass[val]` once before
// expanding; bit-packed runs check `u32(id) < u32(len(dict_pass))` and apply `dict_pass`.
// Optionally skips storing `out_ids` when `out_ids == nil`.
@(private, require_results)
rle_filter_dict_stream :: proc "contextless" (
	count: int,
	src: []u8,
	bit_width: u8,
	dict_pass: []bool,
	out_pass: []bool,
	and_pass: bool,
	out_ids: []u32,
) -> (bad_rle: bool, bad_dict: bool) #no_bounds_check {
	if count == 0 {
		return false, false
	}
	d_len := u32(len(dict_pass))
	if d_len == 0 {
		return false, true
	}
	if bit_width == 0 {
		p := dict_pass[0]
		if out_pass != nil {
			if !and_pass {
				for i in 0 ..< count {
					out_pass[i] = p
				}
			} else if !p {
				for i in 0 ..< count {
					out_pass[i] = false
				}
			}
		}
		if out_ids != nil {
			for i in 0 ..< count {
				out_ids[i] = 0
			}
		}
		return false, false
	}
	if bit_width > 32 {
		return true, false
	}
	bw := uint(bit_width)
	mask := u64(0xFFFF_FFFF) if bw == 32 else (u64(1) << bw) - 1
	byte_width := int((bw + 7) >> 3)
	write_ids := out_ids != nil
	write_pass := out_pass != nil

	pos := 0
	out := 0
	src_p := raw_data(src)
	src_len := len(src)
	for out < count {
		hdr, hok := rle_read_hdr(src_p, src_len, &pos)
		if !hok {
			return true, false
		}
		if hdr & 1 == 0 {
			// RLE run: validate and check predicate ONCE before expanding `take` rows.
			run_u64 := hdr >> 1
			if run_u64 == 0 {
				return true, false
			}
			val, vok := rle_read_val(src_p, src_len, &pos, byte_width)
			if !vok {
				return true, false
			}
			if u32(val) >= d_len {
				return false, true
			}
			take := int(min(run_u64, u64(count - out)))
			if write_pass {
				p := dict_pass[val]
				if !and_pass {
					for i in 0 ..< take {
						out_pass[out + i] = p
					}
				} else if !p {
					for i in 0 ..< take {
						out_pass[out + i] = false
					}
				}
			}
			if write_ids {
				for i in 0 ..< take {
					out_ids[out + i] = val
				}
			}
			out += take
		} else {
			groups_u64 := hdr >> 1
			if groups_u64 == 0 || groups_u64 > max(u64) / 8 || groups_u64 > u64(src_len - pos) / u64(bw) {
				return true, false
			}
			need_bytes := int(groups_u64 * u64(bw))
			take := int(min(groups_u64 * 8, u64(count - out)))
			bit_buf := u64(0)
			bits_in := uint(0)
			bp := pos
			bp_end := pos + need_bytes
			for i in 0 ..< take {
				for bits_in < bw {
					if bp >= bp_end {
						return true, false
					}
					bit_buf |= u64(src_p[bp]) << bits_in
					bp += 1
					bits_in += 8
				}
				id := u32(bit_buf & mask)
				bit_buf >>= bw
				bits_in -= bw
				if id >= d_len {
					return false, true
				}
				if write_pass {
					if !and_pass {
						out_pass[out + i] = dict_pass[id]
					} else if !dict_pass[id] {
						out_pass[out + i] = false
					}
				}
				if write_ids {
					out_ids[out + i] = id
				}
			}
			out += take
			pos += need_bytes
		}
	}
	return false, false
}

// Decodes Parquet's deprecated `BIT_PACKED` (MSB-first) encoding for definition/repetition levels.
@(private, require_results)
bit_packed_decode :: proc "contextless" (dst: []u32, src: []u8, bit_width: u8) -> (consumed: int, ok: bool) #no_bounds_check {
	count := len(dst)
	if count == 0 || bit_width == 0 {
		for i in 0 ..< count {
			dst[i] = 0
		}
		return 0, true
	}
	if bit_width > 32 {
		return 0, false
	}
	bw := u64(bit_width)
	total_bits := u64(count) * bw
	need_bytes_u64 := (total_bits + 7) >> 3
	if need_bytes_u64 > u64(len(src)) {
		return 0, false
	}
	need_bytes := int(need_bytes_u64)
	bit_pos := u64(0)
	for i in 0 ..< count {
		val := u32(0)
		for _ in u64(0) ..< bw {
			byte_idx := int(bit_pos >> 3)
			bit_in_byte := uint(7 - (bit_pos & 7))
			val = (val << 1) | u32((src[byte_idx] >> bit_in_byte) & 1)
			bit_pos += 1
		}
		dst[i] = val
	}
	return need_bytes, true
}

// Encodes `vals` with `bit_width` bits (`0..=32`) using Parquet's RLE/Bit-Packed hybrid format into `out`.
// Precondition: every `vals[i] < (1 << bit_width)` (no masking is applied during packing).
@(private, require_results)
rle_encode :: proc(out: ^[dynamic]u8, vals: []u32, bit_width: u8) -> runtime.Allocator_Error #no_bounds_check {
	if bit_width > 32 {
		return .Invalid_Argument
	}
	n := len(vals)
	if n == 0 || bit_width == 0 {
		return nil
	}
	bw := uint(bit_width)
	byte_width := int((bw + 7) >> 3)
	// Reserve an upper bound once so the loop writes directly without `append`.
	// Per 8-value group: bit-packed emits at most `1 + bw` bytes (`groups <= 63` => 1-byte header), RLE at most 14 bytes.
	groups_max := int((u64(n) + 7) >> 3)
	max_per_group := max(1 + int(bw), 14)
	if groups_max > (max(int) - 16 - len(out^)) / max_per_group {
		return .Out_Of_Memory
	}
	worst := len(out^) + groups_max * max_per_group + 16
	if worst > cap(out^) {
		grow := max(worst, cap(out^) * 2) if cap(out^) <= max(int) / 2 else worst
		non_zero_reserve(out, grow) or_return
	}

	dst := raw_data(out^)
	w := len(out^)
	vp := raw_data(vals)

	i := 0
	for i < n {
		v0 := vp[i]
		run := 1
		for i + run < n && vp[i + run] == v0 {
			run += 1
		}
		if run >= 8 {
			u := u64(run) << 1
			for {
				b := u8(u & 0x7F)
				u >>= 7
				if u != 0 {
					dst[w] = b | 0x80
					w += 1
				} else {
					dst[w] = b
					w += 1
					break
				}
			}
			for k in 0 ..< byte_width {
				dst[w] = u8((v0 >> uint(8 * k)) & 0xFF)
				w += 1
			}
			i += run
			continue
		}

		start := i
		groups := 0
		for i < n && groups < 63 {
			if groups > 0 {
				pv := vp[i]
				prun := 1
				for prun < 8 && i + prun < n && vp[i + prun] == pv {
					prun += 1
				}
				if prun >= 8 {
					break
				}
			}
			i = min(i + 8, n)
			groups += 1
		}
		// `groups` is in `1..=63`, so `(groups << 1) | 1` always fits in a single varint byte (`<= 127`).
		dst[w] = u8((groups << 1) | 1)
		w += 1

		bit_buf := u64(0)
		bits_in := uint(0)
		total_slots := groups * 8
		full_slots := min(total_slots, n - start)
		for k in 0 ..< full_slots {
			bit_buf |= u64(vp[start + k]) << bits_in
			bits_in += bw
			for bits_in >= 8 {
				dst[w] = u8(bit_buf & 0xFF)
				w += 1
				bit_buf >>= 8
				bits_in -= 8
			}
		}
		for k := full_slots; k < total_slots; k += 1 {
			bits_in += bw
			for bits_in >= 8 {
				dst[w] = u8(bit_buf & 0xFF)
				w += 1
				bit_buf >>= 8
				bits_in -= 8
			}
		}
		if bits_in > 0 {
			dst[w] = u8(bit_buf & 0xFF)
			w += 1
		}
	}
	non_zero_resize(out, w) or_return
	return nil
}

@(private, require_results)
bit_width_for :: proc "contextless" (max_val: u32) -> u8 {
	if max_val == 0 {
		return 0
	}
	return u8(32 - intrinsics.count_leading_zeros(max_val))
}

// Bit width for `RLE_DICTIONARY` indices. A single-entry dictionary still needs one bit: readers
// (DuckDB, Arrow) reject a zero-width index stream, which carries no RLE/bit-packed payload.
@(private, require_results)
dict_index_bit_width :: proc "contextless" (ndict: int) -> u8 {
	return max(bit_width_for(u32(max(ndict - 1, 0))), u8(1))
}

@(private, require_results)
bit_width_for_u64 :: proc "contextless" (max_val: u64) -> u8 {
	if max_val == 0 {
		return 0
	}
	return u8(64 - intrinsics.count_leading_zeros(max_val))
}

@(private = "file", require_results)
write_uleb128 :: proc(out: ^[dynamic]u8, v: u64) -> runtime.Allocator_Error {
	u := v
	for {
		b := u8(u & 0x7F)
		u >>= 7
		if u != 0 {
			append(out, b | 0x80) or_return
		} else {
			append(out, b) or_return
			return nil
		}
	}
}

@(private = "file", require_results)
write_zigzag_i64 :: proc(out: ^[dynamic]u8, v: i64) -> runtime.Allocator_Error {
	u := (u64(v) << 1) ~ u64(v >> 63)
	return write_uleb128(out, u)
}

// Encodes `vals` into Parquet `DELTA_BINARY_PACKED` format into `out` (block_size=128, miniblocks=4, 32 vals/miniblock).
// For `INT32`, callers pass `is_32 = true` (deltas wrap in 32-bit two's complement).
@(private, require_results)
delta_binary_packed_encode :: proc(
	out: ^[dynamic]u8,
	vals: []i64,
	is_32: bool,
) -> runtime.Allocator_Error #no_bounds_check {
	BLOCK_SIZE      :: 128
	MINIBLOCKS      :: 4
	VALS_PER_MB     :: BLOCK_SIZE / MINIBLOCKS // 32

	n := len(vals)
	write_uleb128(out, BLOCK_SIZE) or_return
	write_uleb128(out, MINIBLOCKS) or_return
	write_uleb128(out, u64(n)) or_return
	if n == 0 {
		write_zigzag_i64(out, 0) or_return
		return nil
	}
	first := i64(i32(vals[0])) if is_32 else vals[0]
	write_zigzag_i64(out, first) or_return
	if n == 1 {
		return nil
	}

	deltas: [BLOCK_SIZE]i64 = ---
	rels: [BLOCK_SIZE]u64 = ---
	bws: [MINIBLOCKS]u8 = ---

	pos := 1
	prev := first
	for pos < n {
		cnt := min(BLOCK_SIZE, n - pos)
		min_delta := max(i64)
		for k in 0 ..< cnt {
			cur := i64(i32(vals[pos + k])) if is_32 else vals[pos + k]
			d: i64
			if is_32 {
				d = i64(i32(u32(cur) - u32(prev)))
			} else {
				d = i64(u64(cur) - u64(prev))
			}
			deltas[k] = d
			if d < min_delta {
				min_delta = d
			}
			prev = cur
		}
		for k in 0 ..< cnt {
			if is_32 {
				rels[k] = u64(u32(deltas[k]) - u32(min_delta))
			} else {
				rels[k] = u64(deltas[k]) - u64(min_delta)
			}
		}
		for k in cnt ..< BLOCK_SIZE {
			rels[k] = 0
		}

		active_mbs := (cnt + VALS_PER_MB - 1) / VALS_PER_MB
		for m in 0 ..< MINIBLOCKS {
			if m >= active_mbs {
				bws[m] = 0
				continue
			}
			lo := m * VALS_PER_MB
			hi := min(lo + VALS_PER_MB, cnt)
			max_rel := u64(0)
			for k in lo ..< hi {
				if rels[k] > max_rel {
					max_rel = rels[k]
				}
			}
			bws[m] = bit_width_for_u64(max_rel)
		}

		write_zigzag_i64(out, min_delta) or_return
		append(out, ..bws[:]) or_return

		for m in 0 ..< active_mbs {
			bw := uint(bws[m])
			if bw == 0 {
				continue
			}
			mb_bytes := (VALS_PER_MB >> 3) * int(bw) // 4 * bw
			base := len(out^)
			if mb_bytes > max(int) - base {
				return .Out_Of_Memory
			}
			if base + mb_bytes > cap(out^) {
				grow := max(base + mb_bytes, cap(out^) * 2) if cap(out^) <= max(int) / 2 else base + mb_bytes
				non_zero_reserve(out, grow) or_return
			}
			non_zero_resize(out, base + mb_bytes) or_return
			dst := raw_data(out^)[base:]
			w := 0
			lo := m * VALS_PER_MB

			if bw <= 56 {
				bit_buf := u64(0)
				bits_in := uint(0)
				for k in 0 ..< VALS_PER_MB {
					bit_buf |= rels[lo + k] << bits_in
					bits_in += bw
					for bits_in >= 8 {
						dst[w] = u8(bit_buf & 0xFF)
						w += 1
						bit_buf >>= 8
						bits_in -= 8
					}
				}
			} else {
				// 57..64 bits: emit in two chunks (low 32 bits, then remaining high bits) to avoid >=64-bit shift.
				bit_buf := u64(0)
				bits_in := uint(0)
				hi_bw := bw - 32
				for k in 0 ..< VALS_PER_MB {
					v := rels[lo + k]
					bit_buf |= (v & 0xFFFF_FFFF) << bits_in
					bits_in += 32
					for bits_in >= 8 {
						dst[w] = u8(bit_buf & 0xFF)
						w += 1
						bit_buf >>= 8
						bits_in -= 8
					}
					bit_buf |= (v >> 32) << bits_in
					bits_in += hi_bw
					for bits_in >= 8 {
						dst[w] = u8(bit_buf & 0xFF)
						w += 1
						bit_buf >>= 8
						bits_in -= 8
					}
				}
			}
		}
		pos += cnt
	}
	return nil
}

@(private = "file", require_results)
read_uleb128 :: proc "contextless" (src: []u8, pos: ^int) -> (v: u64, ok: bool) {
	tr := Thrift_Reader{buf = src, pos = pos^}
	v, ok = tr_uvarint(&tr)
	if ok {
		pos^ = tr.pos
	}
	return
}

@(private = "file", require_results)
read_zigzag_i64 :: proc "contextless" (src: []u8, pos: ^int) -> (v: i64, ok: bool) {
	u := read_uleb128(src, pos) or_return
	return zigzag_decode_64(u), true
}

// Decodes `len(dst)` signed 64-bit values from a Parquet `DELTA_BINARY_PACKED` stream.
// For `INT32`, callers pass `is_32 = true` (deltas wrap in 32-bit two's complement).
// Returns bytes consumed from `src` so `DELTA_LENGTH_BYTE_ARRAY` can read the remaining payload bytes.
@(private, require_results)
delta_binary_packed_decode :: proc "contextless" (
	dst: []i64,
	src: []u8,
	is_32: bool,
) -> (consumed: int, ok: bool) #no_bounds_check {
	pos := 0
	block_size := read_uleb128(src, &pos) or_return
	miniblocks_per_block := read_uleb128(src, &pos) or_return
	total_count := read_uleb128(src, &pos) or_return
	first_val := read_zigzag_i64(src, &pos) or_return

	if block_size == 0 || (block_size & 127) != 0 || miniblocks_per_block == 0 || miniblocks_per_block > block_size {
		return 0, false
	}
	if block_size % miniblocks_per_block != 0 {
		return 0, false
	}
	vals_per_mb := block_size / miniblocks_per_block
	if vals_per_mb == 0 || (vals_per_mb & 31) != 0 {
		return 0, false
	}
	if total_count != u64(len(dst)) {
		return 0, false
	}
	if len(dst) == 0 {
		return pos, true
	}

	max_bw := u8(32) if is_32 else u8(64)
	cur := i64(i32(first_val)) if is_32 else first_val
	dst[0] = cur
	out := 1

	for out < len(dst) {
		min_delta := read_zigzag_i64(src, &pos) or_return
		if miniblocks_per_block > u64(len(src) - pos) {
			return 0, false
		}
		bw_start := pos
		pos += int(miniblocks_per_block)

		for m in 0 ..< int(miniblocks_per_block) {
			if out >= len(dst) {
				break
			}
			bw := src[bw_start + m]
			if bw > max_bw {
				return 0, false
			}
			if bw > 0 && (vals_per_mb >> 3) > u64(len(src) - pos) / u64(bw) {
				return 0, false
			}
			mb_bytes := int((vals_per_mb >> 3) * u64(bw))
			take := int(min(vals_per_mb, u64(len(dst) - out)))
			if bw == 0 {
				for _ in 0 ..< take {
					if is_32 {
						cur = i64(i32(u32(cur) + u32(min_delta)))
					} else {
						cur = i64(u64(cur) + u64(min_delta))
					}
					dst[out] = cur
					out += 1
				}
			} else {
				mask := ~u64(0) if bw == 64 else (u64(1) << uint(bw)) - 1
				bp := pos
				bp_end := pos + mb_bytes
				bit_buf := u64(0)
				bits_in := uint(0)
				bw_u := uint(bw)
				for _ in 0 ..< take {
					delta: u64
					if bw_u <= 56 {
						for bits_in < bw_u {
							if bp >= bp_end { return 0, false }
							bit_buf |= u64(src[bp]) << bits_in
							bp += 1
							bits_in += 8
						}
						delta = bit_buf & mask
						bit_buf >>= bw_u
						bits_in -= bw_u
					} else {
						// 57..64 bits: read in two pieces to avoid >64-bit shift.
						rem := bw_u
						got := uint(0)
						val := u64(0)
						for rem > 0 {
							if bits_in == 0 {
								if bp >= bp_end { return 0, false }
								bit_buf = u64(src[bp])
								bp += 1
								bits_in = 8
							}
							take_b := min(rem, bits_in)
							tmask := (u64(1) << take_b) - 1
							val |= (bit_buf & tmask) << got
							bit_buf >>= take_b
							bits_in -= take_b
							got += take_b
							rem -= take_b
						}
						delta = val
					}
					if is_32 {
						cur = i64(i32(u32(cur) + u32(min_delta) + u32(delta)))
					} else {
						cur = i64(u64(cur) + u64(min_delta) + delta)
					}
					dst[out] = cur
					out += 1
				}
			}
			pos += mb_bytes
		}
	}
	return pos, true
}

// Untangles `width` contiguous byte streams of length `count` from `src` into `count`
// contiguous `width`-byte little-endian values in `dst`.
@(private, require_results)
byte_stream_split_decode :: proc "contextless" (dst: []u8, src: []u8, count, width: int) -> bool #no_bounds_check {
	if count < 0 || width <= 0 {
		return false
	}
	if count == 0 {
		return true
	}
	if u64(count) > u64(len(src)) / u64(width) || u64(count) > u64(len(dst)) / u64(width) {
		return false
	}
	switch width {
	case 4:
		s0 := raw_data(src)
		s1 := s0[count:]
		s2 := s1[count:]
		s3 := s2[count:]
		d := raw_data(dst)
		for i in 0 ..< count {
			j := i * 4
			d[j + 0] = s0[i]
			d[j + 1] = s1[i]
			d[j + 2] = s2[i]
			d[j + 3] = s3[i]
		}
	case 8:
		s0 := raw_data(src)
		s1 := s0[count:]
		s2 := s1[count:]
		s3 := s2[count:]
		s4 := s3[count:]
		s5 := s4[count:]
		s6 := s5[count:]
		s7 := s6[count:]
		d := raw_data(dst)
		for i in 0 ..< count {
			j := i * 8
			d[j + 0] = s0[i]
			d[j + 1] = s1[i]
			d[j + 2] = s2[i]
			d[j + 3] = s3[i]
			d[j + 4] = s4[i]
			d[j + 5] = s5[i]
			d[j + 6] = s6[i]
			d[j + 7] = s7[i]
		}
	case:
		d := raw_data(dst)
		s := raw_data(src)
		for b in 0 ..< width {
			sb := s[b * count:]
			for i in 0 ..< count {
				d[i * width + b] = sb[i]
			}
		}
	}
	return true
}
