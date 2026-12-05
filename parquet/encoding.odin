package parquet

import "base:intrinsics"
import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:compress/lz4"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Pure-Odin Parquet page decompression (UNCOMPRESSED, SNAPPY, GZIP, LZ4_RAW, ZSTD),
// compression (UNCOMPRESSED, GZIP, LZ4_RAW), RLE/Bit-Packed hybrid, deprecated BIT_PACKED,
// DELTA_BINARY_PACKED, DELTA_LENGTH_BYTE_ARRAY, DELTA_BYTE_ARRAY, and BYTE_STREAM_SPLIT decoders.
// Zero `core:os`, zero `context.temp_allocator`, freestanding WASM-clean.

// Default per-page decompressed cap when `Budget.memory == 0` (256 MiB against malformed length bombs).
@(private)
DEFAULT_MAX_DECOMP_BYTES :: u64(256 * 1024 * 1024)

@(private, require_results)
effective_decomp_limit :: #force_inline proc "contextless" (budget: tape.Budget) -> u64 {
	if budget.memory > 0 {
		return budget.memory
	}
	return DEFAULT_MAX_DECOMP_BYTES
}

// Decompresses a Parquet page payload into `out` (reusing its capacity), validating exact uncompressed length
// and enforcing `max_decomp` against decompression bombs.
@(private, require_results)
decompress_page :: proc(
	out: ^[dynamic]u8,
	codec: Compression_Codec,
	src: []u8,
	uncomp_size: int,
	max_decomp: u64,
	at: u64,
	allocator: runtime.Allocator,
	zdec: ^zstd.Decoder = nil,
) -> (data: []u8, err: tape.Error) {
	if uncomp_size < 0 {
		return nil, fault_at(at, .Bad_Page)
	}
	if u64(uncomp_size) > max_decomp {
		return nil, tape.Exceeded{at = at, kind = .Memory}
	}
	#partial switch codec {
	case .Uncompressed:
		if len(src) != uncomp_size {
			return nil, fault_at(at, .Bad_Compression)
		}
		return src, nil
	case .Gzip:
		clear(out)
		copts := compress.Options{
			max_output_size = uncomp_size if uncomp_size > 0 else 1,
			max_memory      = int(min(max_decomp, u64(max(int)))),
		}
		if derr := deflate.decompress_gzip_from_bytes(out, src, options = copts, allocator = allocator); derr != nil {
			if ge, is_ge := derr.(compress.General_Error); is_ge && (ge == .Output_Too_Short || ge == .Memory_Limit_Exceeded) {
				return nil, tape.Exceeded{at = at, kind = .Memory}
			}
			if _, is_oom := derr.(runtime.Allocator_Error); is_oom {
				return nil, runtime.Allocator_Error.Out_Of_Memory
			}
			return nil, fault_at(at, .Bad_Compression)
		}
		if len(out^) != uncomp_size {
			return nil, fault_at(at, .Bad_Compression)
		}
		return out[:], nil
	case .Lz4_Raw:
		clear(out)
		if uncomp_size == 0 {
			if len(src) != 0 {
				return nil, fault_at(at, .Bad_Compression)
			}
			return nil, nil
		}
		if derr := lz4.decompress_block(out, src, uncomp_size, allocator = allocator); derr != nil {
			if _, is_oom := derr.(runtime.Allocator_Error); is_oom {
				return nil, runtime.Allocator_Error.Out_Of_Memory
			}
			return nil, fault_at(at, .Bad_Compression)
		}
		if len(out^) != uncomp_size {
			return nil, fault_at(at, .Bad_Compression)
		}
		return out[:], nil
	case .Snappy:
		clear(out)
		if serr := snappy_decompress(out, src, uncomp_size, max_decomp, at); serr != nil {
			return nil, serr
		}
		return out[:], nil
	case .Zstd:
		zopts := zstd.Options{max_window_size = min(max_decomp, zstd.DEFAULT_MAX_WINDOW_SIZE)}
		zerr: zstd.Error
		if zdec != nil {
			if zdec.st == nil {
				d, derr := zstd.decoder_init(allocator)
				if derr != .None {
					return nil, runtime.Allocator_Error.Out_Of_Memory
				}
				zdec^ = d
			}
			zerr = zstd.decoder_decompress_exact(zdec, src, uncomp_size, out, zopts)
		} else {
			zerr = zstd.decompress_exact(src, uncomp_size, out, allocator, zopts)
		}
		if zerr != .None {
			if zerr == .Output_Limit_Exceeded || zerr == .Window_Too_Large {
				return nil, tape.Exceeded{at = at, kind = .Memory}
			}
			if zerr == .Out_Of_Memory {
				return nil, runtime.Allocator_Error.Out_Of_Memory
			}
			return nil, fault_at(at, .Bad_Compression)
		}
		return out[:], nil
	case:
		return nil, fault_at(at, .Unsupported_Compression)
	}
}

// Compresses a Parquet page payload into `out`.
@(private, require_results)
compress_page :: proc(
	out: ^[dynamic]u8,
	codec: Compression_Codec,
	src: []u8,
	allocator: runtime.Allocator,
) -> (data: []u8, err: runtime.Allocator_Error) {
	#partial switch codec {
	case .Uncompressed:
		return src, nil
	case .Gzip:
		clear(out)
		if cerr := deflate.compress_gzip(out, src, allocator = allocator); cerr != nil {
			return nil, .Out_Of_Memory
		}
		return out[:], nil
	case .Lz4_Raw:
		clear(out)
		if cerr := lz4.compress_block(out, src, allocator = allocator); cerr != nil {
			return nil, .Out_Of_Memory
		}
		return out[:], nil
	}
	return src, nil
}

// Pure-Odin Snappy raw block decompressor with strict output cap and overflow-safe bounds checks.
@(private, require_results)
snappy_decompress :: proc(out: ^[dynamic]u8, src: []u8, expected_len: int, max_decomp: u64, at: u64) -> tape.Error {
	pos := 0
	u_len := u64(0)
	shift := uint(0)
	for {
		if pos >= len(src) || shift >= 64 || (shift == 63 && src[pos] > 1) {
			return fault_at(at, .Bad_Compression)
		}
		b := src[pos]
		pos += 1
		u_len |= u64(b & 0x7F) << shift
		if b & 0x80 == 0 {
			break
		}
		shift += 7
	}
	if u_len > max_decomp {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	if expected_len >= 0 && u_len != u64(expected_len) {
		return fault_at(at, .Bad_Compression)
	}
	if u_len > u64(max(int)) {
		return fault_at(at, .Bad_Compression)
	}
	if u_len > 0 {
		if rerr := reserve(out, int(u_len)); rerr != nil {
			return rerr
		}
	}

	for pos < len(src) {
		tag := src[pos]
		pos += 1
		switch tag & 3 {
		case 0:
			// Literal
			lit_len := u64(tag >> 2)
			if lit_len < 60 {
				lit_len += 1
			} else {
				nbytes := int(lit_len - 59)
				if pos + nbytes > len(src) {
					return fault_at(at, .Bad_Compression)
				}
				v := u64(0)
				for k in 0 ..< nbytes {
					v |= u64(src[pos + k]) << uint(8 * k)
				}
				pos += nbytes
				lit_len = v + 1
			}
			if lit_len > u64(len(src) - pos) || lit_len > u_len - u64(len(out^)) {
				return fault_at(at, .Bad_Compression)
			}
			if _, aerr := append(out, ..src[pos:][:int(lit_len)]); aerr != nil {
				return aerr
			}
			pos += int(lit_len)
		case 1:
			// Copy with 1-byte offset
			if pos >= len(src) {
				return fault_at(at, .Bad_Compression)
			}
			length := int((tag >> 2) & 7) + 4
			offset := (int(tag & 0xE0) << 3) | int(src[pos])
			pos += 1
			snappy_copy(out, offset, length, u_len, at) or_return
		case 2:
			// Copy with 2-byte offset
			if pos + 2 > len(src) {
				return fault_at(at, .Bad_Compression)
			}
			length := int(tag >> 2) + 1
			offset := int(u16(intrinsics.unaligned_load((^u16le)(raw_data(src)[pos:]))))
			pos += 2
			snappy_copy(out, offset, length, u_len, at) or_return
		case 3:
			// Copy with 4-byte offset
			if pos + 4 > len(src) {
				return fault_at(at, .Bad_Compression)
			}
			length := int(tag >> 2) + 1
			off32 := u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:])))
			pos += 4
			if u64(off32) > u64(len(out^)) {
				return fault_at(at, .Bad_Compression)
			}
			snappy_copy(out, int(off32), length, u_len, at) or_return
		}
	}
	if u64(len(out^)) != u_len {
		return fault_at(at, .Bad_Compression)
	}
	return nil
}

@(private, require_results)
snappy_copy :: #force_inline proc(out: ^[dynamic]u8, offset, length: int, u_len: u64, at: u64) -> tape.Error {
	cur := len(out^)
	if offset <= 0 || offset > cur || u64(length) > u_len - u64(cur) {
		return fault_at(at, .Bad_Compression)
	}
	if offset >= length {
		start := cur - offset
		if rerr := non_zero_resize(out, cur + length); rerr != nil {
			return rerr
		}
		copy(out[cur:][:length], out[start:][:length])
		return nil
	}
	if rerr := non_zero_resize(out, cur + length); rerr != nil {
		return rerr
	}
	#no_bounds_check for i in 0 ..< length {
		out[cur + i] = out[cur - offset + i]
	}
	return nil
}

// ============================================================================
// Parquet RLE / Bit-Packed Hybrid Decoder & Encoder
// ============================================================================

// Decodes `count` unsigned integers of `bit_width` bits (`0..=32`) from an RLE/Bit-Packed stream in `src` into `dst`.
@(private, require_results)
rle_decode :: proc "contextless" (dst: []u32, src: []u8, bit_width: u8) -> bool {
	_, ok := rle_decode_consumed(dst, src, bit_width)
	return ok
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

	pos := 0
	out := 0
	for out < count {
		hdr := u64(0)
		shift := uint(0)
		for {
			if pos >= len(src) || shift >= 64 || (shift == 63 && src[pos] > 1) {
				return 0, false
			}
			b := src[pos]
			pos += 1
			hdr |= u64(b & 0x7F) << shift
			if b & 0x80 == 0 {
				break
			}
			shift += 7
		}
		if hdr & 1 == 0 {
			// RLE run: `hdr >> 1` repetitions of `byte_width` little-endian bytes.
			run_u64 := hdr >> 1
			if run_u64 == 0 || byte_width > len(src) - pos {
				return 0, false
			}
			val := u32(0)
			for k in 0 ..< byte_width {
				val |= u32(src[pos + k]) << uint(8 * k)
			}
			pos += byte_width
			take := int(min(run_u64, u64(count - out)))
			for i in 0 ..< take {
				dst[out + i] = val
			}
			out += take
		} else {
			// Bit-packed run: `(hdr >> 1) * 8` values packed LSB-first.
			groups_u64 := hdr >> 1
			if groups_u64 == 0 {
				return 0, false
			}
			if groups_u64 > u64(len(src) - pos) / u64(bw) {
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
					bit_buf |= u64(src[bp]) << bits_in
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
@(private, require_results)
rle_encode :: proc(out: ^[dynamic]u8, vals: []u32, bit_width: u8) -> runtime.Allocator_Error {
	if len(vals) == 0 || bit_width == 0 {
		return nil
	}
	bw := uint(bit_width)
	byte_width := int((bw + 7) >> 3)
	// Pre-reserve estimated bit-packed output size to reduce reallocations.
	est_bytes := ((len(vals) + 7) >> 3) * int(bw) + (len(vals) >> 6) + 16
	if len(out^) + est_bytes > cap(out^) {
		reserve(out, len(out^) + est_bytes) or_return
	}

	push_uvarint :: proc(out: ^[dynamic]u8, v: u64) -> runtime.Allocator_Error {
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

	i := 0
	for i < len(vals) {
		v0 := vals[i]
		run := 1
		for i + run < len(vals) && vals[i + run] == v0 {
			run += 1
		}
		if run >= 8 {
			push_uvarint(out, u64(run) << 1) or_return
			for k in 0 ..< byte_width {
				append(out, u8((v0 >> uint(8 * k)) & 0xFF)) or_return
			}
			i += run
			continue
		}

		start := i
		groups := 0
		for i < len(vals) && groups < 63 {
			if groups > 0 {
				pv := vals[i]
				prun := 1
				for prun < 8 && i + prun < len(vals) && vals[i + prun] == pv {
					prun += 1
				}
				if prun >= 8 {
					break
				}
			}
			i = min(i + 8, len(vals))
			groups += 1
		}
		push_uvarint(out, (u64(groups) << 1) | 1) or_return

		bit_buf := u64(0)
		bits_in := uint(0)
		total_slots := groups * 8
		for k in 0 ..< total_slots {
			val := vals[start + k] if start + k < len(vals) else u32(0)
			bit_buf |= u64(val) << bits_in
			bits_in += bw
			for bits_in >= 8 {
				append(out, u8(bit_buf & 0xFF)) or_return
				bit_buf >>= 8
				bits_in -= 8
			}
		}
		if bits_in > 0 {
			append(out, u8(bit_buf & 0xFF)) or_return
		}
	}
	return nil
}

// Minimum bit width required to represent values `0 ..= max_val`.
@(private, require_results)
bit_width_for :: proc "contextless" (max_val: u32) -> u8 {
	if max_val == 0 {
		return 0
	}
	return u8(32 - intrinsics.count_leading_zeros(max_val))
}

// ============================================================================
// Parquet DELTA_BINARY_PACKED Decoder (INT32 / INT64)
// ============================================================================

@(private, require_results)
read_uleb128 :: proc "contextless" (src: []u8, pos: ^int) -> (v: u64, ok: bool) {
	tr := Thrift_Reader{buf = src, pos = pos^}
	v, ok = tr_uvarint(&tr)
	if ok {
		pos^ = tr.pos
	}
	return
}

@(private, require_results)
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

// ============================================================================
// Parquet BYTE_STREAM_SPLIT Decoder (FLOAT / DOUBLE / INT32 / INT64 / FLBA)
// ============================================================================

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
