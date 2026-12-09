package xz

import "base:intrinsics"

// Pure-Odin XZ container decoder (XZ File Format v1.1.0):
// Stream headers/footers, Index verification, stream padding, concatenated streams,
// CRC32 / CRC64-ECMA / SHA-256 / None checks, LZMA2 + Delta filters,
// and strict `max_window_size`, `max_output_size`, and `max_ratio` bomb guards.

DEFAULT_MAX_WINDOW_SIZE :: u64(128 * 1024 * 1024) // 128 MiB

@(private = "file")
FILTER_DELTA :: u64(0x03)
@(private = "file")
FILTER_LZMA2 :: u64(0x21)
@(private = "file")
FILTER_RESERVED_MIN :: u64(1) << 62

@(private = "file")
CHECK_NONE :: u8(0x00)
@(private = "file")
CHECK_CRC32 :: u8(0x01)
@(private = "file")
CHECK_CRC64 :: u8(0x04)
@(private = "file")
CHECK_SHA256 :: u8(0x0A)

Error :: enum u8 {
	None,
	Truncated_Input,
	Bad_Magic,
	Malformed_Header,
	Malformed_Block,
	Malformed_Lzma2,
	Malformed_Lzma,
	Malformed_Index,
	Malformed_Footer,
	Checksum_Mismatch,
	Unsupported_Check,
	Unsupported_Filter,
	Window_Too_Large,
	Output_Limit_Exceeded,
	Out_Of_Memory,
}

Options :: struct {
	// Maximum total decompressed bytes across all streams (0 = unlimited unless `enforce_output_limit` is true).
	max_output_size:      u64,
	// Maximum permitted LZMA2 dictionary size (0 = `DEFAULT_MAX_WINDOW_SIZE`, 128 MiB).
	max_window_size:      u64,
	// Optional maximum expansion ratio `output / input` above a 64 KiB floor (0 = disabled).
	max_ratio:            u64,
	// When true, enforces `max_output_size` even when it is 0.
	enforce_output_limit: bool,
}

@(private = "file")
Index_Record :: struct {
	unpadded_size:     u64,
	uncompressed_size: u64,
}

// Precondition: `len(s) >= 4`.
@(private = "file")
read_u32le :: #force_inline proc "contextless" (s: []u8) -> u32 #no_bounds_check {
	return u32(intrinsics.unaligned_load((^u32le)(raw_data(s))))
}

// Precondition: `len(s) >= 8`.
@(private = "file")
read_u64le :: #force_inline proc "contextless" (s: []u8) -> u64 #no_bounds_check {
	return u64(intrinsics.unaligned_load((^u64le)(raw_data(s))))
}

// Reads a canonical (shortest-form) XZ variable-length integer (1..=9 bytes, 7 bits/byte LE, max 63 bits).
// Precondition: `0 <= pos^ <= len(src)`.
@(private = "file")
read_vli :: proc "contextless" (src: []u8, pos: ^int) -> (val: u64, ok: bool) #no_bounds_check {
	for i in 0 ..< 9 {
		if pos^ >= len(src) {
			return 0, false
		}
		b := src[pos^]
		pos^ += 1
		val |= u64(b & 0x7F) << uint(i * 7)
		if (b & 0x80) == 0 {
			if i > 0 && b == 0 {
				return 0, false
			}
			return val, true
		}
	}
	return 0, false
}

@(private = "file")
check_size_of :: proc "contextless" (check_type: u8) -> (size: int, supported: bool) {
	switch check_type {
	case CHECK_NONE:   return 0, true
	case CHECK_CRC32:  return 4, true
	case CHECK_CRC64:  return 8, true
	case CHECK_SHA256: return 32, true
	}
	return 0, false
}

@(private = "file")
lzma2_dict_size :: proc "contextless" (prop: u8) -> (size: u64, ok: bool) {
	if prop > 40 {
		return 0, false
	}
	if prop == 40 {
		return 0xFFFFFFFF, true
	}
	return u64(2 | (prop & 1)) << uint((prop / 2) + 11), true
}

@(private = "file")
apply_delta_decode :: proc "contextless" (buf: []u8, dist: int) #no_bounds_check {
	if dist <= 0 || len(buf) <= dist {
		return
	}
	for i in dist ..< len(buf) {
		buf[i] += buf[i - dist]
	}
}

@(private = "file")
verify_block_check :: proc "contextless" (check_type: u8, data: []u8, stored: []u8) -> bool {
	switch check_type {
	case CHECK_NONE:
		return true
	case CHECK_CRC32:
		return len(stored) == 4 && xz_crc32(data) == read_u32le(stored)
	case CHECK_CRC64:
		return len(stored) == 8 && xz_crc64(data) == read_u64le(stored)
	case CHECK_SHA256:
		return len(stored) == 32 && xz_sha256(data) == intrinsics.unaligned_load((^[32]u8)(raw_data(stored)))
	}
	return false
}

@(private = "file")
resolve_output_limit :: proc "contextless" (src_len, init_len: int, opts: Options) -> (has_limit: bool, max_total: u64) {
	has_limit = opts.enforce_output_limit || opts.max_output_size > 0
	eff_limit := opts.max_output_size
	if opts.max_ratio > 0 {
		RATIO_FLOOR :: u64(64 * 1024)
		ratio_cap := max(u64) if u64(src_len) > max(u64) / opts.max_ratio else max(u64(src_len) * opts.max_ratio, RATIO_FLOOR)
		if !has_limit || ratio_cap < eff_limit {
			eff_limit = ratio_cap
			has_limit = true
		}
	}
	if has_limit {
		max_total = max(u64) if eff_limit > max(u64) - u64(init_len) else u64(init_len) + eff_limit
	}
	return
}

@(private = "file")
@(require_results)
decode_block :: proc(
	src: []u8, pos: ^int, check_type: u8, check_sz: int,
	max_win: u64, has_limit: bool, max_total: u64,
	lzma_st: ^^Lzma_State, out: ^[dynamic]u8, scratch_allocator := context.allocator,
) -> (rec: Index_Record, err: Error) {
	hdr_sz := (int(src[pos^]) + 1) * 4
	if len(src) - pos^ < hdr_sz {
		return {}, .Truncated_Input
	}
	hdr := src[pos^ : pos^ + hdr_sz]
	if xz_crc32(hdr[:hdr_sz - 4]) != read_u32le(hdr[hdr_sz - 4:]) {
		return {}, .Checksum_Mismatch
	}
	pos^ += hdr_sz

	bflags := hdr[1]
	if (bflags & 0x3C) != 0 {
		return {}, .Malformed_Block
	}
	num_filters := int(bflags & 0x03) + 1
	has_comp_sz := (bflags & 0x40) != 0
	has_uncomp_sz := (bflags & 0x80) != 0

	hp := 2
	hdr_end := hdr_sz - 4
	decl_comp_sz, decl_uncomp_sz := u64(0), u64(0)
	if has_comp_sz {
		v, ok := read_vli(hdr[:hdr_end], &hp)
		if !ok || v == 0 {
			return {}, .Malformed_Block
		}
		if v > u64(len(src) - pos^) {
			return {}, .Truncated_Input
		}
		decl_comp_sz = v
	}
	if has_uncomp_sz {
		v, ok := read_vli(hdr[:hdr_end], &hp)
		if !ok {
			return {}, .Malformed_Block
		}
		decl_uncomp_sz = v
		if has_limit && (decl_uncomp_sz > max_total || u64(len(out^)) > max_total - decl_uncomp_sz) {
			return {}, .Output_Limit_Exceeded
		}
	}

	// Parse filter chain (1..=4 filters: last must be LZMA2, preceding may be Delta).
	delta_dists: [3]int
	n_deltas := 0
	dict_size := u64(0)
	for fi in 0 ..< num_filters {
		fid, fok := read_vli(hdr[:hdr_end], &hp)
		psz, pok := read_vli(hdr[:hdr_end], &hp)
		if !fok || !pok || psz > u64(hdr_end - hp) || fid >= FILTER_RESERVED_MIN {
			return {}, .Malformed_Block
		}
		props := hdr[hp : hp + int(psz)]
		hp += int(psz)
		if fi == num_filters - 1 {
			if fid != FILTER_LZMA2 {
				return {}, .Malformed_Block if fid == FILTER_DELTA else .Unsupported_Filter
			}
			if len(props) != 1 {
				return {}, .Malformed_Block
			}
			ds, dok := lzma2_dict_size(props[0])
			if !dok {
				return {}, .Malformed_Block
			}
			if ds > max_win {
				return {}, .Window_Too_Large
			}
			dict_size = ds
		} else {
			if fid != FILTER_DELTA {
				return {}, .Malformed_Block if fid == FILTER_LZMA2 else .Unsupported_Filter
			}
			if len(props) != 1 {
				return {}, .Malformed_Block
			}
			delta_dists[n_deltas] = int(props[0]) + 1
			n_deltas += 1
		}
	}
	for hp < hdr_end {
		if hdr[hp] != 0 {
			return {}, .Malformed_Block
		}
		hp += 1
	}

	if lzma_st^ == nil {
		st, aerr := new(Lzma_State, scratch_allocator)
		if aerr != nil || st == nil {
			return {}, .Out_Of_Memory
		}
		lzma_st^ = st
	}

	// Bound LZMA2 decode by declared block sizes so mismatched payloads fail fast without OOM or over-reading.
	comp_start := pos^
	block_out_start := len(out^)
	block_src := src[:comp_start + int(decl_comp_sz)] if has_comp_sz else src
	block_has_limit := has_limit
	block_max_total := max_total
	if has_uncomp_sz {
		// VLI is <= 63 bits and `block_out_start <= max(int)`, so the sum never overflows `u64`.
		decl_cap := u64(block_out_start) + decl_uncomp_sz
		if !block_has_limit || decl_cap < block_max_total {
			block_has_limit = true
			block_max_total = decl_cap
		}
	}
	if lerr := lzma2_decode(lzma_st^, block_src, pos, dict_size, out, block_has_limit, block_max_total); lerr != .None {
		if (lerr == .Truncated_Input && has_comp_sz) || (lerr == .Output_Limit_Exceeded && has_uncomp_sz) {
			return {}, .Malformed_Block
		}
		return {}, lerr
	}
	comp_len := u64(pos^ - comp_start)
	uncomp_len := u64(len(out^) - block_out_start)
	if (has_comp_sz && comp_len != decl_comp_sz) || (has_uncomp_sz && uncomp_len != decl_uncomp_sz) {
		return {}, .Malformed_Block
	}

	if n_deltas > 0 {
		block_slice := out^[block_out_start:]
		#reverse for dist in delta_dists[:n_deltas] {
			apply_delta_decode(block_slice, dist)
		}
	}

	// Block padding (0..=3 zero bytes to 4-byte multiple of `comp_len`) and integrity check.
	pad := int((4 - (comp_len & 3)) & 3)
	if len(src) - pos^ < pad + check_sz {
		return {}, .Truncated_Input
	}
	for k in 0 ..< pad {
		if src[pos^ + k] != 0 {
			return {}, .Malformed_Block
		}
	}
	pos^ += pad
	if check_sz > 0 {
		stored_check := src[pos^ : pos^ + check_sz]
		pos^ += check_sz
		if !verify_block_check(check_type, out^[block_out_start:], stored_check) {
			return {}, .Checksum_Mismatch
		}
	}

	return Index_Record{unpadded_size = u64(hdr_sz) + comp_len + u64(check_sz), uncompressed_size = uncomp_len}, .None
}

@(private = "file")
@(require_results)
verify_index_and_footer :: proc "contextless" (src: []u8, pos: ^int, records: []Index_Record, flags: []u8) -> Error {
	// Index starts at the 0x00 indicator byte.
	index_start := pos^
	pos^ += 1
	num_rec, nrok := read_vli(src, pos)
	if !nrok || num_rec != u64(len(records)) {
		return .Malformed_Index
	}
	for rec in records {
		up, uok := read_vli(src, pos)
		uc, cok := read_vli(src, pos)
		if !uok || !cok || up != rec.unpadded_size || uc != rec.uncompressed_size {
			return .Malformed_Index
		}
	}
	for (pos^ - index_start) & 3 != 0 {
		if pos^ >= len(src) {
			return .Truncated_Input
		}
		if src[pos^] != 0 {
			return .Malformed_Index
		}
		pos^ += 1
	}
	if len(src) - pos^ < 4 {
		return .Truncated_Input
	}
	if xz_crc32(src[index_start:pos^]) != read_u32le(src[pos^ : pos^ + 4]) {
		return .Checksum_Mismatch
	}
	pos^ += 4
	index_len := u64(pos^ - index_start)

	// Stream Footer (12 bytes).
	if len(src) - pos^ < 12 {
		return .Truncated_Input
	}
	ftr := src[pos^ : pos^ + 12]
	pos^ += 12
	if ftr[10] != 'Y' || ftr[11] != 'Z' {
		return .Malformed_Footer
	}
	if xz_crc32(ftr[4:10]) != read_u32le(ftr[0:4]) {
		return .Checksum_Mismatch
	}
	if (u64(read_u32le(ftr[4:8])) + 1) * 4 != index_len || ftr[8] != flags[0] || ftr[9] != flags[1] {
		return .Malformed_Footer
	}
	return .None
}

// Decompresses one or more concatenated XZ streams from `src` into a newly allocated slice.
@(require_results)
decompress :: proc(src: []u8, opts := Options{}, allocator := context.allocator) -> (out: []u8, err: Error) {
	buf := make([dynamic]u8, allocator)
	err = decompress_into(&buf, src, opts, allocator)
	if err != .None {
		delete(buf)
		return nil, err
	}
	if cap(buf) > len(buf) {
		shrink(&buf)
	}
	return buf[:], .None
}

// Decompresses one or more concatenated XZ streams from `src`, appending into `out`.
// On error, `out` is truncated back to its initial length and all scratch memory is freed.
@(require_results)
decompress_into :: proc(out: ^[dynamic]u8, src: []u8, opts := Options{}, scratch_allocator := context.allocator) -> (err: Error) {
	if len(src) == 0 {
		return .Truncated_Input
	}
	init_len := len(out^)
	defer if err != .None {
		resize(out, init_len)
	}

	has_limit, max_total := resolve_output_limit(len(src), init_len, opts)
	max_win := opts.max_window_size if opts.max_window_size > 0 else DEFAULT_MAX_WINDOW_SIZE

	lzma_st: ^Lzma_State
	defer if lzma_st != nil {
		free(lzma_st, scratch_allocator)
	}

	records := make([dynamic]Index_Record, scratch_allocator)
	defer delete(records)

	pos := 0
	for pos < len(src) {
		// Stream Header (12 bytes).
		if len(src) - pos < 12 {
			return .Truncated_Input
		}
		if src[pos] != 0xFD || src[pos + 1] != '7' || src[pos + 2] != 'z' ||
			src[pos + 3] != 'X' || src[pos + 4] != 'Z' || src[pos + 5] != 0x00 {
			return .Bad_Magic
		}
		flags := src[pos + 6 : pos + 8]
		if xz_crc32(flags) != read_u32le(src[pos + 8 : pos + 12]) {
			return .Checksum_Mismatch
		}
		if flags[0] != 0x00 || (flags[1] & 0xF0) != 0 {
			return .Malformed_Header
		}
		check_type := flags[1] & 0x0F
		check_sz, check_ok := check_size_of(check_type)
		if !check_ok {
			return .Unsupported_Check
		}
		pos += 12

		clear(&records)

		// Blocks until the 0x00 Index indicator.
		for {
			if pos >= len(src) {
				return .Truncated_Input
			}
			if src[pos] == 0x00 {
				break
			}
			rec, berr := decode_block(
				src, &pos, check_type, check_sz, max_win,
				has_limit, max_total, &lzma_st, out, scratch_allocator,
			)
			if berr != .None {
				return berr
			}
			old_rec := len(records)
			if _, rerr := append(&records, rec); rerr != nil || len(records) != old_rec + 1 {
				return .Out_Of_Memory
			}
		}

		if ferr := verify_index_and_footer(src, &pos, records[:], flags); ferr != .None {
			return ferr
		}

		// Optional 4-byte Stream Padding words (`0x00000000`) between/after concatenated streams.
		for pos < len(src) && src[pos] == 0x00 {
			if len(src) - pos < 4 || src[pos + 1] != 0 || src[pos + 2] != 0 || src[pos + 3] != 0 {
				return .Malformed_Footer
			}
			pos += 4
		}
	}

	return .None
}
