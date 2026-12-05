package zstd

import "base:intrinsics"

// Canonical Huffman tree builder and 1-stream / 4-stream literals decoder (RFC 8878 §4.2).

@(private)
HUF_MAX_LOG :: 11
@(private)
HUF_MAX_TABLE_SIZE :: 1 << HUF_MAX_LOG // 2048 entries

@(private)
Huf_Entry :: struct {
	symbol:   u8,
	num_bits: u8,
}

@(private)
Huf_Table :: struct {
	entries: [HUF_MAX_TABLE_SIZE]Huf_Entry,
	log:     u8,
	ready:   bool,
}

// Parses a Huffman tree description (RFC 8878 §4.2.1) from `src`, builds `tbl`, and returns bytes consumed.
@(private)
huf_read_table :: proc "contextless" (tbl: ^Huf_Table, src: []u8) -> (consumed: int, ok: bool) #no_bounds_check {
	if len(src) == 0 {
		return 0, false
	}
	header := src[0]
	weights: [256]u8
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
		// FSE-compressed weights (two interleaved FSE states, accuracy log <= 6).
		comp_size := int(header)
		if comp_size == 0 || 1 + comp_size > len(src) {
			return 0, false
		}
		payload := src[1:][:comp_size]
		fse_tbl: FSE_Table
		fse_len, fok := fse_read_table(&fse_tbl, payload, 12, 6)
		if !fok || fse_len >= len(payload) {
			return 0, false
		}
		br, bok := bit_reader_init(payload[fse_len:])
		if !bok {
			return 0, false
		}
		log := uint(fse_tbl.log)
		if br.bits_left < i64(log * 2) {
			return 0, false
		}
		st1 := u32(bit_read(&br, log))
		st2 := u32(bit_read(&br, log))

		for {
			if num_weights >= 255 {
				return 0, false
			}
			e1 := fse_tbl.entries[st1]
			if e1.symbol > HUF_MAX_LOG {
				return 0, false
			}
			weights[num_weights] = e1.symbol
			num_weights += 1
			st1 = u32(e1.new_state) + u32(bit_read(&br, uint(e1.num_bits)))
			if br.bits_left < 0 {
				if num_weights >= 256 {
					return 0, false
				}
				e2 := fse_tbl.entries[st2]
				if e2.symbol > HUF_MAX_LOG {
					return 0, false
				}
				weights[num_weights] = e2.symbol
				num_weights += 1
				break
			}

			if num_weights >= 255 {
				return 0, false
			}
			e2 := fse_tbl.entries[st2]
			if e2.symbol > HUF_MAX_LOG {
				return 0, false
			}
			weights[num_weights] = e2.symbol
			num_weights += 1
			st2 = u32(e2.new_state) + u32(bit_read(&br, uint(e2.num_bits)))
			if br.bits_left < 0 {
				if num_weights >= 256 {
					return 0, false
				}
				e1_end := fse_tbl.entries[st1]
				if e1_end.symbol > HUF_MAX_LOG {
					return 0, false
				}
				weights[num_weights] = e1_end.symbol
				num_weights += 1
				break
			}
		}
		consumed = 1 + comp_size
	}

	if num_weights == 0 || num_weights > 255 {
		return 0, false
	}

	// Compute implicit final symbol's weight so Kraft sum equals a power of two (`1 << table_log`).
	weight_sum := u32(0)
	rank_count: [HUF_MAX_LOG + 1]u32
	for i in 0 ..< num_weights {
		w := weights[i]
		if w > 0 {
			weight_sum += u32(1) << (w - 1)
			rank_count[w] += 1
		}
	}
	if weight_sum == 0 {
		return 0, false
	}
	table_log := high_bit32(weight_sum) + 1
	if table_log == 0 || table_log > HUF_MAX_LOG {
		return 0, false
	}
	total_weight := u32(1) << table_log
	left := total_weight - weight_sum
	if left == 0 || (left & (left - 1)) != 0 {
		return 0, false
	}
	last_weight := u8(high_bit32(left) + 1)
	if last_weight > u8(table_log) {
		return 0, false
	}
	weights[num_weights] = last_weight
	rank_count[last_weight] += 1
	num_syms := num_weights + 1

	// Build prefix lookup table: ascending weights from `1..=table_log`, ascending symbol order within each weight.
	rank_start: [HUF_MAX_LOG + 2]u32
	cur := u32(0)
	for w in 1 ..= table_log {
		rank_start[w] = cur
		cur += rank_count[w] << (w - 1)
	}
	if cur != total_weight {
		return 0, false
	}

	for s in 0 ..< num_syms {
		w := weights[s]
		if w == 0 {
			continue
		}
		nb := u8(table_log + 1 - u32(w))
		span := u32(1) << (w - 1)
		start := rank_start[w]
		rank_start[w] = start + span
		entry := Huf_Entry{symbol = u8(s), num_bits = nb}
		for k in start ..< start + span {
			tbl.entries[k] = entry
		}
	}

	tbl.log = u8(table_log)
	tbl.ready = true
	return consumed, true
}

// Decodes a single Huffman backward bitstream into `dst` (exact length `len(dst)`).
@(private)
huf_decode_stream :: proc "contextless" (tbl: ^Huf_Table, src: []u8, dst: []u8) -> bool #no_bounds_check {
	if !tbl.ready {
		return false
	}
	br, ok := bit_reader_init(src)
	if !ok {
		return false
	}
	log := uint(tbl.log)
	for i in 0 ..< len(dst) {
		if br.bits_left <= 0 {
			return false
		}
		idx := bit_peek(&br, log)
		e := tbl.entries[idx]
		if br.bits_left < i64(e.num_bits) {
			return false
		}
		dst[i] = e.symbol
		bit_consume(&br, uint(e.num_bits))
	}
	return br.bits_left == 0
}

// Decodes a 4-stream Huffman literals block into `dst` (exact length `len(dst)`).
@(private)
huf_decode_4streams :: proc "contextless" (tbl: ^Huf_Table, src: []u8, dst: []u8) -> bool #no_bounds_check {
	if len(src) < 6 {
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
	if s1 == 0 || s2 == 0 || s3 == 0 || s4 == 0 {
		return false
	}

	regen := len(dst)
	seg := (regen + 3) / 4
	if seg * 3 > regen {
		return false
	}
	off1 := 0
	off2 := off1 + s1
	off3 := off2 + s2
	off4 := off3 + s3

	if !huf_decode_stream(tbl, body[off1:][:s1], dst[0:seg]) { return false }
	if !huf_decode_stream(tbl, body[off2:][:s2], dst[seg:2 * seg]) { return false }
	if !huf_decode_stream(tbl, body[off3:][:s3], dst[2 * seg:3 * seg]) { return false }
	if !huf_decode_stream(tbl, body[off4:][:s4], dst[3 * seg:regen]) { return false }
	return true
}
