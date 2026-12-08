package bzip2

import "base:runtime"

// Pure-Odin Bzip2 decoder (MTF, canonical Huffman, O(N) inverse BWT, RLE1, block & stream CRC32,
// concatenated multi-stream support, and strict `max_output_size` / `max_ratio` bomb guardrails).

@(private = "file")
BLOCK_MAGIC :: u64(0x314159265359)
@(private = "file")
EOS_MAGIC :: u64(0x177245385090)
@(private = "file")
MAX_GROUPS :: 6
@(private = "file")
MAX_ALPHA_SIZE :: 258
@(private = "file")
MAX_CODE_LEN :: 20
@(private = "file")
GROUP_SIZE :: 50
@(private = "file")
MAX_SELECTORS :: 32768

Error :: enum u8 {
	None,
	Truncated_Input,
	Bad_Magic,
	Malformed_Header,
	Malformed_Block,
	Malformed_Huffman,
	Checksum_Mismatch,
	Unsupported_Feature,
	Output_Limit_Exceeded,
	Out_Of_Memory,
}

Options :: struct {
	// Maximum total decompressed bytes across all streams (0 = unlimited unless `enforce_output_limit` is true).
	max_output_size:      u64,
	// Optional maximum expansion ratio `output / input` above a 64 KiB floor (0 = disabled).
	max_ratio:            u64,
	// When true, enforces `max_output_size` even when it is 0.
	enforce_output_limit: bool,
}

// Bzip2 MSB-first (non-reflected) CRC32 table for polynomial 0x04C11DB7.
@(private = "file", rodata)
CRC32_TABLE := [256]u32 {
	0x00000000, 0x04C11DB7, 0x09823B6E, 0x0D4326D9, 0x130476DC, 0x17C56B6B, 0x1A864DB2, 0x1E475005,
	0x2608EDB8, 0x22C9F00F, 0x2F8AD6D6, 0x2B4BCB61, 0x350C9B64, 0x31CD86D3, 0x3C8EA00A, 0x384FBDBD,
	0x4C11DB70, 0x48D0C6C7, 0x4593E01E, 0x4152FDA9, 0x5F15ADAC, 0x5BD4B01B, 0x569796C2, 0x52568B75,
	0x6A1936C8, 0x6ED82B7F, 0x639B0DA6, 0x675A1011, 0x791D4014, 0x7DDC5DA3, 0x709F7B7A, 0x745E66CD,
	0x9823B6E0, 0x9CE2AB57, 0x91A18D8E, 0x95609039, 0x8B27C03C, 0x8FE6DD8B, 0x82A5FB52, 0x8664E6E5,
	0xBE2B5B58, 0xBAEA46EF, 0xB7A96036, 0xB3687D81, 0xAD2F2D84, 0xA9EE3033, 0xA4AD16EA, 0xA06C0B5D,
	0xD4326D90, 0xD0F37027, 0xDDB056FE, 0xD9714B49, 0xC7361B4C, 0xC3F706FB, 0xCEB42022, 0xCA753D95,
	0xF23A8028, 0xF6FB9D9F, 0xFBB8BB46, 0xFF79A6F1, 0xE13EF6F4, 0xE5FFEB43, 0xE8BCCD9A, 0xEC7DD02D,
	0x34867077, 0x30476DC0, 0x3D044B19, 0x39C556AE, 0x278206AB, 0x23431B1C, 0x2E003DC5, 0x2AC12072,
	0x128E9DCF, 0x164F8078, 0x1B0CA6A1, 0x1FCDBB16, 0x018AEB13, 0x054BF6A4, 0x0808D07D, 0x0CC9CDCA,
	0x7897AB07, 0x7C56B6B0, 0x71159069, 0x75D48DDE, 0x6B93DDDB, 0x6F52C06C, 0x6211E6B5, 0x66D0FB02,
	0x5E9F46BF, 0x5A5E5B08, 0x571D7DD1, 0x53DC6066, 0x4D9B3063, 0x495A2DD4, 0x44190B0D, 0x40D816BA,
	0xACA5C697, 0xA864DB20, 0xA527FDF9, 0xA1E6E04E, 0xBFA1B04B, 0xBB60ADFC, 0xB6238B25, 0xB2E29692,
	0x8AAD2B2F, 0x8E6C3698, 0x832F1041, 0x87EE0DF6, 0x99A95DF3, 0x9D684044, 0x902B669D, 0x94EA7B2A,
	0xE0B41DE7, 0xE4750050, 0xE9362689, 0xEDF73B3E, 0xF3B06B3B, 0xF771768C, 0xFA325055, 0xFEF34DE2,
	0xC6BCF05F, 0xC27DEDE8, 0xCF3ECB31, 0xCBFFD686, 0xD5B88683, 0xD1799B34, 0xDC3ABDED, 0xD8FBA05A,
	0x690CE0EE, 0x6DCDFD59, 0x608EDB80, 0x644FC637, 0x7A089632, 0x7EC98B85, 0x738AAD5C, 0x774BB0EB,
	0x4F040D56, 0x4BC510E1, 0x46863638, 0x42472B8F, 0x5C007B8A, 0x58C1663D, 0x558240E4, 0x51435D53,
	0x251D3B9E, 0x21DC2629, 0x2C9F00F0, 0x285E1D47, 0x36194D42, 0x32D850F5, 0x3F9B762C, 0x3B5A6B9B,
	0x0315D626, 0x07D4CB91, 0x0A97ED48, 0x0E56F0FF, 0x1011A0FA, 0x14D0BD4D, 0x19939B94, 0x1D528623,
	0xF12F560E, 0xF5EE4BB9, 0xF8AD6D60, 0xFC6C70D7, 0xE22B20D2, 0xE6EA3D65, 0xEBA91BBC, 0xEF68060B,
	0xD727BBB6, 0xD3E6A601, 0xDEA580D8, 0xDA649D6F, 0xC423CD6A, 0xC0E2D0DD, 0xCDA1F604, 0xC960EBB3,
	0xBD3E8D7E, 0xB9FF90C9, 0xB4BCB610, 0xB07DABA7, 0xAE3AFBA2, 0xAAFBE615, 0xA7B8C0CC, 0xA379DD7B,
	0x9B3660C6, 0x9FF77D71, 0x92B45BA8, 0x9675461F, 0x8832161A, 0x8CF30BAD, 0x81B02D74, 0x857130C3,
	0x5D8A9099, 0x594B8D2E, 0x5408ABF7, 0x50C9B640, 0x4E8EE645, 0x4A4FFBF2, 0x470CDD2B, 0x43CDC09C,
	0x7B827D21, 0x7F436096, 0x7200464F, 0x76C15BF8, 0x68860BFD, 0x6C47164A, 0x61043093, 0x65C52D24,
	0x119B4BE9, 0x155A565E, 0x18197087, 0x1CD86D30, 0x029F3D35, 0x065E2082, 0x0B1D065B, 0x0FDC1BEC,
	0x3793A651, 0x3352BBE6, 0x3E119D3F, 0x3AD08088, 0x2497D08D, 0x2056CD3A, 0x2D15EBE3, 0x29D4F654,
	0xC5A92679, 0xC1683BCE, 0xCC2B1D17, 0xC8EA00A0, 0xD6AD50A5, 0xD26C4D12, 0xDF2F6BCB, 0xDBEE767C,
	0xE3A1CBC1, 0xE760D676, 0xEA23F0AF, 0xEEE2ED18, 0xF0A5BD1D, 0xF464A0AA, 0xF9278673, 0xFDE69BC4,
	0x89B8FD09, 0x8D79E0BE, 0x803AC667, 0x84FBDBD0, 0x9ABC8BD5, 0x9E7D9662, 0x933EB0BB, 0x97FFAD0C,
	0xAFB010B1, 0xAB710D06, 0xA6322BDF, 0xA2F33668, 0xBCB4666D, 0xB8757BDA, 0xB5365D03, 0xB1F740B4,
}

@(private = "file")
Bit_Reader :: struct {
	src:   []u8,
	pos:   int,
	buf:   u64,
	nbits: uint,
}

@(private = "file")
br_refill :: #force_inline proc "contextless" (br: ^Bit_Reader) #no_bounds_check {
	for br.nbits <= 56 && br.pos < len(br.src) {
		br.buf = (br.buf << 8) | u64(br.src[br.pos])
		br.pos += 1
		br.nbits += 8
	}
}

// Reads `n` bits (`n <= 56`) from `br` in MSB-first order.
@(private = "file")
br_read :: #force_inline proc "contextless" (br: ^Bit_Reader, n: uint) -> (val: u64, ok: bool) #no_bounds_check {
	if br.nbits < n {
		br_refill(br)
		if br.nbits < n {
			return 0, false
		}
	}
	br.nbits -= n
	mask := (u64(1) << n) - 1 if n < 64 else ~u64(0)
	return (br.buf >> br.nbits) & mask, true
}

@(private = "file")
br_read_bit :: #force_inline proc "contextless" (br: ^Bit_Reader) -> (bit: u32, ok: bool) #no_bounds_check {
	if br.nbits == 0 {
		br_refill(br)
		if br.nbits == 0 {
			return 0, false
		}
	}
	br.nbits -= 1
	return u32((br.buf >> br.nbits) & 1), true
}

@(private = "file")
br_align_byte :: proc "contextless" (br: ^Bit_Reader) {
	drop := br.nbits & 7
	br.nbits -= drop
}

@(private = "file")
br_eof :: proc "contextless" (br: ^Bit_Reader) -> bool {
	return br.pos >= len(br.src) && br.nbits == 0
}

@(private = "file")
Huf_Group :: struct {
	min_len: u8,
	max_len: u8,
	limit:   [MAX_CODE_LEN + 2]i32,
	base:    [MAX_CODE_LEN + 2]i32,
	perm:    [MAX_ALPHA_SIZE]u16,
}

@(private = "file")
build_huf_group :: proc "contextless" (g: ^Huf_Group, lens: []u8, alpha_size: int) -> bool #no_bounds_check {
	min_len := u8(MAX_CODE_LEN + 1)
	max_len := u8(0)
	count: [MAX_CODE_LEN + 1]u32
	for s in 0 ..< alpha_size {
		l := lens[s]
		if l < 1 || l > MAX_CODE_LEN {
			return false
		}
		if l < min_len { min_len = l }
		if l > max_len { max_len = l }
		count[l] += 1
	}

	g.min_len = min_len
	g.max_len = max_len

	pp := 0
	for l in min_len ..= max_len {
		for s in 0 ..< alpha_size {
			if lens[s] == l {
				g.perm[pp] = u16(s)
				pp += 1
			}
		}
	}

	first_code := u32(0)
	first_perm := i32(0)
	for l in 1 ..= int(max_len) {
		c := count[l]
		g.limit[l] = i32(first_code) + i32(c) - 1
		g.base[l] = first_perm - i32(first_code)
		first_perm += i32(c)
		first_code = (first_code + c) << 1
	}
	// Reject oversubscribed trees.
	if first_code > (u32(1) << (uint(max_len) + 1)) {
		return false
	}
	return true
}

@(private = "file")
decode_huf_sym :: #force_inline proc "contextless" (br: ^Bit_Reader, g: ^Huf_Group, alpha_size: int) -> (sym: int, ok: bool) #no_bounds_check {
	l := uint(g.min_len)
	v, rok := br_read(br, l)
	if !rok {
		return 0, false
	}
	code := i32(v)
	for code > g.limit[l] {
		l += 1
		if l > uint(g.max_len) {
			return 0, false
		}
		b, bok := br_read_bit(br)
		if !bok {
			return 0, false
		}
		code = (code << 1) | i32(b)
	}
	idx := int(code) + int(g.base[l])
	if idx < 0 || idx >= alpha_size {
		return 0, false
	}
	return int(g.perm[idx]), true
}

@(private = "file")
Decoder_Scratch :: struct {
	groups:    [MAX_GROUPS]Huf_Group,
	selectors: [MAX_SELECTORS]u8,
	tt:        [dynamic]u32,
}

@(private = "file")
crc32_update :: #force_inline proc "contextless" (crc: u32, b: u8) -> u32 #no_bounds_check {
	return (crc << 8) ~ CRC32_TABLE[((crc >> 24) ~ u32(b)) & 0xFF]
}

// Decompresses one or more concatenated Bzip2 streams from `src` into a newly allocated slice.
@(require_results)
decompress :: proc(src: []u8, opts := Options{}, allocator := context.allocator) -> (out: []u8, err: Error) {
	buf := make([dynamic]u8, allocator)
	err = decompress_into(&buf, src, opts, allocator)
	if err != .None {
		delete(buf)
		return nil, err
	}
	shrink(&buf)
	return buf[:], .None
}

// Decompresses one or more concatenated Bzip2 streams from `src`, appending into `out`.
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

	has_limit := opts.enforce_output_limit || opts.max_output_size > 0
	eff_limit := opts.max_output_size
	if opts.max_ratio > 0 {
		RATIO_FLOOR :: u64(64 * 1024)
		ratio_cap: u64
		if u64(len(src)) > max(u64) / opts.max_ratio {
			ratio_cap = max(u64)
		} else {
			ratio_cap = max(u64(len(src)) * opts.max_ratio, RATIO_FLOOR)
		}
		if !has_limit || ratio_cap < eff_limit {
			eff_limit = ratio_cap
			has_limit = true
		}
	}
	max_total: u64
	if has_limit {
		if eff_limit > max(u64) - u64(init_len) {
			max_total = max(u64)
		} else {
			max_total = u64(init_len) + eff_limit
		}
	}

	sc, aerr := new(Decoder_Scratch, scratch_allocator)
	if aerr != nil || sc == nil {
		return .Out_Of_Memory
	}
	sc.tt.allocator = scratch_allocator
	defer {
		delete(sc.tt)
		free(sc, scratch_allocator)
	}

	br := Bit_Reader{src = src}

	// Loop over concatenated Bzip2 streams.
	for !br_eof(&br) {
		h0, ok0 := br_read(&br, 8)
		h1, ok1 := br_read(&br, 8)
		h2, ok2 := br_read(&br, 8)
		h3, ok3 := br_read(&br, 8)
		if !ok0 || !ok1 || !ok2 || !ok3 {
			return .Truncated_Input
		}
		if h0 != 'B' || h1 != 'Z' || h2 != 'h' {
			return .Bad_Magic
		}
		if h3 < '1' || h3 > '9' {
			return .Malformed_Header
		}
		max_block_size := int(h3 - '0') * 100_000
		stream_crc := u32(0)

		for {
			m_hi, mok1 := br_read(&br, 24)
			m_lo, mok2 := br_read(&br, 24)
			if !mok1 || !mok2 {
				return .Truncated_Input
			}
			magic := (m_hi << 24) | m_lo

			if magic == EOS_MAGIC {
				stored_crc_u64, cok := br_read(&br, 32)
				if !cok {
					return .Truncated_Input
				}
				if u32(stored_crc_u64) != stream_crc {
					return .Checksum_Mismatch
				}
				br_align_byte(&br)
				break
			}

			if magic != BLOCK_MAGIC {
				return .Malformed_Block
			}

			block_crc_u64, bcok := br_read(&br, 32)
			rand_bit, rok := br_read_bit(&br)
			orig_ptr_u64, opok := br_read(&br, 24)
			if !bcok || !rok || !opok {
				return .Truncated_Input
			}
			if rand_bit != 0 {
				return .Unsupported_Feature
			}
			block_crc := u32(block_crc_u64)
			orig_ptr := int(orig_ptr_u64)

			// Symbol map (16x16 bitmap).
			in_use_16, u16ok := br_read(&br, 16)
			if !u16ok { return .Truncated_Input }
			seq_to_unseq: [256]u8
			n_in_use := 0
			for i in 0 ..< 16 {
				if (in_use_16 & (u64(1) << uint(15 - i))) != 0 {
					bits16, bok := br_read(&br, 16)
					if !bok { return .Truncated_Input }
					for j in 0 ..< 16 {
						if (bits16 & (u64(1) << uint(15 - j))) != 0 {
							seq_to_unseq[n_in_use] = u8(i * 16 + j)
							n_in_use += 1
						}
					}
				}
			}
			if n_in_use == 0 { return .Malformed_Block }
			alpha_size := n_in_use + 2
			eob := alpha_size - 1

			n_groups_u64, gok := br_read(&br, 3)
			n_selectors_u64, sok := br_read(&br, 15)
			if !gok || !sok { return .Truncated_Input }
			n_groups, n_selectors := int(n_groups_u64), int(n_selectors_u64)
			if n_groups < 2 || n_groups > MAX_GROUPS || n_selectors < 1 || n_selectors > MAX_SELECTORS {
				return .Malformed_Block
			}

			// Decode MTF-coded selectors.
			sel_mtf: [MAX_GROUPS]u8
			for g in 0 ..< n_groups { sel_mtf[g] = u8(g) }
			for i in 0 ..< n_selectors {
				idx := 0
				for {
					b, bok := br_read_bit(&br)
					if !bok { return .Truncated_Input }
					if b == 0 { break }
					idx += 1
					if idx >= n_groups { return .Malformed_Block }
				}
				v := sel_mtf[idx]
				for k := idx; k > 0; k -= 1 { sel_mtf[k] = sel_mtf[k - 1] }
				sel_mtf[0] = v
				sc.selectors[i] = v
			}

			// Read Huffman code lengths for each group.
			lens: [MAX_ALPHA_SIZE]u8
			for g in 0 ..< n_groups {
				curr_u64, lok := br_read(&br, 5)
				if !lok { return .Truncated_Input }
				curr := int(curr_u64)
				for s in 0 ..< alpha_size {
					for {
						if curr < 1 || curr > MAX_CODE_LEN { return .Malformed_Huffman }
						b, bok := br_read_bit(&br)
						if !bok { return .Truncated_Input }
						if b == 0 { break }
						dir, dok := br_read_bit(&br)
						if !dok { return .Truncated_Input }
						curr += -1 if dir != 0 else 1
					}
					lens[s] = u8(curr)
				}
				if !build_huf_group(&sc.groups[g], lens[:alpha_size], alpha_size) {
					return .Malformed_Huffman
				}
			}

			// Decode BWT symbols (RLE2 + MTF) into `sc.tt`.
			clear(&sc.tt)
			mtf: [256]u8
			for i in 0 ..< n_in_use { mtf[i] = u8(i) }
			cftab: [256]u32
			group_idx, group_rem := -1, 0
			cur_group: ^Huf_Group

			next_sym :: proc "contextless" (
				br: ^Bit_Reader, sc: ^Decoder_Scratch, n_selectors, alpha_size: int,
				group_idx, group_rem: ^int, cur_group: ^^Huf_Group,
			) -> (int, Error) #no_bounds_check {
				if group_rem^ == 0 {
					group_idx^ += 1
					if group_idx^ >= n_selectors { return 0, .Malformed_Block }
					cur_group^ = &sc.groups[sc.selectors[group_idx^]]
					group_rem^ = GROUP_SIZE
				}
				group_rem^ -= 1
				s, ok := decode_huf_sym(br, cur_group^, alpha_size)
				if !ok { return 0, .Malformed_Huffman }
				return s, .None
			}

			rem_out := max_total - u64(len(out^)) if has_limit else max(u64)
			sym, serr := next_sym(&br, sc, n_selectors, alpha_size, &group_idx, &group_rem, &cur_group)
			if serr != .None { return serr }

			for sym != eob {
				if sym == 0 || sym == 1 {
					// Bijective base-2 RLE2 run of `seq_to_unseq[mtf[0]]`.
					run, power := u64(0), u64(1)
					for sym == 0 || sym == 1 {
						if power > u64(max_block_size) { return .Malformed_Block }
						run += u64(sym + 1) * power
						if run > u64(max_block_size) { return .Malformed_Block }
						power <<= 1
						sym, serr = next_sym(&br, sc, n_selectors, alpha_size, &group_idx, &group_rem, &cur_group)
						if serr != .None { return serr }
					}
					next_len := len(sc.tt) + int(run)
					if next_len > max_block_size { return .Malformed_Block }
					// RLE1 emits at least 4 bytes per 5 BWT bytes; reject bombs before growing `sc.tt`.
					if has_limit && (u64(next_len) * 4) / 5 > rem_out { return .Output_Limit_Exceeded }
					ch := seq_to_unseq[mtf[0]]
					cftab[ch] += u32(run)
					old_n := len(sc.tt)
					if rerr := non_zero_resize(&sc.tt, next_len); rerr != nil || len(sc.tt) < next_len {
						return .Out_Of_Memory
					}
					ch_u32 := u32(ch)
					for k in old_n ..< next_len { sc.tt[k] = ch_u32 }
				} else {
					mtf_idx := sym - 1
					if mtf_idx >= n_in_use { return .Malformed_Block }
					v := mtf[mtf_idx]
					for k := mtf_idx; k > 0; k -= 1 { mtf[k] = mtf[k - 1] }
					mtf[0] = v
					ch := seq_to_unseq[v]
					next_len := len(sc.tt) + 1
					if next_len > max_block_size { return .Malformed_Block }
					if has_limit && (u64(next_len) * 4) / 5 > rem_out { return .Output_Limit_Exceeded }
					cftab[ch] += 1
					old_n := len(sc.tt)
					if _, perr := append(&sc.tt, u32(ch)); perr != nil || len(sc.tt) != old_n + 1 {
						return .Out_Of_Memory
					}
					sym, serr = next_sym(&br, sc, n_selectors, alpha_size, &group_idx, &group_rem, &cur_group)
					if serr != .None { return serr }
				}
			}

			block_len := len(sc.tt)
			if orig_ptr < 0 || orig_ptr >= block_len { return .Malformed_Block }

			// O(N) inverse BWT linking.
			sum := u32(0)
			for c in 0 ..< 256 {
				tmp := cftab[c]
				cftab[c] = sum
				sum += tmp
			}
			tt := sc.tt[:]
			for i in 0 ..< block_len {
				ch := tt[i] & 0xFF
				tt[cftab[ch]] |= u32(i) << 8
				cftab[ch] += 1
			}

			// Pre-reserve `out` for this block (clamped by `max_total` when limited) to avoid per-byte realloc checks.
			reserve_add := block_len
			if has_limit {
				rem := max_total - u64(len(out^))
				if u64(reserve_add) > rem {
					reserve_add = int(min(rem, u64(max(int))))
				}
			}
			if reserve_add > 0 && reserve_add <= max(int) - len(out^) {
				need := len(out^) + reserve_add
				if cap(out^) < need {
					if rerr := non_zero_reserve(out, need); rerr != nil || cap(out^) < need {
						return .Out_Of_Memory
					}
				}
			}

			// Traverse inverse BWT + undo RLE1 + verify block CRC32 + enforce output limits.
			calc_crc := u32(0xFFFFFFFF)
			t_pos := tt[orig_ptr] >> 8
			run_prev := u8(0)
			run_count := 0

			for _ in 0 ..< block_len {
				b := u8(tt[t_pos] & 0xFF)
				t_pos = tt[t_pos] >> 8
				if run_count == 4 {
					extra := int(b)
					if extra > 0 {
						if has_limit && (u64(extra) > max_total || u64(len(out^)) > max_total - u64(extra)) {
							return .Output_Limit_Exceeded
						}
						old_n := len(out^)
						if extra > max(int) - old_n { return .Out_Of_Memory }
						if rerr := non_zero_resize(out, old_n + extra); rerr != nil || len(out^) < old_n + extra {
							return .Out_Of_Memory
						}
						runtime.memset(raw_data(out^)[old_n:], i32(run_prev), extra)
						for _ in 0 ..< extra { calc_crc = crc32_update(calc_crc, run_prev) }
					}
					run_count = 0
				} else {
					if has_limit && u64(len(out^)) >= max_total { return .Output_Limit_Exceeded }
					old_n := len(out^)
					if _, aerr2 := append(out, b); aerr2 != nil || len(out^) != old_n + 1 {
						return .Out_Of_Memory
					}
					calc_crc = crc32_update(calc_crc, b)
					if run_count == 0 || b != run_prev {
						run_prev, run_count = b, 1
					} else {
						run_count += 1
					}
				}
			}
			if run_count == 4 { return .Malformed_Block }

			block_calc := ~calc_crc
			if block_calc != block_crc {
				return .Checksum_Mismatch
			}
			stream_crc = ((stream_crc << 1) | (stream_crc >> 31)) ~ block_calc
		}
	}

	return .None
}
