#+vet !unused-imports
package parquet

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"

// Parquet RLE/Bit-Packed hybrid, deprecated BIT_PACKED, DELTA_BINARY_PACKED, and BYTE_STREAM_SPLIT codecs.

// Decodes `count` unsigned integers of `bit_width` bits (`0..=32`) from an RLE/Bit-Packed stream in `src` into `dst`.
@(private, require_results)
rle_decode :: proc "contextless" (dst: []u32, src: []u8, bit_width: u8) -> bool {
	_, ok := rle_decode_consumed(dst, src, bit_width)
	return ok
}

@(private = "file", require_results)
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
bit_unpack_next :: #force_inline proc "contextless" (
	src_p: [^]u8,
	bp: ^int,
	bp_end: int,
	bit_buf: ^u64,
	bits_in: ^uint,
	bw: uint,
	mask: u64,
) -> (val: u64, ok: bool) #no_bounds_check {
	for bits_in^ < bw {
		if bp^ >= bp_end { return 0, false }
		bit_buf^ |= u64(src_p[bp^]) << bits_in^
		bp^ += 1
		bits_in^ += 8
	}
	val = bit_buf^ & mask
	bit_buf^ >>= bw
	bits_in^ -= bw
	return val, true
}

@(private = "file")
bit_pack_put :: #force_inline proc "contextless" (
	dst: [^]u8,
	w: ^int,
	bit_buf: ^u64,
	bits_in: ^uint,
	val: u64,
	bw: uint,
) #no_bounds_check {
	bit_buf^ |= val << bits_in^
	bits_in^ += bw
	for bits_in^ >= 8 {
		dst[w^] = u8(bit_buf^ & 0xFF)
		w^ += 1
		bit_buf^ >>= 8
		bits_in^ -= 8
	}
}

@(private, require_results)
rle_next_run :: #force_inline proc "contextless" (
	src: []u8,
	pos: ^int,
	rem: int,
	bw: uint,
	mask: u64,
	byte_width: int,
) -> (is_rle: bool, take: int, val: u32, bp_start: int, bp_end: int, ok: bool) #no_bounds_check {
	hdr := kernel.read_uvarint(src, pos) or_return
	if hdr & 1 == 0 {
		run_u64 := hdr >> 1
		if run_u64 == 0 { return }
		v := rle_read_val(raw_data(src), len(src), pos, byte_width) or_return
		if u64(v) > mask { return }
		return true, int(min(run_u64, u64(rem))), v, 0, 0, true
	}
	groups_u64 := hdr >> 1
	if groups_u64 == 0 || groups_u64 > max(u64) / 8 || groups_u64 > u64(len(src) - pos^) / u64(bw) {
		return
	}
	need_bytes := int(groups_u64 * u64(bw))
	bp_start = pos^
	bp_end = bp_start + need_bytes
	pos^ = bp_end
	return false, int(min(groups_u64 * 8, u64(rem))), 0, bp_start, bp_end, true
}

@(private = "file")
FLOOR_TIER :: kernel.Tier.V2 when ODIN_ARCH == .amd64 else kernel.Tier.Base

// Unpacks 8 values of width `bw` (`1..=32`) from `src_p[bp:bp_end]` into `dst[0..7]`.
// Caller guarantees `bp + int(bw) <= bp_end`.
@(private, require_results)
unpack_bits_8_u32 :: #force_inline proc "contextless" (
	dst: [^]u32,
	src_p: [^]u8,
	bp: int,
	bp_end: int,
	bw: uint,
	mask: u64,
) -> (ok: bool) #no_bounds_check {
	V :: #simd[16]u8
	IDX0_U32 :: V{0, 0x80, 0x80, 0x80, 1, 0x80, 0x80, 0x80, 2, 0x80, 0x80, 0x80, 3, 0x80, 0x80, 0x80}
	IDX1_U32 :: V{4, 0x80, 0x80, 0x80, 5, 0x80, 0x80, 0x80, 6, 0x80, 0x80, 0x80, 7, 0x80, 0x80, 0x80}
	switch bw {
	case 1:
		b := src_p[bp]
		when !kernel.NO_SIMD {
			masks := V{1, 2, 4, 8, 16, 32, 64, 128, 0, 0, 0, 0, 0, 0, 0, 0}
			bits := simd.bit_and(simd.lanes_ne(simd.bit_and(V(b), masks), V(0)), V(1))
			v0 := kernel.lookup16(FLOOR_TIER, bits, IDX0_U32)
			v1 := kernel.lookup16(FLOOR_TIER, bits, IDX1_U32)
			kernel.store16(([^]u8)(dst), v0)
			kernel.store16(([^]u8)(dst[4:]), v1)
		} else {
			#unroll for k in 0 ..< 8 {
				dst[k] = u32((b >> uint(k)) & 1)
			}
		}
		return true
	case 2:
		b0 := src_p[bp]
		b1 := src_p[bp + 1]
		when !kernel.NO_SIMD {
			// Two bytes -> four 4-bit nibbles -> two 2-bit values per nibble via lookup16.
			LUT_LO :: V{0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3}
			LUT_HI :: V{0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3}
			nibs := V{b0 & 0x0F, b0 >> 4, b1 & 0x0F, b1 >> 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
			lo := kernel.lookup16(FLOOR_TIER, LUT_LO, nibs)
			hi := kernel.lookup16(FLOOR_TIER, LUT_HI, nibs)
			vals := simd.shuffle(lo, hi, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23)
			kernel.store16(([^]u8)(dst), kernel.lookup16(FLOOR_TIER, vals, IDX0_U32))
			kernel.store16(([^]u8)(dst[4:]), kernel.lookup16(FLOOR_TIER, vals, IDX1_U32))
		} else {
			#unroll for k in 0 ..< 4 { dst[k] = u32((b0 >> uint(k * 2)) & 3) }
			#unroll for k in 0 ..< 4 { dst[4 + k] = u32((b1 >> uint(k * 2)) & 3) }
		}
		return true
	case 4:
		when !kernel.NO_SIMD {
			w4 := u32(intrinsics.unaligned_load((^u32le)(src_p[bp:])))
			v := transmute(V)[4]u32{w4, 0, 0, 0}
			lo := simd.bit_and(v, V(0x0F))
			hi := simd.bit_and(simd.shr(v, V(4)), V(0x0F))
			nib := simd.shuffle(lo, hi, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23)
			kernel.store16(([^]u8)(dst), kernel.lookup16(FLOOR_TIER, nib, IDX0_U32))
			kernel.store16(([^]u8)(dst[4:]), kernel.lookup16(FLOOR_TIER, nib, IDX1_U32))
		} else {
			#unroll for k in 0 ..< 4 {
				b := src_p[bp + k]
				dst[k * 2] = u32(b & 0x0F)
				dst[k * 2 + 1] = u32(b >> 4)
			}
		}
		return true
	case 8:
		when !kernel.NO_SIMD {
			w8 := u64(intrinsics.unaligned_load((^u64le)(src_p[bp:])))
			v := transmute(V)[2]u64{w8, 0}
			kernel.store16(([^]u8)(dst), kernel.lookup16(FLOOR_TIER, v, IDX0_U32))
			kernel.store16(([^]u8)(dst[4:]), kernel.lookup16(FLOOR_TIER, v, IDX1_U32))
		} else {
			#unroll for k in 0 ..< 8 { dst[k] = u32(src_p[bp + k]) }
		}
		return true
	case 16:
		when !kernel.NO_SIMD {
			v := kernel.load16(src_p[bp:])
			idx0 := V{0, 1, 0x80, 0x80, 2, 3, 0x80, 0x80, 4, 5, 0x80, 0x80, 6, 7, 0x80, 0x80}
			idx1 := V{8, 9, 0x80, 0x80, 10, 11, 0x80, 0x80, 12, 13, 0x80, 0x80, 14, 15, 0x80, 0x80}
			kernel.store16(([^]u8)(dst), kernel.lookup16(FLOOR_TIER, v, idx0))
			kernel.store16(([^]u8)(dst[4:]), kernel.lookup16(FLOOR_TIER, v, idx1))
		} else {
			#unroll for k in 0 ..< 8 {
				dst[k] = u32(u16(intrinsics.unaligned_load((^u16le)(src_p[bp + k * 2:]))))
			}
		}
		return true
	case 32:
		intrinsics.mem_copy_non_overlapping(dst, src_p[bp:], 32)
		return true
	case:
		return unpack_bits_8_swar(u32, dst, src_p, bp, bp_end, bw, mask)
	}
}

@(private = "file", require_results)
unpack_bits_8_swar :: #force_inline proc "contextless" (
	$T: typeid,
	dst: [^]T,
	src_p: [^]u8,
	bp: int,
	bp_end: int,
	bw: uint,
	mask: u64,
) -> (ok: bool) #no_bounds_check {
	if bw <= 8 {
		w: u64
		if bp_end - bp >= 8 {
			w = u64(intrinsics.unaligned_load((^u64le)(src_p[bp:])))
		} else {
			for k in 0 ..< int(bw) {
				w |= u64(src_p[bp + k]) << uint(k * 8)
			}
		}
		#unroll for k in 0 ..< 8 {
			dst[k] = T((w >> uint(u64(k) * u64(bw))) & mask)
		}
		return true
	}
	if bp_end - bp >= int(bw) + 8 {
		when T == u32 { m := u32(mask) }
		#unroll for k in 0 ..< 8 {
			bit_pos := uint(k) * bw
			w := u64(intrinsics.unaligned_load((^u64le)(src_p[bp + int(bit_pos >> 3):])))
			when T == u32 {
				dst[k] = u32(w >> (bit_pos & 7)) & m
			} else {
				dst[k] = (w >> (bit_pos & 7)) & mask
			}
		}
		return true
	}
	b := bp
	bit_buf := u64(0)
	bits_in := uint(0)
	for k in 0 ..< 8 {
		v := bit_unpack_next(src_p, &b, bp_end, &bit_buf, &bits_in, bw, mask) or_return
		dst[k] = T(v)
	}
	return true
}

@(private = "file", require_results)
unpack_bits_8_u64 :: #force_inline proc "contextless" (
	dst: [^]u64,
	src_p: [^]u8,
	bp: int,
	bp_end: int,
	bw: uint,
	mask: u64,
) -> (ok: bool) #no_bounds_check {
	return unpack_bits_8_swar(u64, dst, src_p, bp, bp_end, bw, mask)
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
	dst_p := raw_data(dst)

	pos := 0
	out := 0
	for out < count {
		is_rle, take, val, bp, bp_end, rok := rle_next_run(src, &pos, count - out, bw, mask, byte_width)
		if !rok { return 0, false }
		if is_rle {
			for i in 0 ..< take {
				dst_p[out + i] = val
			}
		} else {
			i := 0
			for i + 8 <= take {
				if !unpack_bits_8_u32(dst_p[out + i:], src_p, bp, bp_end, bw, mask) {
					return 0, false
				}
				bp += int(bw)
				i += 8
			}
			if i < take {
				bit_buf := u64(0)
				bits_in := uint(0)
				for ; i < take; i += 1 {
					v := bit_unpack_next(src_p, &bp, bp_end, &bit_buf, &bits_in, bw, mask) or_return
					dst_p[out + i] = u32(v)
				}
			}
		}
		out += take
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
) -> (consumed: int, bad_rle: bool, bad_dict: bool) #no_bounds_check {
	if count == 0 {
		return 0, false, false
	}
	d_len := u32(len(dict_pass))
	if d_len == 0 {
		return 0, false, true
	}
	if bit_width == 0 {
		p := dict_pass[0]
		if !and_pass {
			for i in 0 ..< count {
				out_pass[i] = p
			}
		} else if !p {
			for i in 0 ..< count {
				out_pass[i] = false
			}
		}
		if out_ids != nil {
			for i in 0 ..< count {
				out_ids[i] = 0
			}
		}
		return 0, false, false
	}
	if bit_width > 32 {
		return 0, true, false
	}
	bw := uint(bit_width)
	mask := u64(0xFFFF_FFFF) if bw == 32 else (u64(1) << bw) - 1
	byte_width := int((bw + 7) >> 3)
	write_ids := out_ids != nil

	pos := 0
	out := 0
	src_p := raw_data(src)
	tmp: [8]u32 = ---
	for out < count {
		is_rle, take, val, bp, bp_end, rok := rle_next_run(src, &pos, count - out, bw, mask, byte_width)
		if !rok { return 0, true, false }
		if is_rle {
			if u32(val) >= d_len { return 0, false, true }
			p := dict_pass[val]
			if !and_pass {
				for i in 0 ..< take { out_pass[out + i] = p }
			} else if !p {
				for i in 0 ..< take { out_pass[out + i] = false }
			}
			if write_ids {
				for i in 0 ..< take { out_ids[out + i] = val }
			}
		} else {
			i := 0
			for i + 8 <= take {
				if !unpack_bits_8_u32(raw_data(tmp[:]), src_p, bp, bp_end, bw, mask) {
					return 0, true, false
				}
				#unroll for k in 0 ..< 8 {
					id := tmp[k]
					if id >= d_len { return 0, false, true }
					if !and_pass {
						out_pass[out + i + k] = dict_pass[id]
					} else if !dict_pass[id] {
						out_pass[out + i + k] = false
					}
					if write_ids { out_ids[out + i + k] = id }
				}
				bp += int(bw)
				i += 8
			}
			if i < take {
				bit_buf := u64(0)
				bits_in := uint(0)
				for ; i < take; i += 1 {
					v, vok := bit_unpack_next(src_p, &bp, bp_end, &bit_buf, &bits_in, bw, mask)
					if !vok { return 0, true, false }
					id := u32(v)
					if id >= d_len { return 0, false, true }
					if !and_pass {
						out_pass[out + i] = dict_pass[id]
					} else if !dict_pass[id] {
						out_pass[out + i] = false
					}
					if write_ids { out_ids[out + i] = id }
				}
			}
		}
		out += take
	}
	return pos, false, false
}

// Validates a Boolean RLE/Bit-Packed stream (`bit_width = 1`) without allocating.
@(private, require_results)
rle_validate_bool :: proc "contextless" (count: int, src: []u8) -> (consumed: int, ok: bool) #no_bounds_check {
	pos := 0
	out := 0
	for out < count {
		_, take, _, _, _, rok := rle_next_run(src, &pos, count - out, 1, 1, 1)
		if !rok { return 0, false }
		out += take
	}
	return pos, true
}

// Decodes Parquet's deprecated `BIT_PACKED` (MSB-first) encoding for definition/repetition levels.
@(private, require_results)
bit_packed_decode :: proc "contextless" (dst: []u32, src: []u8, bit_width: u8) -> (consumed: int, ok: bool) #no_bounds_check {
	count := len(dst)
	if bit_width > 32 {
		return 0, false
	}
	if count == 0 || bit_width == 0 {
		for i in 0 ..< count {
			dst[i] = 0
		}
		return 0, true
	}
	bw := u64(bit_width)
	if u64(count) > (max(u64) - 7) / bw {
		return 0, false
	}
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

// Reserves space for `extra` more bytes with geometric growth (clamped to `max_cap` when non-zero).
@(private, require_results)
ensure_reserve :: proc(out: ^[dynamic]u8, extra: int, max_cap: u64 = 0) -> runtime.Allocator_Error {
	base := len(out^)
	if extra > max(int) - base {
		return .Out_Of_Memory
	}
	want := base + extra
	if want > cap(out^) {
		grow := max(want, cap(out^) * 2) if cap(out^) <= max(int) / 2 else want
		if max_cap > 0 && u64(grow) > max_cap {
			grow = want
		}
		non_zero_reserve(out, grow) or_return
	}
	return nil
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
	if groups_max > (max(int) - 16) / max_per_group {
		return .Out_Of_Memory
	}
	ensure_reserve(out, groups_max * max_per_group + 16) or_return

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
			w += kernel.write_uvarint_raw(dst[w:], u64(run) << 1)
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
			bit_pack_put(dst, &w, &bit_buf, &bits_in, u64(vp[start + k]), bw)
		}
		for k := full_slots; k < total_slots; k += 1 {
			bit_pack_put(dst, &w, &bit_buf, &bits_in, 0, bw)
		}
	}
	non_zero_resize(out, w) or_return
	return nil
}

// Bit width for `RLE_DICTIONARY` indices. A single-entry dictionary still needs one bit: readers
// (DuckDB, Arrow) reject a zero-width index stream, which carries no RLE/bit-packed payload.
@(private, require_results)
dict_index_bit_width :: proc "contextless" (ndict: int) -> u8 {
	return max(bit_width_for_u64(u64(max(ndict - 1, 0))), u8(1))
}

@(private, require_results)
bit_width_for_u64 :: proc "contextless" (max_val: u64) -> u8 {
	if max_val == 0 {
		return 0
	}
	return u8(64 - intrinsics.count_leading_zeros(max_val))
}

@(private, require_results)
write_uleb128 :: proc(out: ^[dynamic]u8, v: u64) -> runtime.Allocator_Error {
	tmp: [10]u8 = ---
	n := kernel.write_uvarint_raw(&tmp[0], v)
	_, err := append(out, ..tmp[:n])
	return err
}

@(private, require_results)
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
			ensure_reserve(out, mb_bytes) or_return
			non_zero_resize(out, base + mb_bytes) or_return
			dst := raw_data(out^)[base:]
			w := 0
			lo := m * VALS_PER_MB

			if bw <= 56 {
				bit_buf := u64(0)
				bits_in := uint(0)
				for k in 0 ..< VALS_PER_MB {
					bit_pack_put(dst, &w, &bit_buf, &bits_in, rels[lo + k], bw)
				}
			} else {
				// 57..64 bits: emit in two chunks (low 32 bits, then remaining high bits) to avoid >=64-bit shift.
				bit_buf := u64(0)
				bits_in := uint(0)
				hi_bw := bw - 32
				for k in 0 ..< VALS_PER_MB {
					v := rels[lo + k]
					bit_pack_put(dst, &w, &bit_buf, &bits_in, v & 0xFFFF_FFFF, 32)
					bit_pack_put(dst, &w, &bit_buf, &bits_in, v >> 32, hi_bw)
				}
			}
		}
		pos += cnt
	}
	return nil
}

@(private = "file", require_results)
read_zigzag_i64 :: proc "contextless" (src: []u8, pos: ^int) -> (v: i64, ok: bool) {
	u := kernel.read_uvarint(src, pos) or_return
	return zigzag_decode_64(u), true
}

// Inclusive SIMD prefix sum over 32 packed `u32` deltas adding `min_d` and running `carry`.
// Writes 128 unaligned little-endian bytes to `out_p`.
@(private = "file")
delta_prefix_sum_u32_32 :: proc "contextless" (rel: [^]u32, out_p: [^]u8, min_d, carry_in: u32) -> u32 #no_bounds_check {
	carry := carry_in
	when !kernel.NO_SIMD {
		U :: #simd[4]u32
		z := U(0)
		md := U(min_d)
		#unroll for g in 0 ..< 8 {
			x := simd.add(intrinsics.unaligned_load((^U)(rel[g * 4:])), md)
			x = simd.add(x, simd.shuffle(z, x, 0, 4, 5, 6))
			x = simd.add(x, simd.shuffle(z, x, 0, 1, 4, 5))
			x = simd.add(x, U(carry))
			intrinsics.unaligned_store((^U)(out_p[g * 16:]), x)
			carry = simd.extract(x, 3)
		}
	} else {
		for k in 0 ..< 32 {
			carry += min_d + rel[k]
			intrinsics.unaligned_store((^u32le)(out_p[k * 4:]), u32le(carry))
		}
	}
	return carry
}

@(private = "file")
delta_prefix_sum_u64_32 :: proc "contextless" (rel: [^]u64, out_p: [^]u8, min_d, carry_in: u64) -> u64 #no_bounds_check {
	carry := carry_in
	when !kernel.NO_SIMD {
		U :: #simd[2]u64
		z := U(0)
		md := U(min_d)
		#unroll for g in 0 ..< 16 {
			x := simd.add(intrinsics.unaligned_load((^U)(rel[g * 2:])), md)
			x = simd.add(x, simd.shuffle(z, x, 0, 2))
			x = simd.add(x, U(carry))
			intrinsics.unaligned_store((^U)(out_p[g * 16:]), x)
			carry = simd.extract(x, 1)
		}
	} else {
		for k in 0 ..< 32 {
			carry += min_d + rel[k]
			intrinsics.unaligned_store((^u64le)(out_p[k * 8:]), u64le(carry))
		}
	}
	return carry
}

@(private = "file", require_results)
delta_decode_mb_u32 :: proc "contextless" (
	src_p: [^]u8,
	pos: int,
	mb_bytes: int,
	bw: u8,
	min_d: u32,
	carry_in: u32,
	take: int,
	out_p: [^]u8,
) -> (carry: u32, ok: bool) #no_bounds_check {
	carry = carry_in
	if bw == 0 {
		when !kernel.NO_SIMD {
			U :: #simd[4]u32
			step := U{min_d, min_d * 2, min_d * 3, min_d * 4}
			inc := U(min_d * 4)
			v := simd.add(U(carry), step)
			i := 0
			for ; i + 4 <= take; i += 4 {
				intrinsics.unaligned_store((^U)(out_p[i * 4:]), v)
				v = simd.add(v, inc)
			}
			carry += min_d * u32(i)
			for ; i < take; i += 1 {
				carry += min_d
				intrinsics.unaligned_store((^u32le)(out_p[i * 4:]), u32le(carry))
			}
		} else {
			for i in 0 ..< take {
				carry += min_d
				intrinsics.unaligned_store((^u32le)(out_p[i * 4:]), u32le(carry))
			}
		}
		return carry, true
	}
	bw_u := uint(bw)
	mask := u64(0xFFFF_FFFF) if bw == 32 else (u64(1) << bw_u) - 1
	rel: [32]u32 = ---
	bp := pos
	bp_end := pos + mb_bytes
	if take == 32 {
		#unroll for g in 0 ..< 4 {
			if !unpack_bits_8_u32(raw_data(rel[g * 8:]), src_p, bp, bp_end, bw_u, mask) {
				return 0, false
			}
			bp += int(bw_u)
		}
		return delta_prefix_sum_u32_32(raw_data(rel[:]), out_p, min_d, carry), true
	}
	i := 0
	for i + 8 <= take {
		if !unpack_bits_8_u32(raw_data(rel[i:]), src_p, bp, bp_end, bw_u, mask) {
			return 0, false
		}
		bp += int(bw_u)
		i += 8
	}
	if i < take {
		bit_buf := u64(0)
		bits_in := uint(0)
		for ; i < take; i += 1 {
			v := bit_unpack_next(src_p, &bp, bp_end, &bit_buf, &bits_in, bw_u, mask) or_return
			rel[i] = u32(v)
		}
	}
	for k in 0 ..< take {
		carry += min_d + rel[k]
		intrinsics.unaligned_store((^u32le)(out_p[k * 4:]), u32le(carry))
	}
	return carry, true
}

@(private = "file", require_results)
delta_decode_mb_u64 :: proc "contextless" (
	src_p: [^]u8,
	pos: int,
	mb_bytes: int,
	bw: u8,
	min_d: u64,
	carry_in: u64,
	take: int,
	out_p: [^]u8,
) -> (carry: u64, ok: bool) #no_bounds_check {
	carry = carry_in
	if bw == 0 {
		when !kernel.NO_SIMD {
			U :: #simd[2]u64
			step := U{min_d, min_d * 2}
			inc := U(min_d * 2)
			v := simd.add(U(carry), step)
			i := 0
			for ; i + 2 <= take; i += 2 {
				intrinsics.unaligned_store((^U)(out_p[i * 8:]), v)
				v = simd.add(v, inc)
			}
			carry += min_d * u64(i)
			for ; i < take; i += 1 {
				carry += min_d
				intrinsics.unaligned_store((^u64le)(out_p[i * 8:]), u64le(carry))
			}
		} else {
			for i in 0 ..< take {
				carry += min_d
				intrinsics.unaligned_store((^u64le)(out_p[i * 8:]), u64le(carry))
			}
		}
		return carry, true
	}
	bw_u := uint(bw)
	bp := pos
	bp_end := pos + mb_bytes
	if bw <= 56 {
		mask := (u64(1) << bw_u) - 1
		rel: [32]u64 = ---
		if take == 32 {
			#unroll for g in 0 ..< 4 {
				if !unpack_bits_8_u64(raw_data(rel[g * 8:]), src_p, bp, bp_end, bw_u, mask) {
					return 0, false
				}
				bp += int(bw_u)
			}
			return delta_prefix_sum_u64_32(raw_data(rel[:]), out_p, min_d, carry), true
		}
		i := 0
		for i + 8 <= take {
			if !unpack_bits_8_u64(raw_data(rel[i:]), src_p, bp, bp_end, bw_u, mask) {
				return 0, false
			}
			bp += int(bw_u)
			i += 8
		}
		if i < take {
			bit_buf := u64(0)
			bits_in := uint(0)
			for ; i < take; i += 1 {
				rel[i] = bit_unpack_next(src_p, &bp, bp_end, &bit_buf, &bits_in, bw_u, mask) or_return
			}
		}
		for k in 0 ..< take {
			carry += min_d + rel[k]
			intrinsics.unaligned_store((^u64le)(out_p[k * 8:]), u64le(carry))
		}
		return carry, true
	}
	// 57..64 bits: read in two pieces to avoid >= 64-bit shift.
	bit_buf := u64(0)
	bits_in := uint(0)
	for i in 0 ..< take {
		rem := bw_u
		got := uint(0)
		val := u64(0)
		for rem > 0 {
			if bits_in == 0 {
				if bp >= bp_end { return 0, false }
				bit_buf = u64(src_p[bp])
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
		carry += min_d + val
		intrinsics.unaligned_store((^u64le)(out_p[i * 8:]), u64le(carry))
	}
	return carry, true
}

// Parametric Parquet `DELTA_BINARY_PACKED` loop supporting raw u32/u64 decode, widened i64 decode,
// and zero-allocation structural validation.
@(private = "file", require_results)
delta_binary_packed_impl :: proc "contextless" (
	dst_p: [^]u8,
	count: int,
	src: []u8,
	$IS_32: bool,
	$WIDEN_I64: bool,
	$VALIDATE_ONLY: bool,
) -> (consumed: int, ok: bool) #no_bounds_check {
	pos := 0
	block_size := kernel.read_uvarint(src, &pos) or_return
	miniblocks_per_block := kernel.read_uvarint(src, &pos) or_return
	total_count := kernel.read_uvarint(src, &pos) or_return
	first_val := read_zigzag_i64(src, &pos) or_return

	if block_size == 0 || (block_size & 127) != 0 || miniblocks_per_block == 0 || miniblocks_per_block > block_size {
		return 0, false
	}
	if block_size % miniblocks_per_block != 0 {
		return 0, false
	}
	vals_per_mb := block_size / miniblocks_per_block
	if vals_per_mb == 0 || (vals_per_mb & 31) != 0 || total_count != u64(count) {
		return 0, false
	}
	if count == 0 {
		return pos, true
	}
	when IS_32 {
		if first_val < i64(min(i32)) || first_val > i64(max(i32)) {
			return 0, false
		}
	} else when VALIDATE_ONLY {
		_ = first_val
	}
	when !VALIDATE_ONLY {
		when IS_32 && WIDEN_I64 {
			cur := u32(i32(first_val))
			dst_i64 := ([^]i64)(dst_p)
			dst_i64[0] = i64(i32(cur))
			tmp32: [32]u32 = ---
		} else when IS_32 {
			cur := u32(i32(first_val))
			intrinsics.unaligned_store((^u32le)(dst_p), u32le(cur))
		} else {
			cur := u64(first_val)
			intrinsics.unaligned_store((^u64le)(dst_p), u64le(cur))
		}
	}
	src_p := raw_data(src)
	max_bw := u8(32) if IS_32 else u8(64)
	out := 1
	for out < count {
		min_delta := read_zigzag_i64(src, &pos) or_return
		when IS_32 {
			if min_delta < i64(min(i32)) || min_delta > i64(max(i32)) {
				return 0, false
			}
		} else when VALIDATE_ONLY {
			_ = min_delta
		}
		when !VALIDATE_ONLY {
			when IS_32 {
				min_d := u32(i32(min_delta))
			} else {
				min_d := u64(min_delta)
			}
		}
		if miniblocks_per_block > u64(len(src) - pos) { return 0, false }
		bw_start := pos
		pos += int(miniblocks_per_block)
		for m in 0 ..< int(miniblocks_per_block) {
			if out >= count { break }
			bw := src_p[bw_start + m]
			if bw > max_bw { return 0, false }
			if bw > 0 && (vals_per_mb >> 3) > u64(len(src) - pos) / u64(bw) { return 0, false }
			mb_bytes := int((vals_per_mb >> 3) * u64(bw))
			mb_rem := int(min(vals_per_mb, u64(count - out)))
			when !VALIDATE_ONLY {
				off := 0
				for off < mb_rem {
					take := min(32, mb_rem - off)
					sub_bytes := 4 * int(bw) if take == 32 else mb_bytes - (off >> 3) * int(bw)
					when IS_32 && WIDEN_I64 {
						cur, ok = delta_decode_mb_u32(src_p, pos + (off >> 3) * int(bw), sub_bytes, bw, min_d, cur, take, ([^]u8)(raw_data(tmp32[:])))
						if !ok { return 0, false }
						for k in 0 ..< take {
							dst_i64[out + off + k] = i64(i32(tmp32[k]))
						}
					} else when IS_32 {
						cur, ok = delta_decode_mb_u32(src_p, pos + (off >> 3) * int(bw), sub_bytes, bw, min_d, cur, take, dst_p[(out + off) * 4:])
						if !ok { return 0, false }
					} else {
						cur, ok = delta_decode_mb_u64(src_p, pos + (off >> 3) * int(bw), sub_bytes, bw, min_d, cur, take, dst_p[(out + off) * 8:])
						if !ok { return 0, false }
					}
					off += take
				}
			}
			pos += mb_bytes
			out += mb_rem
		}
	}
	return pos, true
}

// Validates `count` values from a Parquet `DELTA_BINARY_PACKED` stream without decoding or allocating.
@(private, require_results)
delta_binary_packed_validate :: proc "contextless" (count: int, src: []u8, is_32: bool) -> (consumed: int, ok: bool) {
	if is_32 {
		return delta_binary_packed_impl(nil, count, src, true, false, true)
	}
	return delta_binary_packed_impl(nil, count, src, false, false, true)
}

// Decodes `count` values from a Parquet `DELTA_BINARY_PACKED` stream directly into little-endian raw bytes
// (`count * 4` bytes when `IS_32`, `count * 8` bytes otherwise).
@(private, require_results)
delta_binary_packed_decode_raw :: proc "contextless" (
	dst_p: [^]u8,
	count: int,
	src: []u8,
	$IS_32: bool,
) -> (consumed: int, ok: bool) {
	return delta_binary_packed_impl(dst_p, count, src, IS_32, false, false)
}

// Decodes `len(dst)` signed 64-bit values from a Parquet `DELTA_BINARY_PACKED` stream.
// For `INT32`, callers pass `is_32 = true` (deltas wrap in 32-bit two's complement).
// Returns bytes consumed from `src` so `DELTA_LENGTH_BYTE_ARRAY` can read the remaining payload bytes.
@(private, require_results)
delta_binary_packed_decode :: proc "contextless" (
	dst: []i64,
	src: []u8,
	is_32: bool,
) -> (consumed: int, ok: bool) {
	if is_32 {
		return delta_binary_packed_impl(([^]u8)(raw_data(dst)), len(dst), src, true, true, false)
	}
	return delta_binary_packed_impl(([^]u8)(raw_data(dst)), len(dst), src, false, false, false)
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
		i := 0
		when !kernel.NO_SIMD {
			V :: #simd[16]u8
			U16 :: #simd[8]u16
			for ; i + 16 <= count; i += 16 {
				a := kernel.load16(s0[i:])
				b := kernel.load16(s1[i:])
				c := kernel.load16(s2[i:])
				e := kernel.load16(s3[i:])
				ab_lo := transmute(U16)simd.shuffle(a, b, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23)
				ab_hi := transmute(U16)simd.shuffle(a, b, 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31)
				cd_lo := transmute(U16)simd.shuffle(c, e, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23)
				cd_hi := transmute(U16)simd.shuffle(c, e, 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31)
				j := i * 4
				kernel.store16(d[j:],      transmute(V)simd.shuffle(ab_lo, cd_lo, 0, 8, 1, 9, 2, 10, 3, 11))
				kernel.store16(d[j + 16:], transmute(V)simd.shuffle(ab_lo, cd_lo, 4, 12, 5, 13, 6, 14, 7, 15))
				kernel.store16(d[j + 32:], transmute(V)simd.shuffle(ab_hi, cd_hi, 0, 8, 1, 9, 2, 10, 3, 11))
				kernel.store16(d[j + 48:], transmute(V)simd.shuffle(ab_hi, cd_hi, 4, 12, 5, 13, 6, 14, 7, 15))
			}
		}
		for ; i < count; i += 1 {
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
		i := 0
		when !kernel.NO_SIMD {
			V :: #simd[16]u8
			U16 :: #simd[8]u16
			U32 :: #simd[4]u32
			for ; i + 16 <= count; i += 16 {
				v0 := kernel.load16(s0[i:])
				v1 := kernel.load16(s1[i:])
				v2 := kernel.load16(s2[i:])
				v3 := kernel.load16(s3[i:])
				v4 := kernel.load16(s4[i:])
				v5 := kernel.load16(s5[i:])
				v6 := kernel.load16(s6[i:])
				v7 := kernel.load16(s7[i:])
				p01_l := transmute(U16)simd.shuffle(v0, v1, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23)
				p01_h := transmute(U16)simd.shuffle(v0, v1, 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31)
				p23_l := transmute(U16)simd.shuffle(v2, v3, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23)
				p23_h := transmute(U16)simd.shuffle(v2, v3, 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31)
				p45_l := transmute(U16)simd.shuffle(v4, v5, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23)
				p45_h := transmute(U16)simd.shuffle(v4, v5, 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31)
				p67_l := transmute(U16)simd.shuffle(v6, v7, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23)
				p67_h := transmute(U16)simd.shuffle(v6, v7, 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31)
				q03_0 := transmute(U32)simd.shuffle(p01_l, p23_l, 0, 8, 1, 9, 2, 10, 3, 11)
				q03_1 := transmute(U32)simd.shuffle(p01_l, p23_l, 4, 12, 5, 13, 6, 14, 7, 15)
				q03_2 := transmute(U32)simd.shuffle(p01_h, p23_h, 0, 8, 1, 9, 2, 10, 3, 11)
				q03_3 := transmute(U32)simd.shuffle(p01_h, p23_h, 4, 12, 5, 13, 6, 14, 7, 15)
				q47_0 := transmute(U32)simd.shuffle(p45_l, p67_l, 0, 8, 1, 9, 2, 10, 3, 11)
				q47_1 := transmute(U32)simd.shuffle(p45_l, p67_l, 4, 12, 5, 13, 6, 14, 7, 15)
				q47_2 := transmute(U32)simd.shuffle(p45_h, p67_h, 0, 8, 1, 9, 2, 10, 3, 11)
				q47_3 := transmute(U32)simd.shuffle(p45_h, p67_h, 4, 12, 5, 13, 6, 14, 7, 15)
				j := i * 8
				kernel.store16(d[j:],       transmute(V)simd.shuffle(q03_0, q47_0, 0, 4, 1, 5))
				kernel.store16(d[j + 16:],  transmute(V)simd.shuffle(q03_0, q47_0, 2, 6, 3, 7))
				kernel.store16(d[j + 32:],  transmute(V)simd.shuffle(q03_1, q47_1, 0, 4, 1, 5))
				kernel.store16(d[j + 48:],  transmute(V)simd.shuffle(q03_1, q47_1, 2, 6, 3, 7))
				kernel.store16(d[j + 64:],  transmute(V)simd.shuffle(q03_2, q47_2, 0, 4, 1, 5))
				kernel.store16(d[j + 80:],  transmute(V)simd.shuffle(q03_2, q47_2, 2, 6, 3, 7))
				kernel.store16(d[j + 96:],  transmute(V)simd.shuffle(q03_3, q47_3, 0, 4, 1, 5))
				kernel.store16(d[j + 112:], transmute(V)simd.shuffle(q03_3, q47_3, 2, 6, 3, 7))
			}
		}
		for ; i < count; i += 1 {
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
