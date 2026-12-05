package zstd

import "base:intrinsics"
import "base:runtime"

// Zstandard compressed block decoder: Literals section, Sequences section, repeat-offset history,
// and bounds-checked sequence execution (RFC 8878 §3.1.1.2 - §3.1.1.5).

@(private)
MAX_BLOCK_SIZE :: 128 * 1024 // RFC 8878 §3.1.1.2.3

// Persistent per-frame decompression state shared across blocks within one Zstandard frame.
// Allocated on the caller's allocator so stack usage stays tiny (~1 KB).
@(private)
Frame_State :: struct {
	huf:         Huf_Table,
	ll_tbl:      FSE_Table,
	of_tbl:      FSE_Table,
	ml_tbl:      FSE_Table,
	rep:         [3]u32,
	lit_scratch: [dynamic]u8,
}

@(private)
frame_state_init :: proc "contextless" (st: ^Frame_State, scratch_allocator: runtime.Allocator) {
	st.lit_scratch.allocator = scratch_allocator
}

@(private)
frame_state_destroy :: proc(st: ^Frame_State) {
	delete(st.lit_scratch)
	st.lit_scratch = {}
}

@(private)
frame_state_reset :: proc "contextless" (st: ^Frame_State) {
	st.huf.ready = false
	st.ll_tbl.ready = false
	st.of_tbl.ready = false
	st.ml_tbl.ready = false
	st.rep = {1, 4, 8}
}

@(private = "file")
read_seq_table :: proc "contextless" (
	tbl: ^FSE_Table,
	mode: u8,
	src: []u8,
	pos: ^int,
	max_sym: int,
	max_log: u8,
	predef: proc "contextless" (^FSE_Table),
) -> bool #no_bounds_check {
	switch mode {
	case 0: // Predefined
		predef(tbl)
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
		fse_build_rle(tbl, sym)
		return true
	case 2: // FSE_Compressed
		n, ok := fse_read_table(tbl, src[pos^:], max_sym, max_log)
		if !ok {
			return false
		}
		pos^ += n
		return true
	case 3: // Repeat
		return tbl.ready
	}
	return false
}

@(private = "file")
ensure_lit_scratch :: proc(st: ^Frame_State, regen: int) -> ([]u8, Error) {
	if len(st.lit_scratch) < regen {
		if rerr := resize(&st.lit_scratch, regen); rerr != nil {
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
		if regen > max_block_out || regen > MAX_BLOCK_SIZE {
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
		b := block[hdr_len]
		for i in 0 ..< regen {
			dst[i] = b
		}
		return dst, hdr_len + 1, .None

	case 2, 3: // Compressed_Literals_Block (2) or Treeless_Literals_Block (3)
		regen, comp, hdr_len: int
		four_streams := false
		switch size_fmt {
		case 0:
			if len(block) < 3 { return nil, 0, .Truncated_Input }
			v := u32(lh0) | (u32(block[1]) << 8) | (u32(block[2]) << 16)
			regen = int((v >> 4) & 0x3FF)
			comp = int((v >> 14) & 0x3FF)
			hdr_len = 3
			four_streams = false
		case 1:
			if len(block) < 3 { return nil, 0, .Truncated_Input }
			v := u32(lh0) | (u32(block[1]) << 8) | (u32(block[2]) << 16)
			regen = int((v >> 4) & 0x3FF)
			comp = int((v >> 14) & 0x3FF)
			hdr_len = 3
			four_streams = true
		case 2:
			if len(block) < 4 { return nil, 0, .Truncated_Input }
			v := u32(intrinsics.unaligned_load((^u32le)(raw_data(block))))
			regen = int((v >> 4) & 0x3FFF)
			comp = int((v >> 18) & 0x3FFF)
			hdr_len = 4
			four_streams = true
		case 3:
			if len(block) < 5 { return nil, 0, .Truncated_Input }
			v := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(block))))) | (u64(block[4]) << 32)
			regen = int((v >> 4) & 0x3FFFF)
			comp = int((v >> 22) & 0x3FFFF)
			hdr_len = 5
			four_streams = true
		}
		if regen > max_block_out || regen > MAX_BLOCK_SIZE || comp == 0 {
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

// Appends `n` bytes from `out[len(out)-offset:]` handling overlapping runs (`offset < n`).
@(private = "file")
append_match :: proc(out: ^[dynamic]u8, offset, n: int) -> Error #no_bounds_check {
	if n == 0 {
		return .None
	}
	old_len := len(out)
	if offset <= 0 || offset > old_len {
		return .Malformed_Sequences
	}
	if rerr := resize(out, old_len + n); rerr != nil {
		return .Out_Of_Memory
	}
	base := raw_data(out^)
	dst := base[old_len:]
	src_off := old_len - offset
	if offset >= n {
		intrinsics.mem_copy_non_overlapping(dst, base[src_off:], n)
	} else if offset == 1 {
		b := base[src_off]
		for i in 0 ..< n {
			dst[i] = b
		}
	} else {
		for i in 0 ..< n {
			dst[i] = base[src_off + i]
		}
	}
	return .None
}

// Decodes one Compressed_Block and appends its output into `out`, enforcing both `max_block_out` and `max_total_out`.
@(private)
decode_compressed_block :: proc(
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
		if len(literals) > max_block_out {
			return .Malformed_Block
		}
		if has_limit && (u64(len(literals)) > max_total_out || u64(len(out)) > max_total_out - u64(len(literals))) {
			return .Output_Limit_Exceeded
		}
		if len(literals) > 0 {
			if _, aerr := append(out, ..literals); aerr != nil {
				return .Out_Of_Memory
			}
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

	if !read_seq_table(&st.ll_tbl, ll_mode, block, &pos, 35, 9, fse_build_predefined_ll) {
		return .Malformed_Fse
	}
	if !read_seq_table(&st.of_tbl, of_mode, block, &pos, 31, 8, fse_build_predefined_of) {
		return .Malformed_Fse
	}
	if !read_seq_table(&st.ml_tbl, ml_mode, block, &pos, 52, 9, fse_build_predefined_ml) {
		return .Malformed_Fse
	}

	if pos >= len(block) {
		return .Truncated_Input
	}
	br, bok := bit_reader_init(block[pos:])
	if !bok {
		return .Malformed_Sequences
	}

	// Initialize FSE states in order: LL, OF, ML.
	init_bits := i64(st.ll_tbl.log) + i64(st.of_tbl.log) + i64(st.ml_tbl.log)
	if br.bits_left < init_bits {
		return .Malformed_Sequences
	}
	ll_state := u32(bit_read(&br, uint(st.ll_tbl.log)))
	of_state := u32(bit_read(&br, uint(st.of_tbl.log)))
	ml_state := u32(bit_read(&br, uint(st.ml_tbl.log)))

	lit_pos := 0
	for i in 0 ..< num_seqs {
		ll_e := st.ll_tbl.entries[ll_state]
		of_e := st.of_tbl.entries[of_state]
		ml_e := st.ml_tbl.entries[ml_state]
		ll_code := ll_e.symbol
		of_code := of_e.symbol
		ml_code := ml_e.symbol
		if ll_code > 35 || of_code > 31 || ml_code > 52 {
			return .Malformed_Sequences
		}

		// Extra bits read order (RFC 8878 §3.1.1.3.2.1.2): Offset -> Match_Length -> Literal_Length.
		of_bits := uint(of_code)
		ml_bits := uint(ML_BITS[ml_code])
		ll_bits := uint(LL_BITS[ll_code])
		if br.bits_left < i64(of_bits + ml_bits + ll_bits) {
			return .Malformed_Sequences
		}
		of_val := (u64(1) << of_bits) + bit_read(&br, of_bits)
		ml := u64(ML_BASE[ml_code]) + bit_read(&br, ml_bits)
		ll := u64(LL_BASE[ll_code]) + bit_read(&br, ll_bits)

		// Update FSE states for all but the last sequence in order: LL -> ML -> OF.
		if i + 1 < num_seqs {
			upd_bits := i64(ll_e.num_bits) + i64(ml_e.num_bits) + i64(of_e.num_bits)
			if br.bits_left < upd_bits {
				return .Malformed_Sequences
			}
			ll_state = u32(ll_e.new_state) + u32(bit_read(&br, uint(ll_e.num_bits)))
			ml_state = u32(ml_e.new_state) + u32(bit_read(&br, uint(ml_e.num_bits)))
			of_state = u32(of_e.new_state) + u32(bit_read(&br, uint(of_e.num_bits)))
		}

		// Resolve offset with repeat-offset history (RFC 8878 §3.1.1.5).
		offset: u64
		if of_code > 1 {
			offset = of_val - 3
			if offset == 0 || offset > u64(max(u32)) {
				return .Malformed_Sequences
			}
			st.rep[2] = st.rep[1]
			st.rep[1] = st.rep[0]
			st.rep[0] = u32(offset)
		} else {
			rep_idx := of_val // 1, 2, or 3
			if ll == 0 {
				rep_idx += 1 // 2, 3, or 4
			}
			switch rep_idx {
			case 1:
				offset = u64(st.rep[0])
			case 2:
				offset = u64(st.rep[1])
				st.rep[1] = st.rep[0]
				st.rep[0] = u32(offset)
			case 3:
				offset = u64(st.rep[2])
				st.rep[2] = st.rep[1]
				st.rep[1] = st.rep[0]
				st.rep[0] = u32(offset)
			case 4:
				if st.rep[0] <= 1 {
					return .Malformed_Sequences
				}
				offset = u64(st.rep[0] - 1)
				st.rep[2] = st.rep[1]
				st.rep[1] = st.rep[0]
				st.rep[0] = u32(offset)
			case:
				return .Malformed_Sequences
			}
		}

		// Bounds check literals, block output size, global memory/output limit, and window/frame distance.
		if ll > u64(len(literals) - lit_pos) {
			return .Malformed_Sequences
		}
		add_bytes := ll + ml
		block_grown := u64(len(out) - block_start) + add_bytes
		if block_grown > u64(max_block_out) {
			return .Malformed_Block
		}
		if has_limit && (add_bytes > max_total_out || u64(len(out)) > max_total_out - add_bytes) {
			return .Output_Limit_Exceeded
		}
		if ll > 0 {
			if _, aerr := append(out, ..literals[lit_pos:][:int(ll)]); aerr != nil {
				return .Out_Of_Memory
			}
			lit_pos += int(ll)
		}
		frame_written := u64(len(out) - frame_start)
		if offset == 0 || offset > frame_written || offset > window_size {
			return .Malformed_Sequences
		}
		if merr := append_match(out, int(offset), int(ml)); merr != .None {
			return merr
		}
	}

	if br.bits_left != 0 {
		return .Malformed_Sequences
	}

	// Copy any remaining trailing literals.
	rem := len(literals) - lit_pos
	if rem > 0 {
		if (len(out) - block_start) + rem > max_block_out {
			return .Malformed_Block
		}
		if has_limit && (u64(rem) > max_total_out || u64(len(out)) > max_total_out - u64(rem)) {
			return .Output_Limit_Exceeded
		}
		if _, aerr := append(out, ..literals[lit_pos:]); aerr != nil {
			return .Out_Of_Memory
		}
	}
	return .None
}
