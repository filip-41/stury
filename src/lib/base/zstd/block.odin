// `core:simd` is unused when `!ZSTD_HAS_SHUFFLE`.
#+vet !unused-imports
package zstd

import "base:intrinsics"
import "base:runtime"
import "core:simd"

@(private = "file")
ZSTD_IS_WASM :: ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32
@(private = "file")
ZSTD_HAS_SHUFFLE :: ODIN_ENDIAN == .Little && (ODIN_ARCH == .arm64 || (ODIN_ARCH == .amd64 && intrinsics.has_target_feature("ssse3")) || (ZSTD_IS_WASM && intrinsics.has_target_feature("simd128")))

when ZSTD_HAS_SHUFFLE {
	// 16-entry periodic shuffle masks for `1 <= off < 16` short-offset match copies.
	// Indexed over `[dst - 16, dst)` so `src[j % off]` maps to lane `(16 - off) + (j % off)` without reading ahead of `dst`.
	@(private = "file", rodata)
	SHORT_OFF_SHUF := [16]#simd[16]u8 {
		{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15},
		{15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15},
		{14, 15, 14, 15, 14, 15, 14, 15, 14, 15, 14, 15, 14, 15, 14, 15},
		{13, 14, 15, 13, 14, 15, 13, 14, 15, 13, 14, 15, 13, 14, 15, 13},
		{12, 13, 14, 15, 12, 13, 14, 15, 12, 13, 14, 15, 12, 13, 14, 15},
		{11, 12, 13, 14, 15, 11, 12, 13, 14, 15, 11, 12, 13, 14, 15, 11},
		{10, 11, 12, 13, 14, 15, 10, 11, 12, 13, 14, 15, 10, 11, 12, 13},
		{9, 10, 11, 12, 13, 14, 15, 9, 10, 11, 12, 13, 14, 15, 9, 10},
		{8, 9, 10, 11, 12, 13, 14, 15, 8, 9, 10, 11, 12, 13, 14, 15},
		{7, 8, 9, 10, 11, 12, 13, 14, 15, 7, 8, 9, 10, 11, 12, 13},
		{6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 6, 7, 8, 9, 10, 11},
		{5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 5, 6, 7, 8, 9},
		{4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 4, 5, 6, 7},
		{3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 3, 4, 5},
		{2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 2, 3},
		{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 1},
	}

	// Largest multiple of `off` <= 16 for each `1 <= off < 16` (`9..=16`).
	@(private = "file", rodata)
	SHORT_OFF_STEP := [16]u8{0, 16, 16, 15, 16, 15, 12, 14, 16, 9, 10, 11, 12, 13, 14, 15}
}

// Zstandard compressed block decoder: per-frame state, Sequences section, repeat-offset history,
// and bounds-checked sequence execution (RFC 8878 §3.1.1.2 - §3.1.1.5).

@(private)
MAX_BLOCK_SIZE :: 128 * 1024 // RFC 8878 §3.1.1.2.3

// Persistent per-frame decompression state shared across blocks within one Zstandard frame.
// Allocated on the caller's allocator so stack usage stays tiny.
// FSE entry tables sit at fixed 64-byte-multiple offsets `< 4096` relative to `st`; `huf` sits last
// because it is only touched in `decode_literals`.
@(private)
Frame_State :: struct {
	ll_entries:   [512]FSE_Entry,
	of_entries:   [256]FSE_Entry,
	ml_entries:   [512]FSE_Entry,
	rep:          [3]u32,
	ll_log:       i8, // -1 = not ready; 0..=9 = active accuracy log
	of_log:       i8, // -1 = not ready; 0..=8 = active accuracy log
	ml_log:       i8, // -1 = not ready; 0..=9 = active accuracy log
	dict_content: []u8,
	lit_scratch:  [dynamic]u8,
	huf:          Huf_Table,
}
#assert(offset_of(Frame_State, ll_entries) == 0)
#assert(offset_of(Frame_State, of_entries) == 2048)
#assert(offset_of(Frame_State, ml_entries) == 3072)

@(private)
frame_state_reset :: proc "contextless" (st: ^Frame_State, dict: ^Dictionary = nil) {
	st.dict_content = dict.content if dict != nil else nil
	if dict != nil && dict.tables != nil {
		t := dict_tables(dict)
		st.huf.log = t.huf.log
		if t.huf.log != 0 {
			intrinsics.mem_copy_non_overlapping(raw_data(st.huf.entries[:]), raw_data(t.huf.entries[:]), (1 << uint(t.huf.log)) * size_of(t.huf.entries[0]))
		}
		intrinsics.mem_copy_non_overlapping(raw_data(st.ll_entries[:]), raw_data(t.ll_entries[:]), (1 << uint(t.ll_log)) * size_of(FSE_Entry))
		intrinsics.mem_copy_non_overlapping(raw_data(st.of_entries[:]), raw_data(t.of_entries[:]), (1 << uint(t.of_log)) * size_of(FSE_Entry))
		intrinsics.mem_copy_non_overlapping(raw_data(st.ml_entries[:]), raw_data(t.ml_entries[:]), (1 << uint(t.ml_log)) * size_of(FSE_Entry))
		st.ll_log = t.ll_log
		st.of_log = t.of_log
		st.ml_log = t.ml_log
		st.rep = t.rep
		return
	}
	st.huf.log = 0
	st.ll_log = -1
	st.of_log = -1
	st.ml_log = -1
	st.rep = {1, 4, 8}
}

// Preconditions: `0 <= pos^ <= len(src)` and `len(dst_buf) >= max(len(predef), 1 << max_log)`.
@(private = "file", require_results)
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

// Syncs `out.len` to `dst_pos` before growing so bytes written through the raw pointer survive realloc.
@(private, require_results)
grow_out :: #force_no_inline proc(
	out: ^[dynamic]u8,
	dst_pos: int,
	need_extra: int,
	max_total: u64,
	slack := true,
	min_floor := true,
) -> (base: [^]u8, out_cap: int, ok: bool) {
	if need_extra > max(int) - dst_pos {
		return nil, 0, false
	}
	min_need := dst_pos + need_extra
	pad := 16 if slack else 0
	slack_need := min_need + pad if min_need <= max(int) - pad else min_need
	(^runtime.Raw_Dynamic_Array)(out).len = dst_pos

	cur_cap := cap(out^)
	target := max(slack_need, 4096) if min_floor else slack_need
	if cur_cap > 0 {
		doubled := cur_cap * 2 if cur_cap <= max(int) / 2 else max(int)
		if doubled > target {
			target = doubled
		}
	}
	if max_total < u64(max(int)) {
		lim := int(max_total)
		lim_slack := lim + pad if lim <= max(int) - pad else lim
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
// Preconditions: `off >= 1`, `n >= 1`, `dst == src + off`, and `[src, dst + n)` is valid.
@(private = "file")
copy_match_slow :: #force_no_inline proc "contextless" (dst, src: [^]u8, off: u64, n: int) #no_bounds_check {
	if off >= u64(n) {
		intrinsics.mem_copy_non_overlapping(dst, src, n)
		return
	}
	off_i := int(off)
	if off_i == 1 {
		runtime.memset(dst, i32(src[0]), n)
		return
	}
	// Copy initial period (`dst == src + off_i`, so `[src, src + off_i)` and `[dst, dst + off_i)` are disjoint),
	// then double with non-overlapping copies so large low-offset runs stay fast.
	intrinsics.mem_copy_non_overlapping(dst, src, off_i)
	copied := off_i
	for copied < n {
		step := min(copied, n - copied)
		intrinsics.mem_copy_non_overlapping(dst[copied:], dst, step)
		copied += step
	}
}

// Cold helper for dictionary matches and matches straddling the dictionary/frame boundary (RFC 8878 §3.1.1.5).
// Preconditions: `0 <= frame_start <= dst_pos`, `dst_pos + ml_i <= cap(out)`, `ml_i >= 1`, `offset > u64(dst_pos - frame_start)`.
@(private = "file", require_results)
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
		copy_match_slow(dst_base[dst_pos + from_dict:], dst_base[frame_start:], offset, ml_i - from_dict)
	}
	return true
}

// Cold block/output metadata passed by pointer to `execute_sequences` so the hot loop stays off the stack.
@(private = "file")
Block_Exec_Ctx :: struct {
	out:           ^[dynamic]u8,
	frame_start:   int,
	block_start:   int,
	window_size:   u64,
	max_block_out: int,
	eff_end:       u64,
	max_total_out: u64,
}

@(private = "file", require_results)
block_or_limit_error :: #force_no_inline proc "contextless" (ctx: ^Block_Exec_Ctx, dst_pos: int, add: u64) -> Error {
	if u64(dst_pos - ctx.block_start) + add > u64(ctx.max_block_out) {
		return .Malformed_Block
	}
	return .Output_Limit_Exceeded
}

// Appends remaining literals at `dst_pos`, checking block/total output limits, growing `out` if needed,
// and committing `out.len`. Preconditions: `0 <= block_start <= dst_pos <= cap(out^)`, `lit_rem >= 0`.
@(private = "file", require_results)
append_literals_tail :: #force_no_inline proc(
	ctx: ^Block_Exec_Ctx,
	dst_pos: int,
	lit_ptr: [^]u8,
	lit_rem: int,
) -> Error #no_bounds_check {
	if lit_rem > 0 {
		rem_u := u64(lit_rem)
		if rem_u > ctx.eff_end || u64(dst_pos) > ctx.eff_end - rem_u {
			return block_or_limit_error(ctx, dst_pos, rem_u)
		}
		dst_base := raw_data(ctx.out^)
		if lit_rem > cap(ctx.out^) - dst_pos {
			ok: bool
			dst_base, _, ok = grow_out(ctx.out, dst_pos, lit_rem, ctx.max_total_out)
			if !ok {
				return .Out_Of_Memory
			}
		}
		intrinsics.mem_copy_non_overlapping(dst_base[dst_pos:], lit_ptr, lit_rem)
	}
	(^runtime.Raw_Dynamic_Array)(ctx.out).len = dst_pos + lit_rem
	return .None
}

// Hot sequence-decoding and execution loop isolated from block/literals setup to keep register pressure low.
// Preconditions: `num_seqs >= 1`, active FSE tables validated by `read_seq_table`, `0 <= ctx.frame_start <= ctx.block_start == len(ctx.out^)`.
@(private = "file", require_results)
execute_sequences :: #force_no_inline proc(
	st: ^Frame_State,
	br_ptr: ^Bit_Reader,
	num_seqs: int,
	literals: []u8,
	ctx: ^Block_Exec_Ctx,
) -> Error #no_bounds_check {
	br := br_ptr^

	// Initialize FSE states in order: LL, OF, ML (max 9 + 8 + 9 = 26 <= 56 bits -> single refill).
	_ = bit_reader_refill(&br)
	ll_state := u32(bit_reader_read(&br, uint(st.ll_log)))
	of_state := u32(bit_reader_read(&br, uint(st.of_log)))
	ml_state := u32(bit_reader_read(&br, uint(st.ml_log)))
	if br.bits_consumed > 64 {
		return .Malformed_Sequences
	}

	dst_base := raw_data(ctx.out^)
	dst_pos := ctx.block_start
	dst_cap := cap(ctx.out^)
	eff_cap := int(min(u64(dst_cap), ctx.eff_end))
	frame_start := ctx.frame_start
	window_size := ctx.window_size
	lit_ptr := raw_data(literals)
	lit_rem := len(literals)
	rep0, rep1, rep2 := st.rep[0], st.rep[1], st.rep[2]

	for rem := num_seqs; rem > 0; rem -= 1 {
		// Invariant: `read_seq_table` enforces `symbol <= max_sym` (35 / 31 / 52) and
		// `fse_build_table` guarantees every next state stays within `0 ..< 1 << tbl_log`.
		ll_e := st.ll_entries[ll_state]
		of_e := st.of_entries[of_state]
		ml_e := st.ml_entries[ml_state]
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
		if rem > 1 {
			_ = bit_reader_refill(&br)
			ll_state = u32(ll_e.new_state) + u32(bit_reader_read(&br, uint(ll_e.num_bits)))
			ml_state = u32(ml_e.new_state) + u32(bit_reader_read(&br, uint(ml_e.num_bits)))
			of_state = u32(of_e.new_state) + u32(bit_reader_read(&br, uint(of_e.num_bits)))
			if br.bits_consumed > 64 {
				return .Malformed_Sequences
			}
		}

		// Resolve offset with repeat-offset history (RFC 8878 §3.1.1.5).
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
			}
		}

		// Check literal count and combined block/output/capacity cap (`eff_cap = min(dst_cap, eff_end)`).
		if ll > u64(lit_rem) {
			return .Malformed_Sequences
		}
		add_bytes := ll + ml
		if add_bytes > u64(eff_cap - dst_pos) {
			if add_bytes > ctx.eff_end || u64(dst_pos) > ctx.eff_end - add_bytes {
				return block_or_limit_error(ctx, dst_pos, add_bytes)
			}
			ok: bool
			dst_base, dst_cap, ok = grow_out(ctx.out, dst_pos, int(add_bytes), ctx.max_total_out)
			if !ok {
				return .Out_Of_Memory
			}
			eff_cap = int(min(u64(dst_cap), ctx.eff_end))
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
		} else {
			when ZSTD_HAS_SHUFFLE {
				if dst_pos >= 16 && ml_i <= 128 && dst_cap - dst_pos >= ml_i + 16 {
					// Load strictly from initialized `[dst - 16, dst)` so we never read ahead of `dst` (MSan/poison safe).
					v := intrinsics.unaligned_load((^#simd[16]u8)(dst_base[dst_pos - 16:]))
					pat := simd.runtime_swizzle(v, SHORT_OFF_SHUF[off_i])
					intrinsics.unaligned_store((^#simd[16]u8)(dst), pat)
					if ml_i > 16 {
						step := int(SHORT_OFF_STEP[off_i])
						k := step
						for {
							intrinsics.unaligned_store((^#simd[16]u8)(dst[k:]), pat)
							k += step
							if k >= ml_i {
								break
							}
						}
					}
				} else {
					copy_match_slow(dst, src, u64(off_i), ml_i)
				}
			} else {
				if off_i >= 8 && dst_cap - dst_pos >= ml_i + 8 && ml_i <= 32 {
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
					copy_match_slow(dst, src, u64(off_i), ml_i)
				}
			}
		}
		dst_pos += ml_i
	}

	if !bit_reader_finished(&br) {
		return .Malformed_Sequences
	}

	if err := append_literals_tail(ctx, dst_pos, lit_ptr, lit_rem); err != .None {
		return err
	}
	st.rep = {rep0, rep1, rep2}
	return .None
}

// Decodes one Compressed_Block and appends its output into `out`, enforcing both `max_block_out` and `max_total_out`.
// Preconditions: `0 <= frame_start <= len(out^)` and `0 <= max_block_out <= MAX_BLOCK_SIZE`.
@(private, require_results)
decode_compressed_block :: #force_no_inline proc(
	st: ^Frame_State,
	block: []u8,
	out: ^[dynamic]u8,
	frame_start: int,
	window_size: u64,
	max_block_out: int,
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
	if seq_b0 < 128 {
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

	block_start := len(out^)
	eff_end := min(u64(block_start) + u64(max_block_out), max_total_out)
	ctx := Block_Exec_Ctx{
		out           = out,
		frame_start   = frame_start,
		block_start   = block_start,
		window_size   = window_size,
		max_block_out = max_block_out,
		eff_end       = eff_end,
		max_total_out = max_total_out,
	}

	if num_seqs == 0 {
		if pos != len(block) {
			return .Malformed_Sequences
		}
		return append_literals_tail(&ctx, block_start, raw_data(literals), len(literals))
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
	return execute_sequences(st, &br, num_seqs, literals, &ctx)
}
