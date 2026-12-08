package zstd

import "base:intrinsics"
import "base:runtime"

// Zstandard compressed block decoder: Literals section, Sequences section, repeat-offset history,
// and bounds-checked sequence execution (RFC 8878 §3.1.1.2 - §3.1.1.5).

@(private)
MAX_BLOCK_SIZE :: 128 * 1024 // RFC 8878 §3.1.1.2.3

// Persistent per-frame decompression state shared across blocks within one Zstandard frame.
// Allocated on the caller's allocator so stack usage stays tiny.
// FSE entry arrays are inline at fixed offsets from `st` so the hot sequence loop needs only one base register.
@(private)
Frame_State :: struct {
	huf:          Huf_Table,
	ll_entries:   [512]FSE_Entry,
	of_entries:   [256]FSE_Entry,
	ml_entries:   [512]FSE_Entry,
	ll_log:       i8, // -1 = not ready; 0..=9 = active accuracy log
	of_log:       i8, // -1 = not ready; 0..=8 = active accuracy log
	ml_log:       i8, // -1 = not ready; 0..=9 = active accuracy log
	rep:          [3]u32,
	dict_content: []u8,
	lit_scratch:  [dynamic]u8,
}

@(private)
frame_state_reset :: proc "contextless" (st: ^Frame_State, dict: ^Dictionary = nil) {
	st.dict_content = dict.content if dict != nil else nil
	if dict != nil && dict.has_tables {
		st.huf = dict.huf
		st.ll_entries = dict.ll_entries
		st.of_entries = dict.of_entries
		st.ml_entries = dict.ml_entries
		st.ll_log = dict.ll_log
		st.of_log = dict.of_log
		st.ml_log = dict.ml_log
		st.rep = dict.rep
		return
	}
	st.huf.ready = false
	st.ll_log = -1
	st.of_log = -1
	st.ml_log = -1
	st.rep = {1, 4, 8}
}

@(private = "file")
read_seq_table :: proc "contextless" (
	dst_buf: []FSE_Entry,
	tbl_log: ^i8,
	mode: u8,
	src: []u8,
	pos: ^int,
	max_sym: int,
	max_log: u8,
	predef: []FSE_Entry,
	predef_log: i8,
) -> bool #no_bounds_check {
	switch mode {
	case 0: // Predefined
		intrinsics.mem_copy_non_overlapping(raw_data(dst_buf), raw_data(predef), len(predef) * size_of(FSE_Entry))
		tbl_log^ = predef_log
		return true
	case 1: // RLE
		if pos^ >= len(src) {
			return false
		}
		sym := src[pos^]
		pos^ += 1
		if int(sym) > max_sym {
			return false
		}
		dst_buf[0] = {new_state = 0, symbol = sym, num_bits = 0}
		tbl_log^ = 0
		return true
	case 2: // FSE_Compressed
		log, n, ok := fse_read_table(dst_buf, src[pos^:], max_sym, max_log)
		if !ok {
			return false
		}
		tbl_log^ = i8(log)
		pos^ += n
		return true
	case 3: // Repeat
		return tbl_log^ >= 0
	}
	return false
}

@(private = "file")
ensure_lit_scratch :: proc(st: ^Frame_State, regen: int) -> ([]u8, Error) {
	if len(st.lit_scratch) < regen {
		if rerr := non_zero_resize(&st.lit_scratch, regen); rerr != nil || len(st.lit_scratch) < regen {
			return nil, .Out_Of_Memory
		}
	}
	return st.lit_scratch[:regen], .None
}

// Decodes the Literals section of a Compressed_Block and returns a slice into either `block` (Raw) or `st.lit_scratch`.
@(private = "file")
decode_literals :: proc(
	st: ^Frame_State,
	block: []u8,
	max_block_out: int,
) -> (literals: []u8, consumed: int, err: Error) #no_bounds_check {
	if len(block) == 0 {
		return nil, 0, .Truncated_Input
	}
	lh0 := block[0]
	lit_type := lh0 & 3
	size_fmt := (lh0 >> 2) & 3

	switch lit_type {
	case 0, 1: // Raw_Literals_Block (0) or RLE_Literals_Block (1)
		regen: int
		hdr_len: int
		switch size_fmt {
		case 0, 2:
			regen = int(lh0 >> 3)
			hdr_len = 1
		case 1:
			if len(block) < 2 { return nil, 0, .Truncated_Input }
			regen = int(u32(lh0 >> 4) | (u32(block[1]) << 4))
			hdr_len = 2
		case 3:
			if len(block) < 3 { return nil, 0, .Truncated_Input }
			regen = int(u32(lh0 >> 4) | (u32(block[1]) << 4) | (u32(block[2]) << 12))
			hdr_len = 3
		}
		if regen > max_block_out {
			return nil, 0, .Malformed_Literals
		}
		if lit_type == 0 {
			if hdr_len + regen > len(block) {
				return nil, 0, .Truncated_Input
			}
			return block[hdr_len:][:regen], hdr_len + regen, .None
		}
		// RLE literals: 1 byte repeated `regen` times.
		if hdr_len + 1 > len(block) {
			return nil, 0, .Truncated_Input
		}
		dst, serr := ensure_lit_scratch(st, regen)
		if serr != .None {
			return nil, 0, serr
		}
		if regen > 0 {
			runtime.memset(raw_data(dst), i32(block[hdr_len]), regen)
		}
		return dst, hdr_len + 1, .None

	case 2, 3: // Compressed_Literals_Block (2) or Treeless_Literals_Block (3)
		regen, comp, hdr_len: int
		four_streams := size_fmt != 0
		switch size_fmt {
		case 0, 1:
			if len(block) < 3 { return nil, 0, .Truncated_Input }
			v := u32(lh0) | (u32(block[1]) << 8) | (u32(block[2]) << 16)
			regen = int((v >> 4) & 0x3FF)
			comp = int((v >> 14) & 0x3FF)
			hdr_len = 3
		case 2:
			if len(block) < 4 { return nil, 0, .Truncated_Input }
			v := u32(intrinsics.unaligned_load((^u32le)(raw_data(block))))
			regen = int((v >> 4) & 0x3FFF)
			comp = int((v >> 18) & 0x3FFF)
			hdr_len = 4
		case 3:
			if len(block) < 5 { return nil, 0, .Truncated_Input }
			v := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(block))))) | (u64(block[4]) << 32)
			regen = int((v >> 4) & 0x3FFFF)
			comp = int((v >> 22) & 0x3FFFF)
			hdr_len = 5
		}
		if regen > max_block_out || comp == 0 {
			return nil, 0, .Malformed_Literals
		}
		if hdr_len + comp > len(block) {
			return nil, 0, .Truncated_Input
		}
		payload := block[hdr_len:][:comp]
		tree_used := 0
		if lit_type == 2 {
			tu, ok := huf_read_table(&st.huf, payload)
			if !ok {
				return nil, 0, .Malformed_Huffman
			}
			tree_used = tu
		} else {
			if !st.huf.ready {
				return nil, 0, .Malformed_Huffman
			}
		}
		streams := payload[tree_used:]
		dst, serr := ensure_lit_scratch(st, regen)
		if serr != .None {
			return nil, 0, serr
		}
		if four_streams {
			if !huf_decode_4streams(&st.huf, streams, dst) {
				return nil, 0, .Malformed_Huffman
			}
		} else {
			if !huf_decode_stream(&st.huf, streams, dst) {
				return nil, 0, .Malformed_Huffman
			}
		}
		return dst, hdr_len + comp, .None
	}
	return nil, 0, .Malformed_Literals
}

// Syncs `out.len` to `dst_pos` before growing so bytes written through the raw pointer survive realloc.
@(private = "file")
grow_out :: #force_no_inline proc(
	out: ^[dynamic]u8,
	dst_pos: int,
	need_extra: int,
	has_limit: bool,
	max_total: u64,
) -> (base: [^]u8, out_cap: int, ok: bool) {
	if need_extra > max(int) - dst_pos {
		return nil, 0, false
	}
	min_need := dst_pos + need_extra
	slack_need := min_need + 16 if min_need <= max(int) - 16 else min_need
	(^runtime.Raw_Dynamic_Array)(out).len = dst_pos

	cur_cap := cap(out^)
	target := max(slack_need, 4096)
	if cur_cap > 0 {
		doubled := cur_cap * 2 if cur_cap <= max(int) / 2 else max(int)
		if doubled > target {
			target = doubled
		}
	}
	if has_limit {
		lim := int(min(max_total, u64(max(int))))
		lim_slack := lim + 16 if lim <= max(int) - 16 else lim
		if target > lim_slack {
			target = max(slack_need, lim_slack)
		}
	}
	if rerr := non_zero_reserve(out, target); rerr != nil || cap(out^) < min_need || raw_data(out^) == nil {
		return nil, 0, false
	}
	return raw_data(out^), cap(out^), true
}

// Cold fallback for overlapping matches with `offset < 16` or copies near the end of buffer capacity.
@(private = "file")
copy_match_slow :: #force_no_inline proc "contextless" (dst, src: [^]u8, off, n: int) #no_bounds_check {
	if off >= n {
		intrinsics.mem_copy_non_overlapping(dst, src, n)
		return
	}
	if off == 1 {
		runtime.memset(dst, i32(src[0]), n)
		return
	}
	// Copy initial period, then double with non-overlapping copies so large low-offset runs stay fast.
	for k in 0 ..< off {
		dst[k] = src[k]
	}
	copied := off
	for copied < n {
		step := min(copied, n - copied)
		intrinsics.mem_copy_non_overlapping(dst[copied:], dst, step)
		copied += step
	}
}

// Cold helper for dictionary matches and matches straddling the dictionary/frame boundary (RFC 8878 §3.1.1.5).
@(private = "file")
copy_from_dict :: #force_no_inline proc "contextless" (
	dst_base: [^]u8,
	frame_start: int,
	dst_pos: int,
	offset: u64,
	ml_i: int,
	window_size: u64,
	dict_content: []u8,
) -> bool #no_bounds_check {
	if len(dict_content) == 0 {
		return false
	}
	frame_written := u64(dst_pos - frame_start)
	// RFC 8878 §3.1.1.5: dictionary stays accessible (even for offsets > window_size) while frame_written <= window_size.
	if frame_written > window_size {
		return false
	}
	dict_back := offset - frame_written
	if dict_back == 0 || dict_back > u64(len(dict_content)) {
		return false
	}
	dict_idx := len(dict_content) - int(dict_back)
	from_dict := min(ml_i, int(dict_back))
	intrinsics.mem_copy_non_overlapping(dst_base[dst_pos:], raw_data(dict_content)[dict_idx:], from_dict)
	if from_dict < ml_i {
		rem := ml_i - from_dict
		// Guard against `int(offset)` wrap on 32-bit targets: when `offset >= rem`, the remainder cannot overlap.
		if offset >= u64(rem) {
			intrinsics.mem_copy_non_overlapping(dst_base[dst_pos + from_dict:], dst_base[frame_start:], rem)
		} else {
			copy_match_slow(dst_base[dst_pos + from_dict:], dst_base[frame_start:], int(offset), rem)
		}
	}
	return true
}

// Decodes one Compressed_Block and appends its output into `out`, enforcing both `max_block_out` and `max_total_out`.
@(private)
decode_compressed_block :: #force_no_inline proc(
	st: ^Frame_State,
	block: []u8,
	out: ^[dynamic]u8,
	frame_start: int,
	window_size: u64,
	max_block_out: int,
	has_limit: bool,
	max_total_out: u64,
) -> Error #no_bounds_check {
	literals, pos, lerr := decode_literals(st, block, max_block_out)
	if lerr != .None {
		return lerr
	}
	if pos >= len(block) {
		return .Truncated_Input
	}

	// Parse Number_of_Sequences (RFC 8878 §3.1.1.3.2).
	seq_b0 := int(block[pos])
	pos += 1
	num_seqs: int
	if seq_b0 == 0 {
		num_seqs = 0
	} else if seq_b0 < 128 {
		num_seqs = seq_b0
	} else if seq_b0 < 255 {
		if pos >= len(block) { return .Truncated_Input }
		num_seqs = ((seq_b0 - 128) << 8) + int(block[pos])
		pos += 1
	} else {
		if pos + 2 > len(block) { return .Truncated_Input }
		num_seqs = int(block[pos]) + (int(block[pos + 1]) << 8) + 0x7F00
		pos += 2
	}

	block_start := len(out)
	if num_seqs == 0 {
		if pos != len(block) {
			return .Malformed_Sequences
		}
		lit_n := len(literals)
		if has_limit && (u64(lit_n) > max_total_out || u64(block_start) > max_total_out - u64(lit_n)) {
			return .Output_Limit_Exceeded
		}
		if lit_n > 0 {
			dst_base := raw_data(out^)
			if cap(out^) - block_start < lit_n {
				ok: bool
				dst_base, _, ok = grow_out(out, block_start, lit_n, has_limit, max_total_out)
				if !ok {
					return .Out_Of_Memory
				}
			}
			intrinsics.mem_copy_non_overlapping(dst_base[block_start:], raw_data(literals), lit_n)
			(^runtime.Raw_Dynamic_Array)(out).len = block_start + lit_n
		}
		return .None
	}

	// Parse Symbol_Compression_Modes.
	if pos >= len(block) {
		return .Truncated_Input
	}
	modes := block[pos]
	pos += 1
	if (modes & 0x03) != 0 {
		return .Malformed_Sequences
	}
	ll_mode := (modes >> 6) & 3
	of_mode := (modes >> 4) & 3
	ml_mode := (modes >> 2) & 3

	if !read_seq_table(st.ll_entries[:], &st.ll_log, ll_mode, block, &pos, 35, 9, PREDEF_LL_ENTRIES[:], 6) {
		return .Malformed_Fse
	}
	if !read_seq_table(st.of_entries[:], &st.of_log, of_mode, block, &pos, 31, 8, PREDEF_OF_ENTRIES[:], 5) {
		return .Malformed_Fse
	}
	if !read_seq_table(st.ml_entries[:], &st.ml_log, ml_mode, block, &pos, 52, 9, PREDEF_ML_ENTRIES[:], 6) {
		return .Malformed_Fse
	}

	if pos >= len(block) {
		return .Truncated_Input
	}
	br, bok := bit_reader_init(block[pos:])
	if !bok {
		return .Malformed_Sequences
	}

	// Initialize FSE states in order: LL, OF, ML (max 9 + 8 + 9 = 26 <= 56 bits -> single refill).
	_ = bit_reader_refill(&br)
	ll_state := u32(bit_reader_read(&br, uint(st.ll_log)))
	of_state := u32(bit_reader_read(&br, uint(st.of_log)))
	ml_state := u32(bit_reader_read(&br, uint(st.ml_log)))
	if br.bits_consumed > 64 {
		return .Malformed_Sequences
	}

	// Combine block-size cap and global output cap into one per-sequence upper bound.
	eff_end := u64(block_start) + u64(max_block_out)
	if has_limit && max_total_out < eff_end {
		eff_end = max_total_out
	}

	dst_base := raw_data(out^)
	dst_pos := block_start
	dst_cap := cap(out^)
	lit_ptr := raw_data(literals)
	lit_rem := len(literals)
	rep0, rep1, rep2 := st.rep[0], st.rep[1], st.rep[2]
	ll_entries := &st.ll_entries
	of_entries := &st.of_entries
	ml_entries := &st.ml_entries

	for i in 0 ..< num_seqs {
		// Invariant: `read_seq_table` enforces `symbol <= max_sym` (35 / 31 / 52) and
		// `fse_build_table` guarantees every next state stays within `0 ..< 1 << tbl_log`.
		ll_e := ll_entries[ll_state]
		of_e := of_entries[of_state]
		ml_e := ml_entries[ml_state]
		ll_code := ll_e.symbol
		of_code := of_e.symbol
		ml_code := ml_e.symbol

		// Extra bits read order (RFC 8878 §3.1.1.3.2.1.2): Offset -> Match_Length -> Literal_Length.
		of_bits := uint(of_code)
		ml_bits := uint(ML_BITS[ml_code])
		ll_bits := uint(LL_BITS[ll_code])
		_ = bit_reader_refill(&br)
		of_val := (u64(1) << (of_bits & 31)) + bit_reader_read(&br, of_bits)
		if of_bits > 24 {
			if !bit_reader_refill(&br) {
				return .Malformed_Sequences
			}
		}
		ml := u64(ML_BASE[ml_code]) + bit_reader_read(&br, ml_bits)
		ll := u64(LL_BASE[ll_code]) + bit_reader_read(&br, ll_bits)
		if br.bits_consumed > 64 {
			return .Malformed_Sequences
		}

		// Update FSE states for all but the last sequence in order: LL -> ML -> OF (max 9 + 9 + 8 = 26 bits).
		if i + 1 < num_seqs {
			_ = bit_reader_refill(&br)
			ll_state = u32(ll_e.new_state) + u32(bit_reader_read(&br, uint(ll_e.num_bits)))
			ml_state = u32(ml_e.new_state) + u32(bit_reader_read(&br, uint(ml_e.num_bits)))
			of_state = u32(of_e.new_state) + u32(bit_reader_read(&br, uint(of_e.num_bits)))
			if br.bits_consumed > 64 {
				return .Malformed_Sequences
			}
		}

		// Resolve offset with repeat-offset history in registers (RFC 8878 §3.1.1.5).
		offset: u64
		if of_code > 1 {
			offset = of_val - 3
			rep2 = rep1
			rep1 = rep0
			rep0 = u32(offset)
		} else {
			rep_idx := of_val // 1, 2, or 3
			if ll == 0 {
				rep_idx += 1 // 2, 3, or 4
			}
			switch rep_idx {
			case 1:
				offset = u64(rep0)
			case 2:
				offset = u64(rep1)
				rep1 = rep0
				rep0 = u32(offset)
			case 3:
				offset = u64(rep2)
				rep2 = rep1
				rep1 = rep0
				rep0 = u32(offset)
			case 4:
				if rep0 <= 1 {
					return .Malformed_Sequences
				}
				offset = u64(rep0 - 1)
				rep2 = rep1
				rep1 = rep0
				rep0 = u32(offset)
			case:
				return .Malformed_Sequences
			}
		}

		// Check literal, block, and total output limits and grow `dst` if needed.
		if ll > u64(lit_rem) {
			return .Malformed_Sequences
		}
		add_bytes := ll + ml
		if add_bytes > eff_end || u64(dst_pos) > eff_end - add_bytes {
			if u64(dst_pos - block_start) + add_bytes > u64(max_block_out) {
				return .Malformed_Block
			}
			return .Output_Limit_Exceeded
		}
		add_i := int(add_bytes)
		if add_i > dst_cap - dst_pos {
			ok: bool
			dst_base, dst_cap, ok = grow_out(out, dst_pos, add_i, has_limit, max_total_out)
			if !ok {
				return .Out_Of_Memory
			}
		}

		ll_i := int(ll)
		if ll_i > 0 {
			if ll_i <= 16 && lit_rem >= 16 && dst_cap - dst_pos >= 16 {
				v := intrinsics.unaligned_load((^#simd[16]u8)(lit_ptr))
				intrinsics.unaligned_store((^#simd[16]u8)(dst_base[dst_pos:]), v)
			} else {
				intrinsics.mem_copy_non_overlapping(dst_base[dst_pos:], lit_ptr, ll_i)
			}
			dst_pos += ll_i
			lit_ptr = lit_ptr[ll_i:]
			lit_rem -= ll_i
		}

		// Validate match offset against written frame bytes and window_size, then copy match.
		// `offset - 1 >= frame_written` catches both `offset == 0` (wraps to max(u64)) and `offset > frame_written` in one branch.
		frame_written := u64(dst_pos - frame_start)
		ml_i := int(ml)
		if offset - 1 >= frame_written {
			if offset == 0 || !copy_from_dict(dst_base, frame_start, dst_pos, offset, ml_i, window_size, st.dict_content) {
				return .Malformed_Sequences
			}
			dst_pos += ml_i
			continue
		}
		if offset > window_size {
			return .Malformed_Sequences
		}
		off_i := int(offset)
		dst := dst_base[dst_pos:]
		src := dst_base[dst_pos - off_i:]

		if off_i >= 16 && dst_cap - dst_pos >= ml_i + 16 {
			// Safe for both non-overlapping and overlapping (`off_i >= 16`) matches:
			// each 16-byte load reads before `dst + k`, and writes stay within `dst_cap`.
			if ml_i <= 16 {
				v := intrinsics.unaligned_load((^#simd[16]u8)(src))
				intrinsics.unaligned_store((^#simd[16]u8)(dst), v)
			} else if ml_i > 64 && off_i >= ml_i {
				intrinsics.mem_copy_non_overlapping(dst, src, ml_i)
			} else {
				k := 0
				for k < ml_i {
					v := intrinsics.unaligned_load((^#simd[16]u8)(src[k:]))
					intrinsics.unaligned_store((^#simd[16]u8)(dst[k:]), v)
					k += 16
				}
			}
		} else if off_i >= 8 && dst_cap - dst_pos >= ml_i + 8 && ml_i <= 32 {
			k := 0
			for k < ml_i {
				v := intrinsics.unaligned_load((^u64)(src[k:]))
				intrinsics.unaligned_store((^u64)(dst[k:]), v)
				k += 8
			}
		} else if off_i == 1 && ml_i <= 16 && dst_cap - dst_pos >= 16 {
			w := u64(src[0]) * 0x0101010101010101
			intrinsics.unaligned_store((^u64)(dst), w)
			intrinsics.unaligned_store((^u64)(dst[8:]), w)
		} else {
			copy_match_slow(dst, src, off_i, ml_i)
		}
		dst_pos += ml_i
	}

	if !bit_reader_finished(&br) {
		return .Malformed_Sequences
	}

	if lit_rem > 0 {
		rem_u := u64(lit_rem)
		if rem_u > eff_end || u64(dst_pos) > eff_end - rem_u {
			if (dst_pos - block_start) + lit_rem > max_block_out {
				return .Malformed_Block
			}
			return .Output_Limit_Exceeded
		}
		if lit_rem > dst_cap - dst_pos {
			ok: bool
			dst_base, dst_cap, ok = grow_out(out, dst_pos, lit_rem, has_limit, max_total_out)
			if !ok {
				return .Out_Of_Memory
			}
		}
		intrinsics.mem_copy_non_overlapping(dst_base[dst_pos:], lit_ptr, lit_rem)
		dst_pos += lit_rem
	}

	st.rep = {rep0, rep1, rep2}
	(^runtime.Raw_Dynamic_Array)(out).len = dst_pos
	return .None
}
