package zstd

import "base:intrinsics"
import "base:runtime"

// Canonical length-limited Huffman encoder (RFC 8878 §4.2) with direct 4-bit and
// 2-state FSE-compressed weight headers, 1-stream and 4-stream emission, and treeless reuse.

@(private = "file")
Huf_Enc_Sym :: bit_field u16 {
	code: u16 | 12,
	bits: u16 | 4,
}
#assert(size_of(Huf_Enc_Sym) == 2)

@(private)
Huf_Enc_Table :: struct {
	syms:  [256]Huf_Enc_Sym,
	ready: bool,
}

@(private = "file")
Huf_Node :: struct {
	freq:   u32,
	parent: i16,
	sym:    i16, // >= 0 for leaf, -1 for internal
}

// Builds a canonical length-limited (`<= HUF_MAX_LOG` bits) Huffman table from `freqs[0..255]`
// and writes RFC 8878 weights into `weights`. Returns false if fewer than 2 symbols are present.
// Caller invariant: `sum(freqs) <= max(u32)` (blocks are capped at `MAX_BLOCK_SIZE = 128 KiB`).
@(private = "file")
huf_build_enc_table :: proc "contextless" (tbl: ^Huf_Enc_Table, weights: ^[256]u8, freqs: ^[256]u32) -> (max_sym: int, ok: bool) #no_bounds_check {
	tbl^ = {}
	nodes: [512]Huf_Node = ---
	leaf_count := 0

	for s in 0 ..< 256 {
		weights[s] = 0
		if freqs[s] > 0 {
			nodes[leaf_count] = Huf_Node{freq = freqs[s], parent = -1, sym = i16(s)}
			leaf_count += 1
			max_sym = s
		}
	}
	if leaf_count < 2 {
		return 0, false
	}

	// Sort leaves by ascending frequency (insertion sort on <= 256 elements).
	for i in 1 ..< leaf_count {
		key := nodes[i]
		j := i - 1
		for j >= 0 && nodes[j].freq > key.freq {
			nodes[j + 1] = nodes[j]
			j -= 1
		}
		nodes[j + 1] = key
	}

	// Build the Huffman tree via two-queue merge (O(N), no heap allocation).
	leaf_idx := 0
	int_read := leaf_count
	int_write := leaf_count

	for (leaf_count - leaf_idx) + (int_write - int_read) > 1 {
		pick: [2]int
		for k in 0 ..< 2 {
			if leaf_idx < leaf_count && (int_read >= int_write || nodes[leaf_idx].freq <= nodes[int_read].freq) {
				pick[k] = leaf_idx
				leaf_idx += 1
			} else {
				pick[k] = int_read
				int_read += 1
			}
		}
		parent_idx := int_write
		nodes[parent_idx] = Huf_Node{freq = nodes[pick[0]].freq + nodes[pick[1]].freq, parent = -1, sym = -1}
		nodes[pick[0]].parent = i16(parent_idx)
		nodes[pick[1]].parent = i16(parent_idx)
		int_write += 1
	}

	lengths: [256]u8 = ---
	max_len := u8(0)
	for i in 0 ..< leaf_count {
		depth := u8(0)
		cur := i
		for nodes[cur].parent >= 0 {
			depth += 1
			cur = int(nodes[cur].parent)
		}
		lengths[i] = depth
		if depth > max_len {
			max_len = depth
		}
	}

	// Enforce `max_len <= HUF_MAX_LOG` (11) while keeping exact Kraft sum `1 << 11`.
	if max_len > HUF_MAX_LOG {
		kraft := u32(0)
		limit := u32(1) << HUF_MAX_LOG
		for i in 0 ..< leaf_count {
			if lengths[i] > HUF_MAX_LOG {
				lengths[i] = HUF_MAX_LOG
			}
			kraft += u32(1) << (HUF_MAX_LOG - lengths[i])
		}
		// Clamping long codes increases Kraft weight; lengthen the lowest-frequency code until `kraft <= limit`.
		for kraft > limit {
			for i in 0 ..< leaf_count {
				if lengths[i] < HUF_MAX_LOG {
					kraft -= u32(1) << (HUF_MAX_LOG - lengths[i] - 1)
					lengths[i] += 1
					if kraft <= limit { break }
				}
			}
		}
		// If lengthening overshot (`kraft < limit`), shorten the highest-frequency symbol whose gain fits.
		for kraft < limit {
			for i := leaf_count - 1; i >= 0; i -= 1 {
				if lengths[i] > 1 {
					gain := u32(1) << (HUF_MAX_LOG - lengths[i])
					if kraft + gain <= limit {
						lengths[i] -= 1
						kraft += gain
						if kraft == limit { break }
					}
				}
			}
		}
		max_len = 0
		for i in 0 ..< leaf_count {
			if lengths[i] > max_len {
				max_len = lengths[i]
			}
		}
	}

	// Convert bit lengths to RFC 8878 weights (`w = max_len + 1 - nb`) and assign canonical codes.
	rank_count: [HUF_MAX_LOG + 1]u32
	for i in 0 ..< leaf_count {
		s := int(nodes[i].sym)
		w := max_len + 1 - lengths[i]
		weights[s] = w
		rank_count[w] += 1
	}

	rank_start: [HUF_MAX_LOG + 1]u32 = ---
	cur := u32(0)
	for w in 1 ..= uint(max_len) {
		rank_start[w] = cur
		cur += rank_count[w] << (w - 1)
	}
	if cur != (u32(1) << max_len) {
		return 0, false
	}

	for s in 0 ..= max_sym {
		w := weights[s]
		if w == 0 {
			continue
		}
		start := rank_start[w]
		rank_start[w] = start + (u32(1) << (w - 1))
		tbl.syms[s] = Huf_Enc_Sym{code = u16(start >> (w - 1)), bits = u16(max_len + 1 - w)}
	}

	tbl.ready = true
	return max_sym, true
}

// Encodes Huffman weights into `scratch` using 2-state interleaved FSE (`header < 128`, RFC 8878 §4.2.1.2).
@(private = "file")
huf_write_weights_fse :: proc(weights: []u8, scratch: ^[dynamic]u8) -> bool #no_bounds_check {
	n := len(weights)
	if n < 2 || n > 255 {
		return false
	}
	counts: [HUF_MAX_LOG + 1]u32
	max_w := 0
	for w in weights {
		if int(w) > HUF_MAX_LOG {
			return false
		}
		counts[w] += 1
		if int(w) > max_w {
			max_w = int(w)
		}
	}

	probs: [HUF_MAX_LOG + 1]i16
	fse_log, nok := fse_normalize_counts(probs[:], counts[:], u32(n), max_w, 6)
	if !nok {
		return false
	}
	fse_tbl: FSE_Enc_Table
	if !fse_build_enc_table(&fse_tbl, probs[:max_w + 1], fse_log) {
		return false
	}

	clear(scratch)
	if !fse_write_header(scratch, probs[:max_w + 1], fse_log) {
		return false
	}

	bw := bit_writer_init(scratch)
	st1, st2: u16
	idx: int

	// Pair symbols in reverse so side 0 decodes even indices and side 1 decodes odd indices.
	// `fse_normalize_counts` requires `n_present >= 2`, so every present symbol has `prob <= table_size - 1`
	// and `fse_init_state` guarantees `num_bits >= 1` on the penultimate weight, stopping the decoder at `n`.
	if (n & 1) == 0 {
		st1 = fse_init_state(&fse_tbl, weights[n - 2])
		st2 = fse_init_state(&fse_tbl, weights[n - 1])
		idx = n - 3
	} else {
		// Odd `n`: decoder reads side0(n-3), side1(n-2), then emits final st1 = n-1 on overflow.
		st1 = fse_init_state(&fse_tbl, weights[n - 1])
		st2 = fse_init_state(&fse_tbl, weights[n - 2])
		fse_encode_symbol(&bw, &fse_tbl, &st1, weights[n - 3])
		idx = n - 4
	}
	for idx >= 1 {
		fse_encode_symbol(&bw, &fse_tbl, &st2, weights[idx])
		fse_encode_symbol(&bw, &fse_tbl, &st1, weights[idx - 1])
		idx -= 2
	}

	// Decoder initializes `st1` then `st2`, so write `st2` then `st1`.
	fse_flush_state(&bw, &fse_tbl, st2)
	fse_flush_state(&bw, &fse_tbl, st1)
	if !bit_writer_close(&bw) {
		return false
	}
	return len(scratch^) > 0 && len(scratch^) < 128
}

// Serializes the Huffman tree description into `out`, picking the smaller of direct 4-bit
// (`len(weights) <= 128`) and 2-state FSE-compressed weights. Caller passes `weights[:max_sym]`.
@(private = "file")
huf_write_table_header :: proc(out: ^[128]u8, weights: []u8, scratch: ^[dynamic]u8) -> (int, bool) #no_bounds_check {
	num_weights := len(weights)
	if num_weights < 1 || num_weights > 255 {
		return 0, false
	}
	direct_ok := num_weights <= 128
	direct_size := 1 + (num_weights + 1) / 2

	// Try FSE when required (`num_weights > 128`) or likely smaller (`num_weights >= 16`).
	if !direct_ok || num_weights >= 16 {
		if huf_write_weights_fse(weights, scratch) {
			fse_total := 1 + len(scratch^)
			if !direct_ok || fse_total < direct_size {
				out[0] = u8(len(scratch^))
				copy(out[1:], scratch^[:])
				return fse_total, true
			}
		}
	}

	if !direct_ok {
		return 0, false
	}
	out[0] = u8(127 + num_weights)
	pos := 1
	for i := 0; i < num_weights; i += 2 {
		hi := weights[i] << 4
		lo := weights[i + 1] if i + 1 < num_weights else u8(0)
		out[pos] = hi | lo
		pos += 1
	}
	return pos, true
}

// Verifies `tbl` covers every symbol with `freqs[s] > 0` and returns the total encoded bit count.
@(private = "file")
huf_table_covers :: proc "contextless" (tbl: ^Huf_Enc_Table, freqs: ^[256]u32) -> (bits: u64, ok: bool) #no_bounds_check {
	if !tbl.ready {
		return 0, false
	}
	for f, s in freqs {
		if f > 0 {
			nb := tbl.syms[s].bits
			if nb == 0 {
				return 0, false
			}
			bits += u64(f) * u64(nb)
		}
	}
	return bits, true
}

@(private = "file", require_results)
huf_reserve :: proc(dst: ^[dynamic]u8, extra: int) -> bool {
	start := len(dst^)
	if extra < 0 || extra > max(int) - start {
		return false
	}
	need := start + extra
	if cap(dst^) < need {
		if rerr := non_zero_reserve(dst, need); rerr != nil || cap(dst^) < need || raw_data(dst^) == nil {
			return false
		}
	}
	return true
}

// Encodes `literals` in reverse into a backward Huffman bitstream appended to `dst`.
// Caller invariant: every byte in `literals` has a valid code in `tbl` (`1 <= bits <= 11`),
// and `len(literals) <= MAX_BLOCK_SIZE`.
@(private = "file")
huf_encode_stream :: proc(dst: ^[dynamic]u8, tbl: ^Huf_Enc_Table, literals: []u8) -> bool #no_bounds_check {
	n := len(literals)
	if n > MAX_BLOCK_SIZE {
		return false
	}
	// Worst case: 11 bits/symbol + 1 sentinel bit + 8 B slack for unaligned u64le stores.
	if !huf_reserve(dst, (n * HUF_MAX_LOG) / 8 + 16) {
		return false
	}

	out := raw_data(dst^)
	pos := len(dst^)
	syms := &tbl.syms
	bits := u64(0)
	nbits := uint(0)

	// 4 symbols add at most 44 bits; with `nbits < 8` after each flush, `nbits <= 51 < 64`.
	i := n
	for i >= 4 {
		i -= 4
		s0 := syms[literals[i + 3]]
		s1 := syms[literals[i + 2]]
		s2 := syms[literals[i + 1]]
		s3 := syms[literals[i + 0]]
		bits |= u64(s0.code) << (nbits & 63)
		nbits += uint(s0.bits)
		bits |= u64(s1.code) << (nbits & 63)
		nbits += uint(s1.bits)
		bits |= u64(s2.code) << (nbits & 63)
		nbits += uint(s2.bits)
		bits |= u64(s3.code) << (nbits & 63)
		nbits += uint(s3.bits)

		intrinsics.unaligned_store((^u64le)(out[pos:]), u64le(bits))
		bytes := nbits >> 3
		pos += int(bytes)
		bits >>= (bytes << 3) & 63
		nbits &= 7
	}
	for i > 0 {
		i -= 1
		s := syms[literals[i]]
		bits |= u64(s.code) << (nbits & 63)
		nbits += uint(s.bits)
	}

	// Append the sentinel `1` bit and flush remaining bytes (`nbits <= 7 + 33 + 1 = 41`).
	bits |= u64(1) << (nbits & 63)
	nbits += 1
	intrinsics.unaligned_store((^u64le)(out[pos:]), u64le(bits))
	pos += int((nbits + 7) >> 3)

	(^runtime.Raw_Dynamic_Array)(dst).len = pos
	return true
}

// Encodes `literals` as 4 independent Huffman streams prefixed by the 6-byte jump table.
// Caller invariant: every byte in `literals` has a valid code in `tbl`, and `len(literals) <= MAX_BLOCK_SIZE`.
@(private = "file")
huf_encode_4streams :: proc(dst: ^[dynamic]u8, tbl: ^Huf_Enc_Table, literals: []u8) -> bool #no_bounds_check {
	regen := len(literals)
	if regen < 6 || regen > MAX_BLOCK_SIZE {
		return false
	}
	seg := (regen + 3) / 4
	if seg * 3 >= regen {
		return false
	}
	jump_pos := len(dst^)
	if !huf_reserve(dst, 6 + (regen * HUF_MAX_LOG) / 8 + 64) {
		return false
	}
	zeros := [6]u8{}
	if !append_bytes(dst, zeros[:]) {
		return false
	}

	p0 := len(dst^)
	if !huf_encode_stream(dst, tbl, literals[0:seg]) { return false }
	s1 := len(dst^) - p0
	p1 := len(dst^)
	if !huf_encode_stream(dst, tbl, literals[seg:2 * seg]) { return false }
	s2 := len(dst^) - p1
	p2 := len(dst^)
	if !huf_encode_stream(dst, tbl, literals[2 * seg:3 * seg]) { return false }
	s3 := len(dst^) - p2
	p3 := len(dst^)
	if !huf_encode_stream(dst, tbl, literals[3 * seg:regen]) { return false }
	s4 := len(dst^) - p3

	if s1 == 0 || s2 == 0 || s3 == 0 || s4 == 0 || s1 > 65535 || s2 > 65535 || s3 > 65535 {
		return false
	}
	jp := raw_data(dst^)[jump_pos:]
	intrinsics.unaligned_store((^u16le)(jp[0:]), u16le(s1))
	intrinsics.unaligned_store((^u16le)(jp[2:]), u16le(s2))
	intrinsics.unaligned_store((^u16le)(jp[4:]), u16le(s3))
	return true
}

@(private = "file")
comp_lit_hdr_len :: proc "contextless" (four_streams: bool, regen, comp: int) -> (int, bool) {
	if regen < 0 || comp < 0 { return 0, false }
	if regen < 1024 && comp < 1024 { return 3, true }
	if !four_streams { return 0, false }
	if regen < 16384 && comp < 16384 { return 4, true }
	if regen < (1 << 18) && comp < (1 << 18) { return 5, true }
	return 0, false
}

@(private = "file", require_results)
append_raw_or_rle_lit_header :: proc(dst: ^[dynamic]u8, lit_type: u8, regen: int) -> bool {
	if regen < 0 || regen >= (1 << 20) {
		return false
	}
	if regen < 32 {
		return append_byte(dst, lit_type | u8(regen << 3))
	}
	if regen < 4096 {
		b := [2]u8{lit_type | (1 << 2) | u8((regen & 0x0F) << 4), u8(regen >> 4)}
		return append_bytes(dst, b[:])
	}
	b := [3]u8{lit_type | (3 << 2) | u8((regen & 0x0F) << 4), u8((regen >> 4) & 0xFF), u8((regen >> 12) & 0xFF)}
	return append_bytes(dst, b[:])
}

@(private = "file", require_results)
append_comp_lit_header :: proc(dst: ^[dynamic]u8, lit_type: u8, four_streams: bool, regen, comp: int) -> bool {
	hdr_len, ok := comp_lit_hdr_len(four_streams, regen, comp)
	if !ok {
		return false
	}
	v: u64
	switch hdr_len {
	case 3:
		size_fmt := u64(1 << 2) if four_streams else u64(0)
		v = u64(lit_type) | size_fmt | (u64(regen) << 4) | (u64(comp) << 14)
	case 4:
		v = u64(lit_type) | (2 << 2) | (u64(regen) << 4) | (u64(comp) << 18)
	case:
		v = u64(lit_type) | (3 << 2) | (u64(regen) << 4) | (u64(comp) << 22)
	}
	b := [5]u8{u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24), u8(v >> 32)}
	return append_bytes(dst, b[:hdr_len])
}

// Encodes the Literals section into `dst`, choosing the smallest among RLE, Compressed/Treeless Huffman, and Raw.
// Updates `prev_huf` only when a fresh Huffman tree is actually emitted.
// Caller invariant: `len(literals) <= MAX_BLOCK_SIZE`.
@(private)
encode_literals_section :: proc(
	dst: ^[dynamic]u8,
	literals: []u8,
	prev_huf: ^Huf_Enc_Table,
	huf_buf, scratch: ^[dynamic]u8,
) -> bool #no_bounds_check {
	n := len(literals)
	if n == 0 {
		return append_byte(dst, u8(0))
	}

	// RLE literals fast path.
	if n >= 4 {
		b0 := literals[0]
		all_same := true
		for b in literals[1:] {
			if b != b0 {
				all_same = false
				break
			}
		}
		if all_same {
			return append_raw_or_rle_lit_header(dst, 1, n) && append_byte(dst, b0)
		}
	}

	// Score treeless reuse vs a fresh table from symbol frequencies, then encode at most once.
	if n >= 32 {
		freqs: [256]u32
		for b in literals {
			freqs[b] += 1
		}

		four_streams := n >= 256
		raw_total := n + (2 if n < 4096 else 3)
		stream_overhead := 6 if four_streams else 0
		pad_bits := u64(20) if four_streams else u64(8)

		best_type := u8(0) // 0 = raw, 2 = compressed, 3 = treeless
		best_est := raw_total

		if prev_bits, pok := huf_table_covers(prev_huf, &freqs); pok {
			prev_comp := stream_overhead + int((prev_bits + pad_bits) >> 3)
			if hdr_len, hok := comp_lit_hdr_len(four_streams, n, prev_comp); hok && hdr_len + prev_comp < best_est {
				best_est = hdr_len + prev_comp
				best_type = 3
			}
		}

		new_tbl: Huf_Enc_Table
		weights: [256]u8 = ---
		hdr_buf: [128]u8 = ---
		tree_hdr_len := 0
		if max_sym, bok := huf_build_enc_table(&new_tbl, &weights, &freqs); bok {
			new_bits := u64(0)
			for f, s in freqs {
				new_bits += u64(f) * u64(new_tbl.syms[s].bits)
			}
			new_stream_est := stream_overhead + int((new_bits + pad_bits) >> 3)
			// Minimum tree header is 2 B and minimum compressed-literals header is 3 B.
			if new_stream_est + 5 < best_est {
				if thl, thok := huf_write_table_header(&hdr_buf, weights[:max_sym], scratch); thok {
					new_comp := thl + new_stream_est
					if hdr_len, cok := comp_lit_hdr_len(four_streams, n, new_comp); cok && hdr_len + new_comp < best_est {
						best_est = hdr_len + new_comp
						best_type = 2
						tree_hdr_len = thl
					}
				}
			}
		}

		if best_type != 0 {
			tbl := &new_tbl if best_type == 2 else prev_huf
			clear(huf_buf)
			enc_ok := huf_encode_4streams(huf_buf, tbl, literals) if four_streams else huf_encode_stream(huf_buf, tbl, literals)
			if enc_ok && len(huf_buf^) > 0 {
				comp := (tree_hdr_len if best_type == 2 else 0) + len(huf_buf^)
				if hdr_len, hok := comp_lit_hdr_len(four_streams, n, comp); hok && hdr_len + comp < raw_total {
					if !append_comp_lit_header(dst, best_type, four_streams, n, comp) {
						return false
					}
					if best_type == 2 && !append_bytes(dst, hdr_buf[:tree_hdr_len]) {
						return false
					}
					if !append_bytes(dst, huf_buf^[:]) {
						return false
					}
					if best_type == 2 {
						prev_huf^ = new_tbl
					}
					return true
				}
			}
		}
	}

	// Fallback: Raw literals.
	return append_raw_or_rle_lit_header(dst, 0, n) && append_bytes(dst, literals)
}
