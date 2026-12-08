package zstd

// Canonical length-limited Huffman encoder (RFC 8878 §4.2) with direct 4-bit and
// 2-state FSE-compressed weight headers, 1-stream and 4-stream emission, and treeless reuse.

@(private = "file")
ENC_HUF_MAX_BITS :: 11

@(private)
Huf_Enc_Table :: struct {
	codes:    [256]u16,
	bits:     [256]u8,
	weights:  [256]u8,
	max_sym:  int,
	max_bits: u8,
	ready:    bool,
}

@(private = "file")
Huf_Node :: struct {
	freq:   u64,
	parent: i16,
	sym:    i16, // >= 0 for leaf, -1 for internal
}

// Builds a canonical length-limited (`<= 11` bits) Huffman table from symbol frequencies `freqs[0..255]`.
// Returns false if fewer than 2 distinct symbols are present.
@(private)
huf_build_enc_table :: proc "contextless" (tbl: ^Huf_Enc_Table, freqs: []u32) -> bool #no_bounds_check {
	tbl^ = {}
	nodes: [512]Huf_Node
	leaf_count := 0
	max_sym := 0

	for s in 0 ..< min(len(freqs), 256) {
		if freqs[s] > 0 {
			nodes[leaf_count] = Huf_Node{freq = u64(freqs[s]), parent = -1, sym = i16(s)}
			leaf_count += 1
			max_sym = s
		}
	}
	if leaf_count < 2 {
		return false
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

	// Build Huffman tree using two-queue merge (O(N), zero heap allocations).
	leaf_idx := 0
	int_read := leaf_count
	int_write := leaf_count

	for (leaf_count - leaf_idx) + (int_write - int_read) > 1 {
		pick: [2]int
		for k in 0 ..< 2 {
			use_leaf := leaf_idx < leaf_count && (int_read >= int_write || nodes[leaf_idx].freq <= nodes[int_read].freq)
			if use_leaf {
				pick[k] = leaf_idx
				leaf_idx += 1
			} else {
				pick[k] = int_read
				int_read += 1
			}
		}
		parent_idx := int_write
		nodes[parent_idx] = Huf_Node{
			freq   = nodes[pick[0]].freq + nodes[pick[1]].freq,
			parent = -1,
			sym    = -1,
		}
		nodes[pick[0]].parent = i16(parent_idx)
		nodes[pick[1]].parent = i16(parent_idx)
		int_write += 1
	}

	// Compute bit lengths for each leaf.
	lengths: [256]u8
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

	// Enforce `max_len <= ENC_HUF_MAX_BITS` (11) while keeping exact Kraft sum `1 << 11`.
	if max_len > ENC_HUF_MAX_BITS {
		kraft := u32(0)
		limit := u32(1) << ENC_HUF_MAX_BITS
		for i in 0 ..< leaf_count {
			if lengths[i] > ENC_HUF_MAX_BITS {
				lengths[i] = ENC_HUF_MAX_BITS
			}
			kraft += u32(1) << (ENC_HUF_MAX_BITS - lengths[i])
		}
		// `kraft > limit` because clamping long codes increased their Kraft weight.
		// Lengthen the lowest-frequency symbol with `length < 11` until `kraft <= limit`.
		for kraft > limit {
			for i in 0 ..< leaf_count {
				if lengths[i] < ENC_HUF_MAX_BITS {
					kraft -= u32(1) << (ENC_HUF_MAX_BITS - lengths[i] - 1)
					lengths[i] += 1
					if kraft <= limit {
						break
					}
				}
			}
		}
		// If we overshot (`kraft < limit`), shorten the highest-frequency symbol whose gain fits.
		for kraft < limit {
			for i := leaf_count - 1; i >= 0; i -= 1 {
				if lengths[i] > 1 {
					gain := u32(1) << (ENC_HUF_MAX_BITS - lengths[i])
					if kraft + gain <= limit {
						lengths[i] -= 1
						kraft += gain
						if kraft == limit {
							break
						}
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

	// Convert lengths to RFC 8878 weights (`w = max_len + 1 - nb`) and build canonical codes.
	rank_count: [ENC_HUF_MAX_BITS + 1]u32
	for i in 0 ..< leaf_count {
		s := int(nodes[i].sym)
		nb := lengths[i]
		w := max_len + 1 - nb
		tbl.bits[s] = nb
		tbl.weights[s] = w
		rank_count[w] += 1
	}

	rank_start: [ENC_HUF_MAX_BITS + 2]u32
	cur := u32(0)
	for w in 1 ..= uint(max_len) {
		rank_start[w] = cur
		cur += rank_count[w] << (w - 1)
	}
	if cur != (u32(1) << max_len) {
		return false
	}

	for s in 0 ..= max_sym {
		w := tbl.weights[s]
		if w == 0 {
			continue
		}
		start := rank_start[w]
		rank_start[w] = start + (u32(1) << (w - 1))
		tbl.codes[s] = u16(start >> (w - 1))
	}

	tbl.max_sym = max_sym
	tbl.max_bits = max_len
	tbl.ready = true
	return true
}

// Encodes Huffman weights using 2-state interleaved FSE (`header < 128`, RFC 8878 §4.2.1.2).
@(private = "file")
huf_write_weights_fse :: proc(dst: ^[dynamic]u8, weights: []u8, scratch: ^[dynamic]u8) -> bool #no_bounds_check {
	n := len(weights)
	if n < 2 || n > 255 {
		return false
	}
	counts: [13]u32
	max_w := 0
	for w in weights {
		if int(w) > ENC_HUF_MAX_BITS {
			return false
		}
		counts[w] += 1
		if int(w) > max_w {
			max_w = int(w)
		}
	}

	probs: [13]i16
	fse_log, nok := fse_normalize_counts(probs[:], counts[:], u32(n), max_w, 5, 6)
	if !nok {
		return false
	}
	fse_tbl: FSE_Enc_Table
	if !fse_build_enc_table(&fse_tbl, probs[:max_w + 1], fse_log) {
		return false
	}

	clear(scratch)
	if !fse_write_header(scratch, probs[:max_w + 1], max_w, fse_log) {
		return false
	}

	bw := bit_writer_init(scratch)
	st1, st2: u16
	idx: int

	// Pair symbols in reverse so side 0 decodes even indices and side 1 decodes odd indices.
	// Since `fse_normalize_counts` requires `n_present >= 2`, every present symbol has `prob[s] <= table_size - 1`,
	// so `init_state` guarantees `num_bits >= 1` on the second-to-last weight and the decoder stops at exact count `n`.
	if (n & 1) == 0 {
		st1 = fse_tbl.init_state[weights[n - 2]]
		st2 = fse_tbl.init_state[weights[n - 1]]
		idx = n - 3
		// Loop invariant: emit pairs `(side 1: idx, side 0: idx-1)` in reverse.
		for idx >= 1 {
			fse_encode_symbol(&bw, &fse_tbl, &st2, weights[idx])
			fse_encode_symbol(&bw, &fse_tbl, &st1, weights[idx - 1])
			idx -= 2
		}
	} else {
		st1 = fse_tbl.init_state[weights[n - 1]]
		st2 = fse_tbl.init_state[weights[n - 2]]
		// Decoder order for odd n:
		// ... side0(n-3), side1(n-2) [overflow -> emit st1 = n-1].
		// So before st2=n-2 is read, side0(n-3) updated st1 into init_state[n-1]!
		fse_encode_symbol(&bw, &fse_tbl, &st1, weights[n - 3])
		idx = n - 4
		for idx >= 1 {
			fse_encode_symbol(&bw, &fse_tbl, &st2, weights[idx])
			fse_encode_symbol(&bw, &fse_tbl, &st1, weights[idx - 1])
			idx -= 2
		}
	}

	// Decoder initializes `st1` then `st2`, so write `st2` then `st1`.
	fse_flush_state(&bw, &fse_tbl, st2)
	fse_flush_state(&bw, &fse_tbl, st1)
	if !bit_writer_close(&bw) {
		return false
	}

	if len(scratch^) == 0 || len(scratch^) >= 128 {
		return false
	}
	if !append_byte(dst, u8(len(scratch^))) {
		return false
	}
	return append_bytes(dst, scratch^[:])
}

// Writes Huffman tree description to `dst`, choosing the smaller of direct 4-bit (when `max_sym <= 128`)
// and 2-state FSE-compressed weights.
@(private)
huf_write_table_header :: proc(dst: ^[dynamic]u8, tbl: ^Huf_Enc_Table, scratch: ^[dynamic]u8) -> bool #no_bounds_check {
	if !tbl.ready || tbl.max_sym < 1 || tbl.max_sym > 255 {
		return false
	}
	num_weights := tbl.max_sym // symbol `max_sym` is implicit
	direct_ok := num_weights <= 128
	direct_size := 1 + (num_weights + 1) / 2

	// Try FSE when required (`num_weights > 128`) or potentially smaller (`num_weights >= 16`).
	if !direct_ok || num_weights >= 16 {
		init_len := len(dst^)
		if huf_write_weights_fse(dst, tbl.weights[:num_weights], scratch) {
			fse_total := len(dst^) - init_len
			if !direct_ok || fse_total < direct_size {
				return true
			}
			resize(dst, init_len)
		} else {
			resize(dst, init_len)
		}
	}

	if !direct_ok {
		return false
	}
	if !append_byte(dst, u8(127 + num_weights)) {
		return false
	}
	for i := 0; i < num_weights; i += 2 {
		hi := tbl.weights[i] << 4
		lo := tbl.weights[i + 1] if i + 1 < num_weights else u8(0)
		if !append_byte(dst, hi | lo) {
			return false
		}
	}
	return true
}

@(private)
huf_table_covers :: proc "contextless" (tbl: ^Huf_Enc_Table, freqs: []u32) -> bool #no_bounds_check {
	if !tbl.ready {
		return false
	}
	for f, s in freqs {
		if f > 0 && tbl.bits[s] == 0 {
			return false
		}
	}
	return true
}

@(private)
huf_encode_stream :: proc(dst: ^[dynamic]u8, tbl: ^Huf_Enc_Table, literals: []u8) -> bool #no_bounds_check {
	bw := bit_writer_init(dst)
	for i := len(literals) - 1; i >= 0; i -= 1 {
		s := literals[i]
		nb := tbl.bits[s]
		if nb == 0 {
			return false
		}
		bit_writer_add(&bw, u64(tbl.codes[s]), uint(nb))
	}
	return bit_writer_close(&bw)
}

@(private)
huf_encode_4streams :: proc(dst: ^[dynamic]u8, tbl: ^Huf_Enc_Table, literals: []u8) -> bool #no_bounds_check {
	regen := len(literals)
	if regen < 6 {
		return false
	}
	seg := (regen + 3) / 4
	if seg * 3 >= regen {
		return false
	}
	jump_pos := len(dst^)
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
	dst^[jump_pos + 0] = u8(s1)
	dst^[jump_pos + 1] = u8(s1 >> 8)
	dst^[jump_pos + 2] = u8(s2)
	dst^[jump_pos + 3] = u8(s2 >> 8)
	dst^[jump_pos + 4] = u8(s3)
	dst^[jump_pos + 5] = u8(s3 >> 8)
	return true
}

@(private = "file")
append_raw_or_rle_lit_header :: proc(dst: ^[dynamic]u8, lit_type: u8, regen: int) -> bool {
	if regen < 32 {
		return append_byte(dst, lit_type | u8(regen << 3))
	}
	if regen < 4096 {
		b := [2]u8{
			lit_type | (1 << 2) | u8((regen & 0x0F) << 4),
			u8(regen >> 4),
		}
		return append_bytes(dst, b[:])
	}
	b := [3]u8{
		lit_type | (3 << 2) | u8((regen & 0x0F) << 4),
		u8((regen >> 4) & 0xFF),
		u8((regen >> 12) & 0xFF),
	}
	return append_bytes(dst, b[:])
}

@(private = "file")
append_comp_lit_header :: proc(dst: ^[dynamic]u8, lit_type: u8, four_streams: bool, regen: int, comp: int) -> bool {
	if !four_streams {
		if regen >= 1024 || comp >= 1024 {
			return false
		}
		v := u32(lit_type) | (u32(regen) << 4) | (u32(comp) << 14)
		b := [3]u8{u8(v), u8(v >> 8), u8(v >> 16)}
		return append_bytes(dst, b[:])
	}
	if regen < 1024 && comp < 1024 {
		v := u32(lit_type) | (1 << 2) | (u32(regen) << 4) | (u32(comp) << 14)
		b := [3]u8{u8(v), u8(v >> 8), u8(v >> 16)}
		return append_bytes(dst, b[:])
	}
	if regen < 16384 && comp < 16384 {
		v := u32(lit_type) | (2 << 2) | (u32(regen) << 4) | (u32(comp) << 18)
		b := [4]u8{u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)}
		return append_bytes(dst, b[:])
	}
	v := u64(lit_type) | (3 << 2) | (u64(regen) << 4) | (u64(comp) << 22)
	b := [5]u8{u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24), u8(v >> 32)}
	return append_bytes(dst, b[:])
}

// Encodes the Literals section into `dst`, choosing the smallest among RLE, Compressed/Treeless Huffman, and Raw.
// Updates `prev_huf` only when a new Huffman tree is actually emitted.
@(private)
encode_literals_section :: proc(
	dst: ^[dynamic]u8,
	literals: []u8,
	prev_huf: ^Huf_Enc_Table,
	huf_buf: ^[dynamic]u8,
	scratch: ^[dynamic]u8,
) -> bool #no_bounds_check {
	n := len(literals)
	if n == 0 {
		return append_byte(dst, u8(0))
	}

	// Check RLE literals fast path.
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
			if !append_raw_or_rle_lit_header(dst, 1, n) {
				return false
			}
			return append_byte(dst, b0)
		}
	}

	// Try Huffman compression when there are enough literals to amortize the header.
	if n >= 32 {
		freqs: [256]u32
		for b in literals {
			freqs[b] += 1
		}

		four_streams := n >= 256
		raw_total := n + (2 if n < 4096 else 3)

		// Evaluate treeless reuse if `prev_huf` covers all symbols.
		best_type := u8(0) // 0 = raw, 2 = compressed, 3 = treeless
		best_size := raw_total
		best_comp := 0
		new_tbl: Huf_Enc_Table

		clear(huf_buf)
		if huf_table_covers(prev_huf, freqs[:]) {
			ok := huf_encode_4streams(huf_buf, prev_huf, literals) if four_streams else huf_encode_stream(huf_buf, prev_huf, literals)
			if ok && len(huf_buf^) > 0 {
				c := len(huf_buf^)
				hdr_len := 3 if (n < 1024 && c < 1024) else (4 if (n < 16384 && c < 16384) else 5)
				if hdr_len + c < best_size {
					best_size = hdr_len + c
					best_type = 3
					best_comp = c
				}
			}
		}

		// Evaluate building a fresh Huffman tree.
		if huf_build_enc_table(&new_tbl, freqs[:]) {
			// Estimate savings before encoding to save time if treeless is already great.
			est_bits := u64(0)
			for f, s in freqs {
				est_bits += u64(f) * u64(new_tbl.bits[s])
			}
			est_bytes := int((est_bits + 7) >> 3) + 16
			if est_bytes < best_size {
				prev_len := len(huf_buf^) if best_type == 3 else 0
				if best_type != 3 {
					clear(huf_buf)
				}
				start_new := len(huf_buf^)
				ok := huf_write_table_header(huf_buf, &new_tbl, scratch)
				if ok {
					ok = huf_encode_4streams(huf_buf, &new_tbl, literals) if four_streams else huf_encode_stream(huf_buf, &new_tbl, literals)
				}
				comp_new := len(huf_buf^) - start_new
				if ok && comp_new > 0 {
					hdr_len := 3 if (n < 1024 && comp_new < 1024) else (4 if (n < 16384 && comp_new < 16384) else 5)
					if hdr_len + comp_new < best_size {
						best_size = hdr_len + comp_new
						best_type = 2
						best_comp = comp_new
						// Shift new payload to front if treeless was stored before it.
						if start_new > 0 {
							copy(huf_buf^[:comp_new], huf_buf^[start_new:start_new + comp_new])
							resize(huf_buf, comp_new)
						}
					} else if best_type == 3 {
						resize(huf_buf, prev_len)
					}
				} else if best_type == 3 {
					resize(huf_buf, prev_len)
				}
			}
		}

		if best_type != 0 {
			if append_comp_lit_header(dst, best_type, four_streams, n, best_comp) {
				if append_bytes(dst, huf_buf^[:best_comp]) {
					if best_type == 2 {
						prev_huf^ = new_tbl
					}
					return true
				}
				return false
			}
		}
	}

	// Fallback: Raw literals.
	if !append_raw_or_rle_lit_header(dst, 0, n) {
		return false
	}
	return append_bytes(dst, literals)
}
