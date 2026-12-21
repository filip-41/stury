#+private
package zstd

import "base:intrinsics"
import "base:runtime"

// Canonical Huffman tree builder, 1-stream / 4-stream decoders, and Compressed_Block literals section (RFC 8878 §3.1.1.3.1, §4.2).

HUF_MAX_LOG :: 11
@(private = "file")
HUF_MAX_TABLE_SIZE :: 1 << HUF_MAX_LOG // 2048 entries

@(private = "file")
Huf_Entry :: bit_field u16 {
	symbol:   u8 | 8,
	num_bits: u8 | 8,
}
#assert(size_of(Huf_Entry) == 2)

Huf_Table :: struct {
	entries: [HUF_MAX_TABLE_SIZE]Huf_Entry,
	log:     u8, // 0 = uninitialized; 1..=HUF_MAX_LOG = active table log
}

// Computes canonical starting offsets per Huffman weight (`1..=max_log`) and total table span.
huf_rank_starts :: proc "contextless" (rank_count: ^[HUF_MAX_LOG + 1]u32, max_log: u32) -> (rank_start: [HUF_MAX_LOG + 1]u32, total: u32) #no_bounds_check {
	for w in 1 ..= max_log {
		rank_start[w] = total
		total += rank_count[w] << (w - 1)
	}
	return
}

// Parses a Huffman tree description (RFC 8878 §4.2.1) from `src`, builds `tbl`, and returns bytes consumed.
// Internal checks bound all slice/array accesses (`0 <= consumed <= len(src)`, `w <= HUF_MAX_LOG`, `num_weights <= 255`).
@(require_results)
huf_read_table :: proc "contextless" (tbl: ^Huf_Table, src: []u8) -> (consumed: int, ok: bool) #no_bounds_check {
	if len(src) == 0 {
		return 0, false
	}
	header := src[0]
	weights: [256]u8 = ---
	num_weights := 0

	if header >= 128 {
		// Direct 4-bit weights representation.
		num_weights = int(header) - 127
		byte_count := (num_weights + 1) / 2
		if 1 + byte_count > len(src) {
			return 0, false
		}
		for i in 0 ..< num_weights {
			b := src[1 + (i >> 1)]
			w := (b >> 4) if (i & 1) == 0 else (b & 0x0F)
			if w > HUF_MAX_LOG {
				return 0, false
			}
			weights[i] = w
		}
		consumed = 1 + byte_count
	} else {
		// FSE-compressed weights (two interleaved FSE states, accuracy log <= 6 -> at most 64 entries).
		comp_size := int(header)
		if comp_size == 0 || 1 + comp_size > len(src) {
			return 0, false
		}
		payload := src[1:][:comp_size]
		fse_entries: [64]FSE_Entry = ---
		// RFC 8878 §4.2.1.2 / libzstd allow weight symbol 12 (HUF_TABLELOG_MAX), but we reject emitted weights > HUF_MAX_LOG (11).
		fse_log, fse_len, fok := fse_read_table(fse_entries[:], payload, 12, 6)
		if !fok || fse_len >= len(payload) {
			return 0, false
		}
		br, bok := bit_reader_init(payload[fse_len:])
		if !bok {
			return 0, false
		}
		log := uint(fse_log)
		_ = bit_reader_refill(&br)
		st1 := u32(bit_reader_read(&br, log))
		st2 := u32(bit_reader_read(&br, log))
		if br.bits_consumed > 64 {
			return 0, false
		}

		states := [2]u32{st1, st2}
		for {
			_ = bit_reader_refill(&br)
			done := false
			for side in 0 ..< 2 {
				if num_weights >= 255 {
					return 0, false
				}
				e := fse_entries[states[side]]
				if e.symbol > HUF_MAX_LOG {
					return 0, false
				}
				weights[num_weights] = e.symbol
				num_weights += 1
				states[side] = u32(e.new_state) + u32(bit_reader_read(&br, uint(e.num_bits)))
				if br.bits_consumed > 64 {
					if num_weights >= 255 {
						return 0, false
					}
					other := fse_entries[states[1 - side]]
					if other.symbol > HUF_MAX_LOG {
						return 0, false
					}
					weights[num_weights] = other.symbol
					num_weights += 1
					done = true
					break
				}
			}
			if done {
				break
			}
		}
		consumed = 1 + comp_size
	}

	// Compute implicit final symbol's weight so Kraft sum equals a power of two (`1 << table_log`).
	weight_sum := u32(0)
	rank_count: [HUF_MAX_LOG + 1]u32
	for i in 0 ..< num_weights {
		w := weights[i]
		if w > 0 {
			weight_sum += u32(1) << ((w - 1) & 31)
			rank_count[w] += 1
		}
	}
	if weight_sum == 0 {
		return 0, false
	}
	table_log := high_bit32(weight_sum) + 1
	if table_log > HUF_MAX_LOG {
		return 0, false
	}
	total_weight := u32(1) << table_log
	left := total_weight - weight_sum
	if (left & (left - 1)) != 0 {
		return 0, false
	}
	last_weight := u8(high_bit32(left) + 1)
	weights[num_weights] = last_weight
	rank_count[last_weight] += 1
	num_syms := num_weights + 1

	// Build prefix lookup table: ascending weights from `1..=table_log`, ascending symbol order within each weight.
	rank_start, _ := huf_rank_starts(&rank_count, table_log)

	for s in 0 ..< num_syms {
		w := weights[s]
		if w == 0 {
			continue
		}
		nb := u8(table_log + 1 - u32(w))
		span := u32(1) << ((w - 1) & 31)
		start := rank_start[w]
		rank_start[w] = start + span
		entry := Huf_Entry{symbol = u8(s), num_bits = nb}
		for k in start ..< start + span {
			tbl.entries[k] = entry
		}
	}

	tbl.log = u8(table_log)
	return consumed, true
}

// Decodes remaining symbols from an initialized `Bit_Reader` into `dst` and verifies exact stream exhaustion.
// Precondition: `tbl.log != 0` and `1 <= tbl.log <= HUF_MAX_LOG` (so `shift = 64 - log` is in `53..=63`).
@(private = "file", require_results)
huf_decode_stream_from :: proc "contextless" (tbl: ^Huf_Table, br_ptr: ^Bit_Reader, dst: []u8) -> bool #no_bounds_check {
	br := br_ptr^
	entries := &tbl.entries
	shift := (uint(64) - uint(tbl.log)) & 63
	out := raw_data(dst)
	n := len(dst)
	i := 0

	// Fast path: 4 symbols per refill. After `bc &= 7`, >= 57 bits are buffered (`4 * HUF_MAX_LOG = 44 <= 57`),
	// and `bc <= 7 + 44 = 51 => bytes = bc >> 3 <= 6 < 8`, so `br.ptr - bytes >= br.start` never underflows.
	for n - i >= 4 && uintptr(br.ptr) - uintptr(br.start) >= 8 {
		bytes := br.bits_consumed >> 3
		br.ptr = ([^]u8)(uintptr(br.ptr) - uintptr(bytes))
		bc := br.bits_consumed & 7
		bits := u64(intrinsics.unaligned_load((^u64le)(br.ptr)))
		#unroll for k in 0 ..< 4 {
			e := entries[(bits << (bc & 63)) >> shift]
			out[i + k] = e.symbol
			bc += uint(e.num_bits)
		}
		br.bits = bits
		br.bits_consumed = bc
		i += 4
	}

	// Tail path: exact remaining-bit checks near start of bitstream.
	for i < n {
		if !bit_reader_refill(&br) || br.bits_consumed >= 64 {
			return false
		}
		e := entries[(br.bits << (br.bits_consumed & 63)) >> shift]
		br.bits_consumed += uint(e.num_bits)
		if br.bits_consumed > 64 {
			return false
		}
		out[i] = e.symbol
		i += 1
	}
	return bit_reader_finished(&br)
}

// Decodes a single Huffman backward bitstream into `dst` (exact length `len(dst)`).
@(private = "file", require_results)
huf_decode_stream :: proc "contextless" (tbl: ^Huf_Table, src: []u8, dst: []u8) -> bool #no_bounds_check {
	if tbl.log == 0 {
		return false
	}
	br, ok := bit_reader_init(src)
	if !ok {
		return false
	}
	return huf_decode_stream_from(tbl, &br, dst)
}

// Decodes a 4-stream Huffman literals block into `dst` (exact length `len(dst)`), interleaving all 4 streams.
@(private = "file", require_results)
huf_decode_4streams :: proc "contextless" (tbl: ^Huf_Table, src: []u8, dst: []u8) -> bool #no_bounds_check {
	if tbl.log == 0 || len(src) < 6 {
		return false
	}
	s1 := int(u16(intrinsics.unaligned_load((^u16le)(raw_data(src)[0:]))))
	s2 := int(u16(intrinsics.unaligned_load((^u16le)(raw_data(src)[2:]))))
	s3 := int(u16(intrinsics.unaligned_load((^u16le)(raw_data(src)[4:]))))
	body := src[6:]
	if s1 + s2 + s3 >= len(body) {
		return false
	}
	s4 := len(body) - s1 - s2 - s3
	if s1 == 0 || s2 == 0 || s3 == 0 {
		return false
	}

	regen := len(dst)
	// libzstd rejects 4-stream regen < 6; for regen >= 6, 3 * ceil(regen/4) <= regen always holds.
	if regen < 6 {
		return false
	}
	seg := (regen + 3) / 4
	off2 := s1
	off3 := off2 + s2
	off4 := off3 + s3

	br1, ok1 := bit_reader_init(body[0:][:s1])
	br2, ok2 := bit_reader_init(body[off2:][:s2])
	br3, ok3 := bit_reader_init(body[off3:][:s3])
	br4, ok4 := bit_reader_init(body[off4:][:s4])
	if !ok1 || !ok2 || !ok3 || !ok4 {
		return false
	}

	entries := &tbl.entries
	shift := (uint(64) - uint(tbl.log)) & 63
	o1 := raw_data(dst)
	o2 := o1[seg:]
	o3 := o2[seg:]
	o4 := o3[seg:]
	n4 := regen - 3 * seg
	i := 0

	// 4-way interleaved fast loop: 16 bytes (4 per stream) per refill. Same underflow proof as 1-stream:
	// `bc_k <= 7 + 44 = 51 => bc_k >> 3 <= 6 < 8`, so each `br_k.ptr` stays `>= br_k.start`.
	for n4 - i >= 4 &&
		uintptr(br1.ptr) - uintptr(br1.start) >= 8 &&
		uintptr(br2.ptr) - uintptr(br2.start) >= 8 &&
		uintptr(br3.ptr) - uintptr(br3.start) >= 8 &&
		uintptr(br4.ptr) - uintptr(br4.start) >= 8 {
		br1.ptr = ([^]u8)(uintptr(br1.ptr) - uintptr(br1.bits_consumed >> 3))
		br2.ptr = ([^]u8)(uintptr(br2.ptr) - uintptr(br2.bits_consumed >> 3))
		br3.ptr = ([^]u8)(uintptr(br3.ptr) - uintptr(br3.bits_consumed >> 3))
		br4.ptr = ([^]u8)(uintptr(br4.ptr) - uintptr(br4.bits_consumed >> 3))
		bc1 := br1.bits_consumed & 7
		bc2 := br2.bits_consumed & 7
		bc3 := br3.bits_consumed & 7
		bc4 := br4.bits_consumed & 7
		b1 := u64(intrinsics.unaligned_load((^u64le)(br1.ptr)))
		b2 := u64(intrinsics.unaligned_load((^u64le)(br2.ptr)))
		b3 := u64(intrinsics.unaligned_load((^u64le)(br3.ptr)))
		b4 := u64(intrinsics.unaligned_load((^u64le)(br4.ptr)))

		#unroll for k in 0 ..< 4 {
			e1 := entries[(b1 << (bc1 & 63)) >> shift]
			e2 := entries[(b2 << (bc2 & 63)) >> shift]
			e3 := entries[(b3 << (bc3 & 63)) >> shift]
			e4 := entries[(b4 << (bc4 & 63)) >> shift]
			o1[i + k] = e1.symbol; bc1 += uint(e1.num_bits)
			o2[i + k] = e2.symbol; bc2 += uint(e2.num_bits)
			o3[i + k] = e3.symbol; bc3 += uint(e3.num_bits)
			o4[i + k] = e4.symbol; bc4 += uint(e4.num_bits)
		}

		br1.bits = b1; br1.bits_consumed = bc1
		br2.bits = b2; br2.bits_consumed = bc2
		br3.bits = b3; br3.bits_consumed = bc3
		br4.bits = b4; br4.bits_consumed = bc4
		i += 4
	}

	if !huf_decode_stream_from(tbl, &br1, dst[i:seg]) { return false }
	if !huf_decode_stream_from(tbl, &br2, dst[seg + i:2 * seg]) { return false }
	if !huf_decode_stream_from(tbl, &br3, dst[2 * seg + i:3 * seg]) { return false }
	if !huf_decode_stream_from(tbl, &br4, dst[3 * seg + i:regen]) { return false }
	return true
}

// Ensures `st.lit_scratch` has at least `regen` bytes. Precondition: `regen >= 0`.
@(private = "file", require_results)
ensure_lit_scratch :: proc(st: ^Frame_State, regen: int) -> ([]u8, Error) #no_bounds_check {
	if len(st.lit_scratch) < regen {
		if rerr := non_zero_resize(&st.lit_scratch, regen); rerr != nil || len(st.lit_scratch) < regen {
			return nil, .Out_Of_Memory
		}
	}
	return st.lit_scratch[:regen], .None
}

// Decodes the Literals section of a Compressed_Block and returns a slice into `block` (Raw) or `st.lit_scratch`.
// Precondition: `0 <= max_block_out <= MAX_BLOCK_SIZE`.
@(require_results)
decode_literals :: #force_no_inline proc(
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
		dst := ensure_lit_scratch(st, regen) or_return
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
			hok: bool
			tree_used, hok = huf_read_table(&st.huf, payload)
			if !hok {
				return nil, 0, .Malformed_Huffman
			}
		} else if st.huf.log == 0 {
			return nil, 0, .Malformed_Huffman
		}
		// `huf_read_table` guarantees `0 <= tree_used <= len(payload)`.
		streams := payload[tree_used:]
		dst := ensure_lit_scratch(st, regen) or_return
		ok := huf_decode_4streams(&st.huf, streams, dst) if four_streams else huf_decode_stream(&st.huf, streams, dst)
		if !ok {
			return nil, 0, .Malformed_Huffman
		}
		return dst, hdr_len + comp, .None
	}
	return nil, 0, .Malformed_Literals
}
