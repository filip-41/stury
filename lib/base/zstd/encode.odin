package zstd

import "base:intrinsics"
import "base:runtime"
import "core:io"

// Pure-Odin RFC 8878 Zstandard encoder: one-shot `compress`/`compress_into` and
// bounded-memory streaming `Stream_Writer` (`io.Writer`), supporting levels 1..9,
// optional XXH64 content checksum, and optional formatted/raw `Dictionary`.

@(private = "file")
ENC_HASH_LOG :: 15
@(private = "file")
ENC_HASH_SIZE :: 1 << ENC_HASH_LOG
@(private = "file")
ENC_HASH_MASK :: ENC_HASH_SIZE - 1
@(private = "file")
ENC_CHAIN_LOG :: 17
@(private = "file")
ENC_CHAIN_SIZE :: 1 << ENC_CHAIN_LOG
@(private = "file")
ENC_CHAIN_MASK :: ENC_CHAIN_SIZE - 1
@(private = "file")
ENC_DEFAULT_WINDOW_LOG :: u8(18) // 256 KiB
@(private = "file")
ENC_MIN_WINDOW_LOG :: u8(10) // 1 KiB
@(private = "file")
ENC_MAX_WINDOW_LOG :: u8(22) // 4 MiB

Compress_Options :: struct {
	level:      int,         // 0 = default (3), clamped to 1..=9
	checksum:   bool,        // emit 32-bit XXH64 content checksum at end of frame
	dict:       ^Dictionary, // optional formatted or raw dictionary
	window_log: u8,          // 0 = default (18 = 256 KiB), clamped to 10..=22
}

@(private = "file")
Seq :: struct {
	ll:     u32,
	ml:     u32,
	of_val: u32,
}

@(private = "file")
Encoder_State :: struct {
	hash:           [ENC_HASH_SIZE]i32,
	chain:          []u16, // allocated lazily for levels >= 4
	rep:            [3]u32,
	prev_huf:       Huf_Enc_Table,
	literals:       [dynamic]u8,
	seqs:           [dynamic]Seq,
	block_buf:      [dynamic]u8,
	huf_buf:        [dynamic]u8,
	scratch:        [dynamic]u8,
	win_buf:        [dynamic]u8,
	hist_len:       int,
	window_size:    int,
	level:          int,
	single_segment: bool,
	allocator:      runtime.Allocator,
}

@(private = "file")
hash4 :: #force_inline proc "contextless" (p: [^]u8) -> u32 #no_bounds_check {
	v := u32(intrinsics.unaligned_load((^u32le)(p)))
	return (v * 2654435761) >> (32 - ENC_HASH_LOG)
}

@(private = "file")
encoder_state_init :: proc(opts: Compress_Options, single_segment: bool, allocator: runtime.Allocator) -> (es: ^Encoder_State, err: Error) {
	s, aerr := new(Encoder_State, allocator)
	if aerr != nil || s == nil {
		return nil, .Out_Of_Memory
	}
	s.allocator = allocator
	s.literals.allocator = allocator
	s.seqs.allocator = allocator
	s.block_buf.allocator = allocator
	s.huf_buf.allocator = allocator
	s.scratch.allocator = allocator
	s.win_buf.allocator = allocator

	lvl := opts.level if opts.level != 0 else 3
	s.level = clamp(lvl, 1, 9)
	wlog := opts.window_log if opts.window_log != 0 else ENC_DEFAULT_WINDOW_LOG
	wlog = clamp(wlog, ENC_MIN_WINDOW_LOG, ENC_MAX_WINDOW_LOG)
	s.window_size = 1 << wlog
	s.single_segment = single_segment

	if s.level >= 4 {
		chain, cerr := make([]u16, ENC_CHAIN_SIZE, allocator)
		if cerr != nil || len(chain) != ENC_CHAIN_SIZE {
			encoder_state_destroy(s)
			return nil, .Out_Of_Memory
		}
		s.chain = chain
	}

	for i in 0 ..< ENC_HASH_SIZE {
		s.hash[i] = -1
	}

	if opts.dict != nil && opts.dict.has_tables {
		s.rep = opts.dict.rep
	} else {
		s.rep = {1, 4, 8}
	}

	// Preload dictionary content into window history and seed hash table.
	if opts.dict != nil && len(opts.dict.content) > 0 {
		dict_content := opts.dict.content
		take := len(dict_content)
		if !single_segment && take > s.window_size {
			take = s.window_size
		}
		// Keep dictionary prefix bounded so single-segment hash indexing stays fast and memory-bounded.
		if single_segment && take > max(s.window_size, 256 * 1024) {
			take = max(s.window_size, 256 * 1024)
		}
		if take > 0 {
			if !append_bytes(&s.win_buf, dict_content[len(dict_content) - take:]) {
				encoder_state_destroy(s)
				return nil, .Out_Of_Memory
			}
			s.hist_len = take
			index_range(s, 0, take)
		}
	}

	return s, .None
}

@(private = "file")
encoder_state_destroy :: proc(es: ^Encoder_State) {
	if es == nil {
		return
	}
	alloc := es.allocator
	if len(es.chain) > 0 {
		delete(es.chain, alloc)
	}
	delete(es.literals)
	delete(es.seqs)
	delete(es.block_buf)
	delete(es.huf_buf)
	delete(es.scratch)
	delete(es.win_buf)
	free(es, alloc)
}

// Precondition: `pos + 4 <= len(es.win_buf)` and `len(es.win_buf) <= max(i32)`.
@(private = "file")
index_pos :: #force_inline proc "contextless" (es: ^Encoder_State, base: [^]u8, pos: int) #no_bounds_check {
	h := hash4(base[pos:])
	prev := es.hash[h]
	es.hash[h] = i32(pos)
	if len(es.chain) > 0 {
		delta := pos - int(prev)
		es.chain[pos & ENC_CHAIN_MASK] = u16(delta) if (prev >= 0 && delta > 0 && delta <= 65535) else 0
	}
}

@(private = "file")
index_range :: proc "contextless" (es: ^Encoder_State, start, end: int) #no_bounds_check {
	if end - start < 4 {
		return
	}
	base := raw_data(es.win_buf)
	limit := end - 3
	for p := start; p < limit; p += 1 {
		index_pos(es, base, p)
	}
}

@(private = "file")
match_len_at :: #force_inline proc "contextless" (base: [^]u8, a, b, end: int) -> int #no_bounds_check {
	k := 0
	rem := end - b
	for k + 8 <= rem {
		va := intrinsics.unaligned_load((^u64le)(base[a + k:]))
		vb := intrinsics.unaligned_load((^u64le)(base[b + k:]))
		diff := u64(va ~ vb)
		if diff != 0 {
			return k + int(intrinsics.count_trailing_zeros(diff) >> 3)
		}
		k += 8
	}
	for k < rem && base[a + k] == base[b + k] {
		k += 1
	}
	return k
}

@(private = "file")
find_best_match :: proc "contextless" (
	es: ^Encoder_State,
	base: [^]u8,
	pos: int,
	block_end: int,
	max_dist: int,
	max_probes: int,
) -> (best_len: int, best_off: int) #no_bounds_check {
	if pos + 4 > block_end || max_dist <= 0 {
		return 0, 0
	}
	min_pos := pos - max_dist
	if min_pos < 0 {
		min_pos = 0
	}

	h := hash4(base[pos:])
	cand := int(es.hash[h])
	if cand < min_pos || cand >= pos {
		return 0, 0
	}

	// Level 1..3: single hash-table probe.
	if es.level < 4 {
		if intrinsics.unaligned_load((^u32le)(base[cand:])) == intrinsics.unaligned_load((^u32le)(base[pos:])) {
			ml := 4 + match_len_at(base, cand + 4, pos + 4, block_end)
			return ml, pos - cand
		}
		return 0, 0
	}

	// Level 4..9: walk hash chain up to `max_probes`.
	target4 := intrinsics.unaligned_load((^u32le)(base[pos:]))
	probes := 0
	for cand >= min_pos && cand < pos && probes < max_probes {
		if intrinsics.unaligned_load((^u32le)(base[cand:])) == target4 {
			if best_len < 4 || base[cand + best_len - 1] == base[pos + best_len - 1] {
				ml := 4 + match_len_at(base, cand + 4, pos + 4, block_end)
				if ml > best_len {
					best_len = ml
					best_off = pos - cand
					if pos + best_len >= block_end || best_len >= 128 {
						break
					}
				}
			}
		}
		delta := int(es.chain[cand & ENC_CHAIN_MASK])
		if delta == 0 {
			break
		}
		cand -= delta
		probes += 1
	}
	return best_len, best_off
}

// Encodes repeat-offset value (1..3 for repeat, else off + 3) and updates `rep` per RFC 8878 §3.1.1.5.
@(private = "file")
encode_offset_and_update_rep :: proc "contextless" (rep: ^[3]u32, ll: u32, off: u32) -> u32 #no_bounds_check {
	if ll > 0 {
		if off == rep[0] {
			return 1
		}
		if off == rep[1] {
			rep[1] = rep[0]
			rep[0] = off
			return 2
		}
		if off == rep[2] {
			rep[2] = rep[1]
			rep[1] = rep[0]
			rep[0] = off
			return 3
		}
	} else {
		if off == rep[1] {
			rep[1] = rep[0]
			rep[0] = off
			return 1
		}
		if off == rep[2] {
			rep[2] = rep[1]
			rep[1] = rep[0]
			rep[0] = off
			return 2
		}
		if rep[0] > 1 && off == rep[0] - 1 {
			rep[2] = rep[1]
			rep[1] = rep[0]
			rep[0] = off
			return 3
		}
	}
	rep[2] = rep[1]
	rep[1] = rep[0]
	rep[0] = off
	return off + 3
}

@(private = "file")
lz77_parse_block :: proc(es: ^Encoder_State, block_start, block_len: int) -> bool #no_bounds_check {
	clear(&es.literals)
	clear(&es.seqs)
	if block_len == 0 {
		return true
	}

	base := raw_data(es.win_buf)
	block_end := block_start + block_len
	anchor := block_start
	pos := block_start

	max_probes: int
	use_lazy: bool
	switch es.level {
	case 1, 2, 3: max_probes = 1;  use_lazy = false
	case 4:       max_probes = 4;  use_lazy = false
	case 5:       max_probes = 8;  use_lazy = true
	case 6:       max_probes = 16; use_lazy = true
	case 7:       max_probes = 32; use_lazy = true
	case 8:       max_probes = 48; use_lazy = true
	case:         max_probes = 64; use_lazy = true
	}

	step_shift := uint(7) if es.level == 1 else (uint(6) if es.level == 2 else uint(0))

	for pos + 4 <= block_end {
		max_dist := pos if es.single_segment else min(pos, es.window_size)

		// Quick repeat-offset check at `rep[0]` (or `rep[1]` when `ll == 0`).
		ml, off := 0, 0
		cur_ll := pos - anchor
		rep_cand := int(es.rep[0]) if cur_ll > 0 else int(es.rep[1])
		if rep_cand > 0 && rep_cand <= max_dist && intrinsics.unaligned_load((^u32le)(base[pos - rep_cand:])) == intrinsics.unaligned_load((^u32le)(base[pos:])) {
			ml = 4 + match_len_at(base, pos - rep_cand + 4, pos + 4, block_end)
			off = rep_cand
		}

		if ml < 32 {
			hml, hoff := find_best_match(es, base, pos, block_end, max_dist, max_probes)
			if hml >= 4 && (hml > ml + 1 || ml == 0) {
				ml = hml
				off = hoff
			}
		}

		index_pos(es, base, pos)

		if ml < 4 {
			if step_shift > 0 {
				skip := 1 + ((pos - anchor) >> step_shift)
				pos += skip
			} else {
				pos += 1
			}
			continue
		}

		// Lazy matching: check if `pos + 1` yields a meaningfully longer match.
		if use_lazy && pos + 5 <= block_end && ml < 64 {
			next_max := (pos + 1) if es.single_segment else min(pos + 1, es.window_size)
			nml, noff := find_best_match(es, base, pos + 1, block_end, next_max, max_probes / 2)
			if nml >= ml + 2 {
				pos += 1
				index_pos(es, base, pos)
				ml = nml
				off = noff
			}
		}

		// Emit literal run `[anchor ..< pos]` + match `(ml, off)`.
		ll := pos - anchor
		if ll > 0 {
			if !append_bytes(&es.literals, es.win_buf[anchor:pos]) {
				return false
			}
		}
		of_val := encode_offset_and_update_rep(&es.rep, u32(ll), u32(off))
		old_seqs := len(es.seqs)
		if _, aerr := append(&es.seqs, Seq{ll = u32(ll), ml = u32(ml), of_val = of_val}); aerr != nil || len(es.seqs) != old_seqs + 1 {
			return false
		}

		// Index positions inside the matched region (capped at higher levels for speed).
		match_end := pos + ml
		idx_limit := min(match_end, block_end - 3)
		if es.level <= 3 {
			if pos + 1 < idx_limit {
				index_pos(es, base, pos + 1)
			}
			if match_end - 2 > pos + 1 && match_end - 2 < idx_limit {
				index_pos(es, base, match_end - 2)
			}
		} else {
			max_idx := pos + min(ml, 64 if es.level <= 6 else 256)
			if max_idx > idx_limit {
				max_idx = idx_limit
			}
			for ip := pos + 1; ip < max_idx; ip += 1 {
				index_pos(es, base, ip)
			}
		}

		pos = match_end
		anchor = pos
	}

	if anchor < block_end {
		if !append_bytes(&es.literals, es.win_buf[anchor:block_end]) {
			return false
		}
	}
	return true
}

// Chooses table mode (0 = Predefined, 1 = RLE, 2 = FSE_Compressed) for one sequence stream.
@(private = "file")
choose_seq_table :: proc(
	counts: []u32,
	total: u32,
	max_sym_limit: int,
	max_log: u8,
	predef: ^FSE_Enc_Table,
	out_tbl: ^FSE_Enc_Table,
	out_probs: []i16,
) -> (mode: u8, rle_sym: u8, fse_max_sym: int, fse_log: u8) #no_bounds_check {
	n_present := 0
	only_sym := u8(0)
	max_sym := 0
	for s in 0 ..= max_sym_limit {
		if counts[s] > 0 {
			n_present += 1
			only_sym = u8(s)
			max_sym = s
		}
	}
	if n_present == 1 {
		fse_build_rle_enc_table(out_tbl, only_sym)
		return 1, only_sym, 0, 0
	}

	// Predefined tables cover every symbol in `0..=predef.max_sym`.
	can_predef := max_sym <= int(predef.max_sym)

	// Build a normalized FSE table when sequence count justifies header overhead or predefined lacks a symbol.
	if total >= 128 || !can_predef {
		tlog, ok := fse_normalize_counts(out_probs, counts, total, max_sym, 5, max_log)
		if ok && fse_build_enc_table(out_tbl, out_probs[:max_sym + 1], tlog) {
			return 2, 0, max_sym, tlog
		}
	}

	out_tbl^ = predef^
	return 0, 0, 0, 0
}

@(private = "file")
encode_sequences_section :: proc(es: ^Encoder_State, dst: ^[dynamic]u8) -> bool #no_bounds_check {
	n := len(es.seqs)
	if n == 0 {
		return append_byte(dst, u8(0))
	}

	// Write Number_of_Sequences (RFC 8878 §3.1.1.3.2).
	if n < 128 {
		if !append_byte(dst, u8(n)) { return false }
	} else if n < 0x7F00 {
		b := [2]u8{u8((n >> 8) + 128), u8(n & 0xFF)}
		if !append_bytes(dst, b[:]) { return false }
	} else {
		v := n - 0x7F00
		b := [3]u8{u8(255), u8(v & 0xFF), u8((v >> 8) & 0xFF)}
		if !append_bytes(dst, b[:]) { return false }
	}

	ll_counts: [36]u32
	of_counts: [32]u32
	ml_counts: [53]u32
	for seq in es.seqs {
		llc, _, _ := ll_to_code(seq.ll)
		ofc, _, _ := of_to_code(seq.of_val)
		mlc, _, _ := ml_to_code(seq.ml)
		ll_counts[llc] += 1
		of_counts[ofc] += 1
		ml_counts[mlc] += 1
	}

	ll_tbl, of_tbl, ml_tbl: FSE_Enc_Table
	ll_probs: [36]i16
	of_probs: [32]i16
	ml_probs: [53]i16

	ll_mode, ll_rle, ll_max, ll_log := choose_seq_table(ll_counts[:], u32(n), 35, 9, &PREDEF_LL_ENC, &ll_tbl, ll_probs[:])
	of_mode, of_rle, of_max, of_log := choose_seq_table(of_counts[:], u32(n), 31, 8, &PREDEF_OF_ENC, &of_tbl, of_probs[:])
	ml_mode, ml_rle, ml_max, ml_log := choose_seq_table(ml_counts[:], u32(n), 52, 9, &PREDEF_ML_ENC, &ml_tbl, ml_probs[:])

	modes := (ll_mode << 6) | (of_mode << 4) | (ml_mode << 2)
	if !append_byte(dst, modes) {
		return false
	}

	// Write table headers in decoder read order: LL, OF, ML.
	switch ll_mode {
	case 1: if !append_byte(dst, ll_rle) { return false }
	case 2: if !fse_write_header(dst, ll_probs[:ll_max + 1], ll_max, ll_log) { return false }
	}
	switch of_mode {
	case 1: if !append_byte(dst, of_rle) { return false }
	case 2: if !fse_write_header(dst, of_probs[:of_max + 1], of_max, of_log) { return false }
	}
	switch ml_mode {
	case 1: if !append_byte(dst, ml_rle) { return false }
	case 2: if !fse_write_header(dst, ml_probs[:ml_max + 1], ml_max, ml_log) { return false }
	}

	// Encode sequences bitstream in exact reverse of decoder read order.
	bw := bit_writer_init(dst)
	last := es.seqs[n - 1]
	llc, llex, llb := ll_to_code(last.ll)
	ofc, ofex, ofb := of_to_code(last.of_val)
	mlc, mlex, mlb := ml_to_code(last.ml)

	ll_state := ll_tbl.init_state[llc]
	of_state := of_tbl.init_state[ofc]
	ml_state := ml_tbl.init_state[mlc]

	// Last sequence extra bits: LL, ML, OF (reverse of decoder's OF, ML, LL).
	bit_writer_add(&bw, u64(llex), uint(llb))
	bit_writer_add(&bw, u64(mlex), uint(mlb))
	bit_writer_add(&bw, u64(ofex), uint(ofb))

	for i := n - 2; i >= 0; i -= 1 {
		seq := es.seqs[i]
		llc, llex, llb = ll_to_code(seq.ll)
		ofc, ofex, ofb = of_to_code(seq.of_val)
		mlc, mlex, mlb = ml_to_code(seq.ml)

		// State update bits in reverse of decoder's LL, ML, OF -> write OF, ML, LL.
		fse_encode_symbol(&bw, &of_tbl, &of_state, ofc)
		fse_encode_symbol(&bw, &ml_tbl, &ml_state, mlc)
		fse_encode_symbol(&bw, &ll_tbl, &ll_state, llc)

		// Extra bits in reverse of decoder's OF, ML, LL -> write LL, ML, OF.
		bit_writer_add(&bw, u64(llex), uint(llb))
		bit_writer_add(&bw, u64(mlex), uint(mlb))
		bit_writer_add(&bw, u64(ofex), uint(ofb))
	}

	// Initial states in reverse of decoder's LL, OF, ML -> write ML, OF, LL.
	fse_flush_state(&bw, &ml_tbl, ml_state)
	fse_flush_state(&bw, &of_tbl, of_state)
	fse_flush_state(&bw, &ll_tbl, ll_state)

	return bit_writer_close(&bw)
}

@(private = "file")
append_block_header :: proc(dst: ^[dynamic]u8, last_block: bool, block_type: u32, block_size: int) -> bool {
	bh := (u32(1) if last_block else u32(0)) | (block_type << 1) | (u32(block_size) << 3)
	b := [3]u8{u8(bh), u8(bh >> 8), u8(bh >> 16)}
	return append_bytes(dst, b[:])
}

// Encodes `block_len` bytes currently appended at `es.win_buf[es.hist_len : es.hist_len + block_len]`,
// writing the complete block (3-byte header + payload) into `dst`, then slides `win_buf`.
@(private = "file")
encode_current_block :: proc(es: ^Encoder_State, dst: ^[dynamic]u8, block_len: int, last_block: bool) -> Error #no_bounds_check {
	block_start := es.hist_len
	block := es.win_buf[block_start : block_start + block_len]

	// Empty block (e.g. 0-byte input frame).
	if block_len == 0 {
		if !append_block_header(dst, last_block, 0, 0) {
			return .Out_Of_Memory
		}
		return .None
	}

	// RLE block fast path (all bytes equal).
	b0 := block[0]
	all_same := true
	for b in block[1:] {
		if b != b0 {
			all_same = false
			break
		}
	}
	if all_same && block_len >= 4 {
		if !append_block_header(dst, last_block, 1, block_len) {
			return .Out_Of_Memory
		}
		if !append_byte(dst, b0) {
			return .Out_Of_Memory
		}
		index_range(es, block_start, block_start + min(block_len, 256))
		slide_window(es, block_len)
		return .None
	}

	// Save state so Raw fallback leaves decoder-synchronized state untouched.
	saved_rep := es.rep
	saved_huf := es.prev_huf

	if !lz77_parse_block(es, block_start, block_len) {
		return .Out_Of_Memory
	}

	clear(&es.block_buf)
	ok := encode_literals_section(&es.block_buf, es.literals[:], &es.prev_huf, &es.huf_buf, &es.scratch)
	if ok {
		ok = encode_sequences_section(es, &es.block_buf)
	}

	if ok && len(es.block_buf) > 0 && len(es.block_buf) < block_len {
		if !append_block_header(dst, last_block, 2, len(es.block_buf)) {
			return .Out_Of_Memory
		}
		if !append_bytes(dst, es.block_buf[:]) {
			return .Out_Of_Memory
		}
	} else {
		// Incompressible block -> Raw block fallback, restoring persistent state.
		es.rep = saved_rep
		es.prev_huf = saved_huf
		if !append_block_header(dst, last_block, 0, block_len) {
			return .Out_Of_Memory
		}
		if !append_bytes(dst, block) {
			return .Out_Of_Memory
		}
	}

	slide_window(es, block_len)
	return .None
}

@(private = "file")
slide_window :: proc(es: ^Encoder_State, block_len: int) #no_bounds_check {
	total := es.hist_len + block_len
	keep := min(total, es.window_size)
	shift := total - keep
	if shift > 0 {
		if keep > 0 {
			intrinsics.mem_copy(raw_data(es.win_buf), raw_data(es.win_buf)[shift:], keep)
		}
		resize(&es.win_buf, keep)
		s32 := i32(shift)
		for i in 0 ..< ENC_HASH_SIZE {
			v := es.hash[i]
			es.hash[i] = v - s32 if v >= s32 else -1
		}
		if len(es.chain) > 0 && (shift & ENC_CHAIN_MASK) != 0 {
			intrinsics.mem_zero(raw_data(es.chain), len(es.chain) * size_of(u16))
		}
	}
	es.hist_len = keep
}

@(private = "file")
write_frame_header :: proc(
	dst: ^[dynamic]u8,
	single_segment: bool,
	has_fcs: bool,
	fcs: u64,
	window_log: u8,
	checksum: bool,
	dict_id: u32,
) -> bool {
	if !append_u32le(dst, MAGIC) {
		return false
	}

	fcs_flag: u8 = 0
	if has_fcs {
		if fcs < 256 && single_segment {
			fcs_flag = 0
		} else if fcs >= 256 && fcs < 65536 + 256 {
			fcs_flag = 1
		} else if fcs <= u64(max(u32)) {
			fcs_flag = 2
		} else {
			fcs_flag = 3
		}
	}

	dict_flag: u8 = 0
	if dict_id != 0 {
		if dict_id <= 0xFF {
			dict_flag = 1
		} else if dict_id <= 0xFFFF {
			dict_flag = 2
		} else {
			dict_flag = 3
		}
	}

	fhd := (fcs_flag << 6) | (u8(0x20) if single_segment else 0) | (u8(0x04) if checksum else 0) | dict_flag
	if !append_byte(dst, fhd) {
		return false
	}

	if !single_segment {
		wd := (window_log - 10) << 3
		if !append_byte(dst, wd) {
			return false
		}
	}

	switch dict_flag {
	case 1:
		if !append_byte(dst, u8(dict_id)) { return false }
	case 2:
		if !append_u16le(dst, u16(dict_id)) { return false }
	case 3:
		if !append_u32le(dst, dict_id) { return false }
	}

	if has_fcs {
		switch fcs_flag {
		case 0:
			if !append_byte(dst, u8(fcs)) { return false }
		case 1:
			if !append_u16le(dst, u16(fcs - 256)) { return false }
		case 2:
			if !append_u32le(dst, u32(fcs)) { return false }
		case 3:
			if !append_u64le(dst, fcs) { return false }
		}
	}
	return true
}

// Compresses `src` into a newly allocated Zstandard frame slice.
// Caller frees `out` with `delete(out, allocator)`.
@(require_results)
compress :: proc(src: []u8, opts := Compress_Options{}, allocator := context.allocator) -> (out: []u8, err: Error) {
	buf := make([dynamic]u8, allocator)
	err = compress_into(&buf, src, opts, allocator)
	if err != .None {
		delete(buf)
		return nil, err
	}
	shrink(&buf)
	return buf[:], .None
}

// Compresses `src` into a Zstandard frame, appending to `dst`.
// On error, `dst` is truncated back to its initial length.
@(require_results)
compress_into :: proc(dst: ^[dynamic]u8, src: []u8, opts := Compress_Options{}, scratch_allocator := context.allocator) -> (err: Error) {
	init_len := len(dst^)
	defer if err != .None {
		resize(dst, init_len)
	}

	wlog := opts.window_log if opts.window_log != 0 else ENC_DEFAULT_WINDOW_LOG
	wlog = clamp(wlog, ENC_MIN_WINDOW_LOG, ENC_MAX_WINDOW_LOG)
	// Use single-segment when input fits within DEFAULT_MAX_WINDOW_SIZE, unless caller explicitly capped window_log below len(src).
	single_seg := u64(len(src)) <= DEFAULT_MAX_WINDOW_SIZE
	if opts.window_log > 0 && u64(len(src)) > (u64(1) << wlog) {
		single_seg = false
	}
	dict_id := opts.dict.dict_id if opts.dict != nil else u32(0)

	if !write_frame_header(dst, single_seg, true, u64(len(src)), wlog, opts.checksum, dict_id) {
		return .Out_Of_Memory
	}

	if len(src) == 0 {
		if !append_block_header(dst, true, 0, 0) {
			return .Out_Of_Memory
		}
		if opts.checksum {
			if !append_u32le(dst, xxh64_checksum32(nil)) {
				return .Out_Of_Memory
			}
		}
		return .None
	}

	es, eerr := encoder_state_init(opts, single_seg, scratch_allocator)
	if eerr != .None {
		return eerr
	}
	defer encoder_state_destroy(es)

	// RFC 8878 §3.1.1.2.3: Block_Maximum_Size = min(Window_Size, 128 KB).
	max_block := MAX_BLOCK_SIZE if single_seg else min(MAX_BLOCK_SIZE, es.window_size)
	pos := 0
	for pos < len(src) {
		chunk_len := min(len(src) - pos, max_block)
		last := (pos + chunk_len) == len(src)
		if !append_bytes(&es.win_buf, src[pos : pos + chunk_len]) {
			return .Out_Of_Memory
		}
		if berr := encode_current_block(es, dst, chunk_len, last); berr != .None {
			return berr
		}
		pos += chunk_len
	}

	if opts.checksum {
		if !append_u32le(dst, xxh64_checksum32(src)) {
			return .Out_Of_Memory
		}
	}
	return .None
}

// Bounded-memory streaming Zstandard frame writer implementing `io.Writer`.
Stream_Writer :: struct {
	w:           io.Writer,
	es:          ^Encoder_State,
	out_buf:     [dynamic]u8,
	pending:     int,
	xxh:         XXH64_State,
	allocator:   runtime.Allocator,
	dict_id:     u32,
	window_log:  u8,
	checksum:    bool,
	header_sent: bool,
	closed:      bool,
	err:         Error,
	io_err:      io.Error,
}

@(require_results)
stream_writer_init :: proc(
	sw: ^Stream_Writer,
	w: io.Writer,
	opts := Compress_Options{},
	allocator := context.allocator,
) -> Error {
	sw^ = {}
	wlog := opts.window_log if opts.window_log != 0 else ENC_DEFAULT_WINDOW_LOG
	wlog = clamp(wlog, ENC_MIN_WINDOW_LOG, ENC_MAX_WINDOW_LOG)

	es, eerr := encoder_state_init(opts, false, allocator)
	if eerr != .None {
		return eerr
	}
	sw.w = w
	sw.es = es
	sw.out_buf.allocator = allocator
	sw.checksum = opts.checksum
	sw.dict_id = opts.dict.dict_id if opts.dict != nil else u32(0)
	sw.window_log = wlog
	sw.allocator = allocator
	if opts.checksum {
		xxh64_init(&sw.xxh)
	}
	return .None
}

stream_writer_destroy :: proc(sw: ^Stream_Writer) {
	if sw == nil {
		return
	}
	encoder_state_destroy(sw.es)
	sw.es = nil
	delete(sw.out_buf)
	sw.out_buf = {}
}

@(private = "file")
sw_write_all :: proc(sw: ^Stream_Writer, data: []u8) -> Error {
	rem := data
	for len(rem) > 0 {
		n, werr := io.write(sw.w, rem)
		if werr != nil {
			sw.io_err = werr
			sw.err = .Io_Error
			return .Io_Error
		}
		if n <= 0 {
			sw.io_err = .Short_Write
			sw.err = .Io_Error
			return .Io_Error
		}
		rem = rem[n:]
	}
	return .None
}

@(private = "file")
sw_flush_block :: proc(sw: ^Stream_Writer, last_block: bool) -> Error {
	clear(&sw.out_buf)
	if !sw.header_sent {
		if !write_frame_header(&sw.out_buf, false, false, 0, sw.window_log, sw.checksum, sw.dict_id) {
			sw.err = .Out_Of_Memory
			return .Out_Of_Memory
		}
		sw.header_sent = true
	}
	if berr := encode_current_block(sw.es, &sw.out_buf, sw.pending, last_block); berr != .None {
		sw.err = berr
		return berr
	}
	sw.pending = 0
	if last_block && sw.checksum {
		if !append_u32le(&sw.out_buf, xxh64_digest32(&sw.xxh)) {
			sw.err = .Out_Of_Memory
			return .Out_Of_Memory
		}
	}
	return sw_write_all(sw, sw.out_buf[:])
}

stream_writer_write :: proc(sw: ^Stream_Writer, data: []u8) -> (written: int, err: io.Error) {
	if sw == nil || sw.es == nil || sw.closed {
		return 0, .Closed
	}
	if sw.err != .None {
		return 0, sw.io_err if sw.io_err != nil else .Unexpected_EOF
	}
	if len(data) == 0 {
		return 0, nil
	}
	if sw.checksum {
		xxh64_update(&sw.xxh, data)
	}

	// RFC 8878 §3.1.1.2.3: Block_Maximum_Size = min(Window_Size, 128 KB).
	max_block := min(MAX_BLOCK_SIZE, sw.es.window_size)
	rem := data
	for len(rem) > 0 {
		// Flush a full buffered block only when more data arrives so the final block can set Last_Block=1 cleanly.
		if sw.pending == max_block {
			if ferr := sw_flush_block(sw, false); ferr != .None {
				return written, sw.io_err if sw.io_err != nil else .Short_Write
			}
		}
		take := min(len(rem), max_block - sw.pending)
		if !append_bytes(&sw.es.win_buf, rem[:take]) {
			sw.err = .Out_Of_Memory
			return written, .Short_Write
		}
		sw.pending += take
		rem = rem[take:]
		written += take
	}
	return written, nil
}

// Finishes the Zstandard frame (emitting the final block and optional XXH64 checksum).
@(require_results)
stream_writer_close :: proc(sw: ^Stream_Writer) -> Error {
	if sw == nil || sw.es == nil {
		return .None
	}
	if sw.closed {
		return sw.err
	}
	sw.closed = true
	if sw.err != .None {
		return sw.err
	}
	return sw_flush_block(sw, true)
}

@(private = "file")
sw_io_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	_ = offset
	_ = whence
	sw := (^Stream_Writer)(stream_data)
	#partial switch mode {
	case .Write:
		wn, werr := stream_writer_write(sw, p)
		return i64(wn), werr
	case .Close:
		cerr := stream_writer_close(sw)
		if cerr != .None {
			return 0, sw.io_err if sw.io_err != nil else .Short_Write
		}
		return 0, nil
	case .Query:
		return io.query_utility({.Write, .Close})
	}
	return 0, .Empty
}

// Returns an `io.Writer` backed by `sw`. Caller must still call `stream_writer_close` and `stream_writer_destroy`.
@(require_results)
stream_writer_io :: proc "contextless" (sw: ^Stream_Writer) -> io.Writer {
	return io.Writer{
		data      = sw,
		procedure = sw_io_proc,
	}
}
