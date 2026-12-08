package zstd

// Finite State Entropy (tANS) encoder, backward bitstream writer, probability normalizer,
// FSE header serializer, and RFC 8878 §3.1.1.3.2.1.1 / Appendix A encoding helpers.

// Forward LSB-first bit writer producing Zstandard backward bitstreams (terminated by a `1` sentinel bit).
@(private)
Bit_Writer :: struct {
	dst:     ^[dynamic]u8,
	bits:    u64,
	nbits:   uint,
	failed:  bool,
}

@(private)
bit_writer_init :: proc "contextless" (dst: ^[dynamic]u8) -> Bit_Writer {
	return Bit_Writer{dst = dst}
}

// Appends the low `n` bits (`n <= 57`) of `val` into the bit accumulator.
@(private)
bit_writer_add :: #force_inline proc(bw: ^Bit_Writer, val: u64, n: uint) {
	if bw.failed || n == 0 {
		return
	}
	if bw.nbits + n > 64 {
		bit_writer_flush(bw)
		if bw.failed {
			return
		}
	}
	mask := (u64(1) << n) - 1 if n < 64 else ~u64(0)
	bw.bits |= (val & mask) << bw.nbits
	bw.nbits += n
	if bw.nbits >= 32 {
		bit_writer_flush(bw)
	}
}

@(private)
bit_writer_flush :: proc(bw: ^Bit_Writer) {
	if bw.failed {
		return
	}
	for bw.nbits >= 32 {
		b := [4]u8{
			u8(bw.bits),
			u8(bw.bits >> 8),
			u8(bw.bits >> 16),
			u8(bw.bits >> 24),
		}
		if !append_bytes(bw.dst, b[:]) {
			bw.failed = true
			return
		}
		bw.bits >>= 32
		bw.nbits -= 32
	}
	for bw.nbits >= 8 {
		if !append_byte(bw.dst, u8(bw.bits & 0xFF)) {
			bw.failed = true
			return
		}
		bw.bits >>= 8
		bw.nbits -= 8
	}
}

// Writes the trailing sentinel `1` bit and pads the final byte with 0s.
@(private)
bit_writer_close :: proc(bw: ^Bit_Writer) -> bool {
	bit_writer_add(bw, 1, 1)
	bit_writer_flush(bw)
	if !bw.failed && bw.nbits > 0 {
		if !append_byte(bw.dst, u8(bw.bits & 0xFF)) {
			bw.failed = true
		}
		bw.bits = 0
		bw.nbits = 0
	}
	return !bw.failed
}

// Plain forward bit writer (no sentinel bit) used for FSE table headers.
@(private)
bit_writer_finish_aligned :: proc(bw: ^Bit_Writer) -> bool {
	bit_writer_flush(bw)
	if !bw.failed && bw.nbits > 0 {
		if !append_byte(bw.dst, u8(bw.bits & 0xFF)) {
			bw.failed = true
		}
		bw.bits = 0
		bw.nbits = 0
	}
	return !bw.failed
}

@(private)
FSE_Enc_Symbol :: struct {
	delta_nb_bits:    u32,
	delta_find_state: i32,
}

@(private)
FSE_Enc_Table :: struct {
	log:         u8,
	max_sym:     u8,
	is_rle:      bool,
	sym_tt:      [64]FSE_Enc_Symbol,
	state_table: [512]u16,
	init_state:  [64]u16,
}

// Prebuilt RFC 8878 Appendix A predefined FSE encoding tables (LL log=6, ML log=6, OF log=5).
@(private, rodata)
PREDEF_LL_ENC := FSE_Enc_Table {
	log     = 6,
	max_sym = 35,
	sym_tt = {
		0 = {262080, -4}, 1 = {327584, 1}, 2 = {327616, 5}, 3 = {327616, 7},
		4 = {327616, 9}, 5 = {327616, 11}, 6 = {327616, 13}, 7 = {327616, 15},
		8 = {327616, 17}, 9 = {327616, 19}, 10 = {327616, 21}, 11 = {327616, 23},
		12 = {327616, 25}, 13 = {393152, 28}, 14 = {393152, 29}, 15 = {393152, 30},
		16 = {327616, 30}, 17 = {327616, 32}, 18 = {327616, 34}, 19 = {327616, 36},
		20 = {327616, 38}, 21 = {327616, 40}, 22 = {327616, 42}, 23 = {327616, 44},
		24 = {327616, 46}, 25 = {327584, 47}, 26 = {327616, 51}, 27 = {393152, 54},
		28 = {393152, 55}, 29 = {393152, 56}, 30 = {393152, 57}, 31 = {393152, 58},
		32 = {393152, 59}, 33 = {393152, 60}, 34 = {393152, 61}, 35 = {393152, 62},
	},
	state_table = {
		0 = 64, 1 = 65, 2 = 86, 3 = 107, 4 = 66, 5 = 87, 6 = 108, 7 = 88,
		8 = 109, 9 = 67, 10 = 110, 11 = 68, 12 = 89, 13 = 90, 14 = 111, 15 = 69,
		16 = 112, 17 = 70, 18 = 91, 19 = 92, 20 = 113, 21 = 71, 22 = 114, 23 = 72,
		24 = 93, 25 = 94, 26 = 115, 27 = 73, 28 = 116, 29 = 95, 30 = 74, 31 = 117,
		32 = 75, 33 = 96, 34 = 97, 35 = 118, 36 = 76, 37 = 119, 38 = 77, 39 = 98,
		40 = 99, 41 = 120, 42 = 78, 43 = 121, 44 = 79, 45 = 100, 46 = 101, 47 = 122,
		48 = 80, 49 = 123, 50 = 81, 51 = 102, 52 = 103, 53 = 82, 54 = 104, 55 = 83,
		56 = 105, 57 = 84, 58 = 106, 59 = 85, 60 = 127, 61 = 126, 62 = 125, 63 = 124,
	},
	init_state = {
		0 = 64, 1 = 66, 2 = 88, 3 = 67, 4 = 68, 5 = 90, 6 = 69, 7 = 70,
		8 = 92, 9 = 71, 10 = 72, 11 = 94, 12 = 73, 13 = 95, 14 = 74, 15 = 117,
		16 = 75, 17 = 97, 18 = 76, 19 = 77, 20 = 99, 21 = 78, 22 = 79, 23 = 101,
		24 = 80, 25 = 81, 26 = 82, 27 = 83, 28 = 105, 29 = 84, 30 = 106, 31 = 85,
		32 = 127, 33 = 126, 34 = 125, 35 = 124,
	},
}

@(private, rodata)
PREDEF_ML_ENC := FSE_Enc_Table {
	log     = 6,
	max_sym = 52,
	sym_tt = {
		0 = {393152, -1}, 1 = {262080, -3}, 2 = {327584, 2}, 3 = {327616, 6},
		4 = {327616, 8}, 5 = {327616, 10}, 6 = {327616, 12}, 7 = {327616, 14},
		8 = {327616, 16}, 9 = {393152, 19}, 10 = {393152, 20}, 11 = {393152, 21},
		12 = {393152, 22}, 13 = {393152, 23}, 14 = {393152, 24}, 15 = {393152, 25},
		16 = {393152, 26}, 17 = {393152, 27}, 18 = {393152, 28}, 19 = {393152, 29},
		20 = {393152, 30}, 21 = {393152, 31}, 22 = {393152, 32}, 23 = {393152, 33},
		24 = {393152, 34}, 25 = {393152, 35}, 26 = {393152, 36}, 27 = {393152, 37},
		28 = {393152, 38}, 29 = {393152, 39}, 30 = {393152, 40}, 31 = {393152, 41},
		32 = {393152, 42}, 33 = {393152, 43}, 34 = {393152, 44}, 35 = {393152, 45},
		36 = {393152, 46}, 37 = {393152, 47}, 38 = {393152, 48}, 39 = {393152, 49},
		40 = {393152, 50}, 41 = {393152, 51}, 42 = {393152, 52}, 43 = {393152, 53},
		44 = {393152, 54}, 45 = {393152, 55}, 46 = {393152, 56}, 47 = {393152, 57},
		48 = {393152, 58}, 49 = {393152, 59}, 50 = {393152, 60}, 51 = {393152, 61},
		52 = {393152, 62},
	},
	state_table = {
		0 = 64, 1 = 65, 2 = 86, 3 = 107, 4 = 108, 5 = 66, 6 = 87, 7 = 109,
		8 = 67, 9 = 88, 10 = 89, 11 = 110, 12 = 68, 13 = 111, 14 = 69, 15 = 90,
		16 = 91, 17 = 112, 18 = 70, 19 = 113, 20 = 92, 21 = 71, 22 = 114, 23 = 93,
		24 = 72, 25 = 115, 26 = 94, 27 = 73, 28 = 116, 29 = 95, 30 = 74, 31 = 117,
		32 = 96, 33 = 75, 34 = 118, 35 = 97, 36 = 76, 37 = 119, 38 = 98, 39 = 77,
		40 = 120, 41 = 99, 42 = 78, 43 = 100, 44 = 79, 45 = 101, 46 = 80, 47 = 102,
		48 = 81, 49 = 103, 50 = 82, 51 = 104, 52 = 83, 53 = 105, 54 = 84, 55 = 106,
		56 = 85, 57 = 127, 58 = 126, 59 = 125, 60 = 124, 61 = 123, 62 = 122, 63 = 121,
	},
	init_state = {
		0 = 64, 1 = 65, 2 = 66, 3 = 67, 4 = 89, 5 = 68, 6 = 69, 7 = 91,
		8 = 70, 9 = 92, 10 = 71, 11 = 114, 12 = 93, 13 = 72, 14 = 115, 15 = 94,
		16 = 73, 17 = 116, 18 = 95, 19 = 74, 20 = 117, 21 = 96, 22 = 75, 23 = 118,
		24 = 97, 25 = 76, 26 = 119, 27 = 98, 28 = 77, 29 = 120, 30 = 99, 31 = 78,
		32 = 100, 33 = 79, 34 = 101, 35 = 80, 36 = 102, 37 = 81, 38 = 103, 39 = 82,
		40 = 104, 41 = 83, 42 = 105, 43 = 84, 44 = 106, 45 = 85, 46 = 127, 47 = 126,
		48 = 125, 49 = 124, 50 = 123, 51 = 122, 52 = 121,
	},
}

@(private, rodata)
PREDEF_OF_ENC := FSE_Enc_Table {
	log     = 5,
	max_sym = 28,
	sym_tt = {
		0 = {327648, -1}, 1 = {327648, 0}, 2 = {327648, 1}, 3 = {327648, 2},
		4 = {327648, 3}, 5 = {327648, 4}, 6 = {262112, 4}, 7 = {262112, 6},
		8 = {262112, 8}, 9 = {327648, 11}, 10 = {327648, 12}, 11 = {327648, 13},
		12 = {327648, 14}, 13 = {327648, 15}, 14 = {327648, 16}, 15 = {327648, 17},
		16 = {327648, 18}, 17 = {327648, 19}, 18 = {327648, 20}, 19 = {327648, 21},
		20 = {327648, 22}, 21 = {327648, 23}, 22 = {327648, 24}, 23 = {327648, 25},
		24 = {327648, 26}, 25 = {327648, 27}, 26 = {327648, 28}, 27 = {327648, 29},
		28 = {327648, 30},
	},
	state_table = {
		0 = 32, 1 = 55, 2 = 46, 3 = 37, 4 = 51, 5 = 42, 6 = 33, 7 = 56,
		8 = 38, 9 = 47, 10 = 43, 11 = 52, 12 = 34, 13 = 57, 14 = 48, 15 = 39,
		16 = 53, 17 = 44, 18 = 35, 19 = 58, 20 = 49, 21 = 40, 22 = 54, 23 = 45,
		24 = 36, 25 = 50, 26 = 41, 27 = 63, 28 = 62, 29 = 61, 30 = 60, 31 = 59,
	},
	init_state = {
		0 = 32, 1 = 55, 2 = 46, 3 = 37, 4 = 51, 5 = 42, 6 = 33, 7 = 38,
		8 = 43, 9 = 34, 10 = 57, 11 = 48, 12 = 39, 13 = 53, 14 = 44, 15 = 35,
		16 = 58, 17 = 49, 18 = 40, 19 = 54, 20 = 45, 21 = 36, 22 = 50, 23 = 41,
		24 = 63, 25 = 62, 26 = 61, 27 = 60, 28 = 59,
	},
}

@(private)
fse_build_rle_enc_table :: proc "contextless" (enc: ^FSE_Enc_Table, sym: u8) {
	enc^ = {}
	if sym >= 64 {
		return
	}
	enc.log = 0
	enc.max_sym = sym
	enc.is_rle = true
	enc.init_state[sym] = 1
}

// Builds an FSE encoding table matching `fse_build_table` in `fse.odin`.
@(private)
fse_build_enc_table :: proc "contextless" (enc: ^FSE_Enc_Table, probs: []i16, accuracy_log: u8) -> bool #no_bounds_check {
	if accuracy_log > 9 || len(probs) == 0 || len(probs) > 64 {
		return false
	}
	table_size := u32(1) << accuracy_log
	table_mask := table_size - 1
	step := (table_size >> 1) + (table_size >> 3) + 3

	enc^ = {}
	enc.log = accuracy_log
	enc.max_sym = u8(len(probs) - 1)

	table_sym: [512]u8
	cumul: [65]u32
	high_threshold := i32(table_size) - 1
	sum := u32(0)

	for p, s in probs {
		cumul[s] = sum
		if p == -1 {
			if high_threshold < 0 {
				return false
			}
			table_sym[high_threshold] = u8(s)
			high_threshold -= 1
			sum += 1
		} else if p > 0 {
			sum += u32(p)
		} else if p < -1 {
			return false
		}
	}
	if sum != table_size {
		return false
	}
	cumul[len(probs)] = table_size

	pos := u32(0)
	for p, s in probs {
		if p <= 0 {
			continue
		}
		for _ in 0 ..< int(p) {
			table_sym[pos] = u8(s)
			pos = (pos + step) & table_mask
			for i32(pos) > high_threshold {
				pos = (pos + step) & table_mask
			}
		}
	}
	if pos != 0 {
		return false
	}

	// Build `state_table` and record first state (`init_state`) per present symbol.
	pos_in_sym: [64]u32
	for s in 0 ..< len(probs) {
		pos_in_sym[s] = cumul[s]
	}
	for i in 0 ..< table_size {
		s := table_sym[i]
		idx := pos_in_sym[s]
		pos_in_sym[s] = idx + 1
		st_val := u16(table_size + i)
		enc.state_table[idx] = st_val
		if idx == cumul[s] {
			enc.init_state[s] = st_val
		}
	}

	// Build `sym_tt` transition descriptors.
	for p, s in probs {
		if p == 0 {
			continue
		}
		cnt := u32(1) if p == -1 else u32(p)
		max_bits_out := u32(accuracy_log) - high_bit32(cnt)
		min_state_plus := cnt << max_bits_out
		enc.sym_tt[s] = FSE_Enc_Symbol {
			delta_nb_bits    = (max_bits_out << 16) - min_state_plus,
			delta_find_state = i32(cumul[s]) - i32(cnt),
		}
	}

	return true
}

@(private)
fse_encode_symbol :: #force_inline proc(bw: ^Bit_Writer, enc: ^FSE_Enc_Table, state: ^u16, sym: u8) #no_bounds_check {
	if enc.is_rle {
		return
	}
	tt := enc.sym_tt[sym]
	cur := u32(state^)
	nb_bits := (cur + tt.delta_nb_bits) >> 16
	bit_writer_add(bw, u64(cur), uint(nb_bits))
	state^ = enc.state_table[tt.delta_find_state + i32(cur >> nb_bits)]
}

@(private)
fse_flush_state :: #force_inline proc(bw: ^Bit_Writer, enc: ^FSE_Enc_Table, state: u16) {
	if enc.is_rle || enc.log == 0 {
		return
	}
	table_size := u16(1) << enc.log
	bit_writer_add(bw, u64(state - table_size), uint(enc.log))
}

// Normalizes symbol frequency counts `counts[0..=max_sym]` into FSE probabilities summing to `1 << table_log`.
@(private)
fse_normalize_counts :: proc "contextless" (
	probs: []i16,
	counts: []u32,
	total: u32,
	max_sym: int,
	min_log: u8,
	max_log: u8,
) -> (table_log: u8, ok: bool) #no_bounds_check {
	if total == 0 || max_sym < 0 || max_sym >= len(probs) || max_sym >= len(counts) || max_log < 5 || max_log > 9 {
		return 0, false
	}
	n_present := 0
	for s in 0 ..= max_sym {
		probs[s] = 0
		if counts[s] > 0 {
			n_present += 1
		}
	}
	if n_present < 2 {
		return 0, false
	}

	// Pick smallest table_log in [min_log..=max_log] with (1 << table_log) >= n_present and reasonable precision.
	table_log = max(min_log, u8(5))
	for table_log < max_log && (int(u32(1) << table_log) < n_present * 2 || total > (u32(1) << (table_log + 2))) {
		table_log += 1
	}
	for int(u32(1) << table_log) < n_present {
		if table_log >= max_log {
			return 0, false
		}
		table_log += 1
	}

	table_size := i32(u32(1) << table_log)
	sum_used := i32(0)
	largest_sym := -1
	largest_cnt := u32(0)

	for s in 0 ..= max_sym {
		c := counts[s]
		if c == 0 {
			continue
		}
		if c > largest_cnt {
			largest_cnt = c
			largest_sym = s
		}
		// Use -1 for very low-probability symbols (< 1 slot).
		scaled := i32((u64(c) * u64(table_size) + u64(total) / 2) / u64(total))
		if scaled == 0 {
			probs[s] = -1
			sum_used += 1
		} else {
			probs[s] = i16(scaled)
			sum_used += scaled
		}
	}

	if sum_used < table_size {
		diff := table_size - sum_used
		if probs[largest_sym] == -1 {
			probs[largest_sym] = i16(1 + diff)
		} else {
			probs[largest_sym] += i16(diff)
		}
	} else {
		for sum_used > table_size {
			best := -1
			best_p := i16(1)
			for s in 0 ..= max_sym {
				if probs[s] > best_p {
					best_p = probs[s]
					best = s
				}
			}
			if best < 0 {
				return 0, false
			}
			probs[best] -= 1
			sum_used -= 1
		}
	}

	return table_log, true
}

// Serializes an FSE probability distribution header (RFC 8878 §4.1.1), exact inverse of `fse_read_table`.
@(private)
fse_write_header :: proc(dst: ^[dynamic]u8, probs: []i16, max_sym: int, accuracy_log: u8) -> bool #no_bounds_check {
	if accuracy_log < 5 || accuracy_log > 9 || max_sym < 0 || max_sym >= len(probs) {
		return false
	}
	bw := bit_writer_init(dst)
	bit_writer_add(&bw, u64(accuracy_log - 5), 4)

	remaining := i32(1 << accuracy_log) + 1
	threshold := i32(1 << accuracy_log)
	nb_bits := uint(accuracy_log) + 1
	sym := 0
	prev_zero := false

	for remaining > 1 && sym <= max_sym {
		if prev_zero {
			zeros := 0
			for sym + zeros <= max_sym && probs[sym + zeros] == 0 {
				zeros += 1
			}
			sym += zeros
			for zeros >= 3 {
				bit_writer_add(&bw, 3, 2)
				zeros -= 3
			}
			bit_writer_add(&bw, u64(zeros), 2)
			prev_zero = false
			if sym > max_sym {
				break
			}
		}

		prob := i32(probs[sym])
		sym += 1

		val := prob + 1
		max_val := 2 * threshold - 1 - remaining
		low_bits := nb_bits - 1
		if val < max_val {
			bit_writer_add(&bw, u64(val), low_bits)
		} else if val < threshold {
			bit_writer_add(&bw, u64(val), nb_bits)
		} else {
			bit_writer_add(&bw, u64(val + max_val), nb_bits)
		}

		if prob == -1 {
			remaining -= 1
		} else {
			remaining -= prob
		}
		if remaining < 1 {
			return false
		}
		prev_zero = (prob == 0)

		for remaining < threshold {
			nb_bits -= 1
			threshold >>= 1
		}
	}

	if remaining != 1 {
		return false
	}
	return bit_writer_finish_aligned(&bw)
}

@(private)
ll_to_code :: #force_inline proc "contextless" (ll: u32) -> (code: u8, extra: u32, nbits: u8) #no_bounds_check {
	if ll < 16 {
		return u8(ll), 0, 0
	}
	if ll < 24 {
		c := u8(16 + ((ll - 16) >> 1))
		return c, ll - LL_BASE[c], 1
	}
	if ll < 32 {
		c := u8(20 + ((ll - 24) >> 2))
		return c, ll - LL_BASE[c], 2
	}
	if ll < 48 {
		c := u8(22 + ((ll - 32) >> 3))
		return c, ll - LL_BASE[c], 3
	}
	if ll < 64 {
		return 24, ll - 48, 4
	}
	hb := high_bit32(ll) // >= 6
	c := u8(19 + hb)     // hb=6 -> 25 (base 64), hb=7 -> 26 (base 128), ..., hb=16 -> 35 (base 65536)
	return c, ll - LL_BASE[c], LL_BITS[c]
}

@(private)
ml_to_code :: #force_inline proc "contextless" (ml: u32) -> (code: u8, extra: u32, nbits: u8) #no_bounds_check {
	m := ml - 3
	if m < 32 {
		return u8(m), 0, 0
	}
	if m < 40 {
		c := u8(32 + ((m - 32) >> 1))
		return c, ml - ML_BASE[c], 1
	}
	if m < 48 {
		c := u8(36 + ((m - 40) >> 2))
		return c, ml - ML_BASE[c], 2
	}
	if m < 64 {
		c := u8(38 + ((m - 48) >> 3))
		return c, ml - ML_BASE[c], 3
	}
	if m < 96 {
		c := u8(40 + ((m - 64) >> 4))
		return c, ml - ML_BASE[c], 4
	}
	if m < 128 {
		return 42, ml - 99, 5
	}
	hb := high_bit32(m) // >= 7
	c := u8(36 + hb)    // hb=7 -> 43 (base 131), hb=8 -> 44 (base 259), ..., hb=16 -> 52 (base 65539)
	return c, ml - ML_BASE[c], ML_BITS[c]
}

@(private)
of_to_code :: #force_inline proc "contextless" (of_val: u32) -> (code: u8, extra: u32, nbits: u8) {
	hb := high_bit32(of_val)
	return u8(hb), of_val - (u32(1) << hb), u8(hb)
}

@(private)
append_byte :: #force_inline proc(dst: ^[dynamic]u8, b: u8) -> bool {
	old_len := len(dst^)
	_, err := append(dst, b)
	return err == nil && len(dst^) == old_len + 1
}

@(private)
append_bytes :: #force_inline proc(dst: ^[dynamic]u8, data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	old_len := len(dst^)
	_, err := append(dst, ..data)
	return err == nil && len(dst^) == old_len + len(data)
}

@(private)
append_u16le :: proc(dst: ^[dynamic]u8, v: u16) -> bool {
	b := [2]u8{u8(v), u8(v >> 8)}
	return append_bytes(dst, b[:])
}

@(private)
append_u32le :: proc(dst: ^[dynamic]u8, v: u32) -> bool {
	b := [4]u8{u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)}
	return append_bytes(dst, b[:])
}

@(private)
append_u64le :: proc(dst: ^[dynamic]u8, v: u64) -> bool {
	b := [8]u8{u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24), u8(v >> 32), u8(v >> 40), u8(v >> 48), u8(v >> 56)}
	return append_bytes(dst, b[:])
}
