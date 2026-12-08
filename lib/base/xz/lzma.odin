package xz

import "base:runtime"

// Pure-Odin LZMA range decoder and LZMA2 chunk decoder (XZ File Format v1.1.0 §5.3.1).

@(private = "file")
NUM_STATES :: 12
@(private = "file")
NUM_POS_STATES_MAX :: 16
@(private = "file")
NUM_LEN_TO_POS_STATES :: 4
@(private = "file")
MATCH_MIN_LEN :: 2
@(private = "file")
ALIGN_BITS :: 4
@(private = "file")
END_POS_MODEL_INDEX :: 14
@(private = "file")
PROB_INIT :: u16(1024)
@(private = "file")
BIT_MODEL_TOTAL :: u32(2048)
@(private = "file")
NUM_MOVE_BITS :: 5
@(private = "file")
TOP_VALUE :: u32(1 << 24)

@(private = "file")
Len_Decoder :: struct {
	choice1: u16,
	choice2: u16,
	low:     [NUM_POS_STATES_MAX][8]u16,
	mid:     [NUM_POS_STATES_MAX][8]u16,
	high:    [256]u16,
}

@(private)
Lzma_State :: struct {
	lc:                uint,
	lp:                uint,
	pb:                uint,
	state:             u32,
	rep0:              u32,
	rep1:              u32,
	rep2:              u32,
	rep3:              u32,
	is_match:          [NUM_STATES * NUM_POS_STATES_MAX]u16,
	is_rep:            [NUM_STATES]u16,
	is_rep_g0:         [NUM_STATES]u16,
	is_rep_g1:         [NUM_STATES]u16,
	is_rep_g2:         [NUM_STATES]u16,
	is_rep0_long:      [NUM_STATES * NUM_POS_STATES_MAX]u16,
	pos_slot_decoder:  [NUM_LEN_TO_POS_STATES][64]u16,
	pos_decoders:      [115]u16,
	pos_align_decoder: [1 << ALIGN_BITS]u16,
	len_dec:           Len_Decoder,
	rep_len_dec:       Len_Decoder,
	// LZMA2 requires `lc + lp <= 4`, so at most `768 << 4 = 12,288` literal probabilities.
	lit_probs:         [768 << 4]u16,
}

@(private = "file")
Range_Decoder :: struct {
	src:       []u8,
	pos:       int,
	range:     u32,
	code:      u32,
	corrupted: bool,
}

@(private = "file")
rc_init :: proc "contextless" (src: []u8) -> (rc: Range_Decoder, ok: bool) #no_bounds_check {
	if len(src) < 5 || src[0] != 0 {
		return {}, false
	}
	code := (u32(src[1]) << 24) | (u32(src[2]) << 16) | (u32(src[3]) << 8) | u32(src[4])
	return Range_Decoder{
		src   = src,
		pos   = 5,
		range = 0xFFFFFFFF,
		code  = code,
	}, true
}

@(private = "file")
rc_normalize :: #force_inline proc "contextless" (rc: ^Range_Decoder) #no_bounds_check {
	if rc.range < TOP_VALUE {
		if rc.pos >= len(rc.src) {
			rc.corrupted = true
			return
		}
		rc.range <<= 8
		rc.code = (rc.code << 8) | u32(rc.src[rc.pos])
		rc.pos += 1
	}
}

@(private = "file")
rc_decode_bit :: #force_inline proc "contextless" (rc: ^Range_Decoder, prob: ^u16) -> u32 #no_bounds_check {
	p := u32(prob^)
	bound := (rc.range >> 11) * p
	bit: u32
	if rc.code < bound {
		rc.range = bound
		prob^ = u16(p + ((BIT_MODEL_TOTAL - p) >> NUM_MOVE_BITS))
		bit = 0
	} else {
		rc.range -= bound
		rc.code -= bound
		prob^ = u16(p - (p >> NUM_MOVE_BITS))
		bit = 1
	}
	rc_normalize(rc)
	return bit
}

@(private = "file")
rc_decode_direct_bits :: proc "contextless" (rc: ^Range_Decoder, count: uint) -> u32 #no_bounds_check {
	res := u32(0)
	for _ in 0 ..< count {
		rc.range >>= 1
		rc.code -= rc.range
		t := u32(0) - (rc.code >> 31)
		rc.code += rc.range & t
		res = (res << 1) | (1 - (t & 1))
		rc_normalize(rc)
	}
	return res
}

@(private = "file")
rc_decode_bit_tree :: proc "contextless" (rc: ^Range_Decoder, probs: []u16, num_bits: uint) -> u32 #no_bounds_check {
	m := u32(1)
	for _ in 0 ..< num_bits {
		m = (m << 1) | rc_decode_bit(rc, &probs[m])
	}
	return m - (u32(1) << num_bits)
}

@(private = "file")
rc_decode_reverse_bit_tree :: proc "contextless" (rc: ^Range_Decoder, probs: []u16, num_bits: uint) -> u32 #no_bounds_check {
	m := u32(1)
	sym := u32(0)
	for i in 0 ..< num_bits {
		b := rc_decode_bit(rc, &probs[m])
		m = (m << 1) | b
		sym |= b << i
	}
	return sym
}

@(private = "file")
len_decoder_reset :: proc "contextless" (ld: ^Len_Decoder) #no_bounds_check {
	ld.choice1 = PROB_INIT
	ld.choice2 = PROB_INIT
	for i in 0 ..< NUM_POS_STATES_MAX {
		for j in 0 ..< 8 {
			ld.low[i][j] = PROB_INIT
			ld.mid[i][j] = PROB_INIT
		}
	}
	for i in 0 ..< 256 {
		ld.high[i] = PROB_INIT
	}
}

@(private = "file")
len_decoder_decode :: proc "contextless" (ld: ^Len_Decoder, rc: ^Range_Decoder, pos_state: u32) -> u32 #no_bounds_check {
	if rc_decode_bit(rc, &ld.choice1) == 0 {
		return rc_decode_bit_tree(rc, ld.low[pos_state][:], 3)
	}
	if rc_decode_bit(rc, &ld.choice2) == 0 {
		return 8 + rc_decode_bit_tree(rc, ld.mid[pos_state][:], 3)
	}
	return 16 + rc_decode_bit_tree(rc, ld.high[:], 8)
}

@(private = "file")
lzma_reset_probs :: proc "contextless" (st: ^Lzma_State) #no_bounds_check {
	st.state = 0
	st.rep0 = 0
	st.rep1 = 0
	st.rep2 = 0
	st.rep3 = 0

	for i in 0 ..< len(st.is_match) { st.is_match[i] = PROB_INIT }
	for i in 0 ..< len(st.is_rep) { st.is_rep[i] = PROB_INIT }
	for i in 0 ..< len(st.is_rep_g0) { st.is_rep_g0[i] = PROB_INIT }
	for i in 0 ..< len(st.is_rep_g1) { st.is_rep_g1[i] = PROB_INIT }
	for i in 0 ..< len(st.is_rep_g2) { st.is_rep_g2[i] = PROB_INIT }
	for i in 0 ..< len(st.is_rep0_long) { st.is_rep0_long[i] = PROB_INIT }
	for i in 0 ..< NUM_LEN_TO_POS_STATES {
		for j in 0 ..< 64 { st.pos_slot_decoder[i][j] = PROB_INIT }
	}
	for i in 0 ..< len(st.pos_decoders) { st.pos_decoders[i] = PROB_INIT }
	for i in 0 ..< len(st.pos_align_decoder) { st.pos_align_decoder[i] = PROB_INIT }
	len_decoder_reset(&st.len_dec)
	len_decoder_reset(&st.rep_len_dec)

	lit_count := 768 << (st.lc + st.lp)
	for i in 0 ..< lit_count {
		st.lit_probs[i] = PROB_INIT
	}
}

@(private = "file")
lzma_decode_chunk :: proc(
	st: ^Lzma_State,
	comp: []u8,
	uncomp_size: int,
	dict_size: u64,
	dict_origin: int,
	out: ^[dynamic]u8,
) -> Error #no_bounds_check {
	rc, ok := rc_init(comp)
	if !ok {
		return .Malformed_Lzma
	}

	// Pre-reserve exact chunk output so inner loop writes directly through a raw cursor with zero reallocations.
	old_len := len(out^)
	if uncomp_size > max(int) - old_len {
		return .Out_Of_Memory
	}
	target_len := old_len + uncomp_size
	if rerr := non_zero_reserve(out, target_len); rerr != nil || cap(out^) < target_len || raw_data(out^) == nil {
		return .Out_Of_Memory
	}

	pb_mask := (u32(1) << st.pb) - 1
	lp_mask := (u32(1) << st.lp) - 1
	lc := st.lc
	dst := raw_data(out^)
	dst_pos := old_len

	for dst_pos < target_len {
		if rc.corrupted {
			return .Malformed_Lzma
		}
		dict_filled := dst_pos - dict_origin
		pos_state := u32(dict_filled) & pb_mask
		match_idx := (st.state << 4) + pos_state

		if rc_decode_bit(&rc, &st.is_match[match_idx]) == 0 {
			// Literal byte.
			prev_byte := dst[dst_pos - 1] if dict_filled > 0 else u8(0)
			lit_state := ((u32(dict_filled) & lp_mask) << lc) + (u32(prev_byte) >> (8 - lc))
			probs := st.lit_probs[lit_state * 768 : (lit_state + 1) * 768]

			sym := u32(1)
			if st.state >= 7 {
				if u64(st.rep0) >= u64(dict_filled) || u64(st.rep0) >= dict_size {
					return .Malformed_Lzma
				}
				match_byte := u32(dst[dst_pos - 1 - int(st.rep0)])
				for sym < 0x100 {
					match_bit := (match_byte >> 7) & 1
					match_byte <<= 1
					bit := rc_decode_bit(&rc, &probs[((1 + match_bit) << 8) + sym])
					sym = (sym << 1) | bit
					if match_bit != bit {
						break
					}
				}
			}
			for sym < 0x100 {
				sym = (sym << 1) | rc_decode_bit(&rc, &probs[sym])
			}
			dst[dst_pos] = u8(sym & 0xFF)
			dst_pos += 1
			st.state = 0 if st.state < 4 else (st.state - 3 if st.state < 10 else st.state - 6)
			continue
		}

		// Match or Repeated Match.
		match_len: u32
		if rc_decode_bit(&rc, &st.is_rep[st.state]) == 1 {
			if rc_decode_bit(&rc, &st.is_rep_g0[st.state]) == 0 {
				if rc_decode_bit(&rc, &st.is_rep0_long[match_idx]) == 0 {
					// ShortRep: 1-byte match at rep0.
					if u64(st.rep0) >= u64(dict_filled) || u64(st.rep0) >= dict_size {
						return .Malformed_Lzma
					}
					dst[dst_pos] = dst[dst_pos - 1 - int(st.rep0)]
					dst_pos += 1
					st.state = 9 if st.state < 7 else 11
					continue
				}
			} else {
				dist: u32
				if rc_decode_bit(&rc, &st.is_rep_g1[st.state]) == 0 {
					dist = st.rep1
				} else {
					if rc_decode_bit(&rc, &st.is_rep_g2[st.state]) == 0 {
						dist = st.rep2
					} else {
						dist = st.rep3
						st.rep3 = st.rep2
					}
					st.rep2 = st.rep1
				}
				st.rep1 = st.rep0
				st.rep0 = dist
			}
			match_len = MATCH_MIN_LEN + len_decoder_decode(&st.rep_len_dec, &rc, pos_state)
			st.state = 8 if st.state < 7 else 11
		} else {
			st.rep3 = st.rep2
			st.rep2 = st.rep1
			st.rep1 = st.rep0
			match_len = MATCH_MIN_LEN + len_decoder_decode(&st.len_dec, &rc, pos_state)
			st.state = 7 if st.state < 7 else 10

			lps := min(match_len - MATCH_MIN_LEN, NUM_LEN_TO_POS_STATES - 1)
			pos_slot := rc_decode_bit_tree(&rc, st.pos_slot_decoder[lps][:], 6)
			if pos_slot < 4 {
				st.rep0 = pos_slot
			} else {
				num_direct := uint((pos_slot >> 1) - 1)
				dist := (2 | (pos_slot & 1)) << num_direct
				if pos_slot < END_POS_MODEL_INDEX {
					// Invariant: `pos_slot` in 4..=13 yields max index `(96 - 13) + (1 << 5) - 1 = 114 < 115`.
					dist += rc_decode_reverse_bit_tree(&rc, st.pos_decoders[dist - pos_slot:], num_direct)
				} else {
					dist += rc_decode_direct_bits(&rc, num_direct - ALIGN_BITS) << ALIGN_BITS
					dist += rc_decode_reverse_bit_tree(&rc, st.pos_align_decoder[:], ALIGN_BITS)
				}
				st.rep0 = dist
			}
		}

		// Validate distance and copy match bytes (cannot exceed chunk's `target_len`).
		if u64(st.rep0) >= u64(dict_filled) || u64(st.rep0) >= dict_size {
			return .Malformed_Lzma
		}
		ml := int(match_len)
		if ml > target_len - dst_pos {
			return .Malformed_Lzma
		}
		dist_back := int(st.rep0) + 1
		for _ in 0 ..< ml {
			dst[dst_pos] = dst[dst_pos - dist_back]
			dst_pos += 1
		}
	}

	if rc.corrupted || rc.code != 0 || rc.pos != len(comp) {
		return .Malformed_Lzma
	}
	(^runtime.Raw_Dynamic_Array)(out).len = dst_pos
	return .None
}

// Decodes one LZMA2 stream from `src` starting at `pos^` into `out`, returning bytes consumed in `pos^`.
@(private)
lzma2_decode :: proc(
	st: ^Lzma_State,
	src: []u8,
	pos: ^int,
	dict_size: u64,
	out: ^[dynamic]u8,
	has_limit: bool,
	max_total: u64,
) -> Error #no_bounds_check {
	dict_origin := len(out^)
	need_dict_reset := true
	need_props := true

	for {
		if pos^ >= len(src) {
			return .Truncated_Input
		}
		ctrl := src[pos^]
		pos^ += 1

		if ctrl == 0x00 {
			// End of LZMA2 stream.
			return .None
		}

		if ctrl == 0x01 || ctrl == 0x02 {
			// Uncompressed chunk.
			if ctrl == 0x01 {
				// Dictionary reset also invalidates prior LZMA state/properties (XZ v1.1.0 / liblzma).
				dict_origin = len(out^)
				need_dict_reset = false
				need_props = true
			} else if need_dict_reset {
				return .Malformed_Lzma2
			}
			if len(src) - pos^ < 2 {
				return .Truncated_Input
			}
			uncomp := ((int(src[pos^]) << 8) | int(src[pos^ + 1])) + 1
			pos^ += 2
			if len(src) - pos^ < uncomp {
				return .Truncated_Input
			}
			if has_limit && (u64(uncomp) > max_total || u64(len(out^)) > max_total - u64(uncomp)) {
				return .Output_Limit_Exceeded
			}
			old_len := len(out^)
			if uncomp > max(int) - old_len {
				return .Out_Of_Memory
			}
			if _, aerr := append(out, ..src[pos^ : pos^ + uncomp]); aerr != nil || len(out^) != old_len + uncomp {
				return .Out_Of_Memory
			}
			pos^ += uncomp
			continue
		}

		if ctrl < 0x80 {
			return .Malformed_Lzma2
		}

		// LZMA compressed chunk (ctrl >= 0x80).
		mode := (ctrl >> 5) & 3
		if len(src) - pos^ < 4 {
			return .Truncated_Input
		}
		uncomp := ((int(ctrl & 0x1F) << 16) | (int(src[pos^]) << 8) | int(src[pos^ + 1])) + 1
		comp_sz := ((int(src[pos^ + 2]) << 8) | int(src[pos^ + 3])) + 1
		pos^ += 4

		if mode == 3 {
			dict_origin = len(out^)
			need_dict_reset = false
		} else if need_dict_reset {
			return .Malformed_Lzma2
		}

		if mode >= 2 {
			if pos^ >= len(src) {
				return .Truncated_Input
			}
			props := src[pos^]
			pos^ += 1
			if props > 224 {
				return .Malformed_Lzma2
			}
			pb := uint(props / 45)
			rem := uint(props % 45)
			lp := rem / 9
			lc := rem % 9
			if lc + lp > 4 {
				return .Malformed_Lzma2
			}
			st.lc = lc
			st.lp = lp
			st.pb = pb
			lzma_reset_probs(st)
			need_props = false
		} else {
			if need_props {
				return .Malformed_Lzma2
			}
			if mode == 1 {
				lzma_reset_probs(st)
			}
		}

		if len(src) - pos^ < comp_sz {
			return .Truncated_Input
		}
		if has_limit && (u64(uncomp) > max_total || u64(len(out^)) > max_total - u64(uncomp)) {
			return .Output_Limit_Exceeded
		}
		comp := src[pos^ : pos^ + comp_sz]
		pos^ += comp_sz

		if cerr := lzma_decode_chunk(st, comp, uncomp, dict_size, dict_origin, out); cerr != .None {
			return cerr
		}
	}
}
