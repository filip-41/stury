package zstd

import "base:intrinsics"

// Finite State Entropy (tANS) decoder, predefined RFC 8878 Appendix A tables, and backward bitstream reader.

@(private)
FSE_MAX_LOG :: 9
@(private)
FSE_MAX_TABLE_SIZE :: 1 << FSE_MAX_LOG // 512 entries

@(private)
FSE_Entry :: struct {
	new_state: u16,
	symbol:    u8,
	num_bits:  u8,
}

@(private)
FSE_Table :: struct {
	entries: [FSE_MAX_TABLE_SIZE]FSE_Entry,
	log:     u8,
	ready:   bool,
}

// Backward bitstream reader (RFC 8878 §4.1 / §4.2.2): streams end with a sentinel `1` bit in the final byte
// and bits are consumed from MSB of the stream down to bit 0 of byte 0.
@(private)
Bit_Reader :: struct {
	src:       []u8,
	bits_left: i64, // exact number of unread bits remaining; negative indicates overflow (zero-padded)
}

@(private)
bit_reader_init :: proc "contextless" (src: []u8) -> (br: Bit_Reader, ok: bool) #no_bounds_check {
	if len(src) == 0 {
		return {}, false
	}
	last := src[len(src) - 1]
	if last == 0 {
		return {}, false
	}
	// Highest set bit in `last` is the sentinel 1-bit; everything below it is payload.
	lead := u32(intrinsics.count_leading_zeros(last))
	sentinel_bit := 7 - int(lead) // 0..7
	total_bits := i64(len(src) - 1) * 8 + i64(sentinel_bit)
	return Bit_Reader{src = src, bits_left = total_bits}, true
}

// Reads `n` bits (0..=56) from the top of the backward bitstream without advancing past bit 0 cleanly.
// If `n > bits_left`, returns zero-padded low bits and sets `bits_left < 0` (overflow marker used by FSE weight loops).
@(private)
bit_read :: proc "contextless" (br: ^Bit_Reader, n: uint) -> u64 #no_bounds_check {
	if n == 0 {
		return 0
	}
	if br.bits_left <= 0 {
		br.bits_left -= i64(n)
		return 0
	}
	avail := uint(min(br.bits_left, i64(n)))
	pad := n - avail
	hi_bit := br.bits_left // exclusive upper bit index
	lo_bit := hi_bit - i64(avail)
	br.bits_left -= i64(n)

	// Extract `avail` bits in `[lo_bit, hi_bit)` from `br.src` (little-endian byte order).
	byte_lo := int(lo_bit >> 3)
	bit_off := uint(lo_bit & 7)
	val: u64
	if byte_lo + 8 <= len(br.src) {
		val = u64(intrinsics.unaligned_load((^u64le)(raw_data(br.src)[byte_lo:]))) >> bit_off
	} else {
		shift := uint(0)
		for b := byte_lo; b < len(br.src) && shift < 64; b += 1 {
			val |= u64(br.src[b]) << shift
			shift += 8
		}
		val >>= bit_off
	}
	mask := (u64(1) << avail) - 1 if avail < 64 else max(u64)
	return (val & mask) << pad
}

// Peeks up to `n` bits (1..=11) from the top of the backward bitstream, zero-padding at the low end if fewer remain.
@(private)
bit_peek :: proc "contextless" (br: ^Bit_Reader, n: uint) -> u64 #no_bounds_check {
	if n == 0 || br.bits_left <= 0 {
		return 0
	}
	avail := uint(min(br.bits_left, i64(n)))
	pad := n - avail
	lo_bit := br.bits_left - i64(avail)
	byte_lo := int(lo_bit >> 3)
	bit_off := uint(lo_bit & 7)
	val: u64
	if byte_lo + 8 <= len(br.src) {
		val = u64(intrinsics.unaligned_load((^u64le)(raw_data(br.src)[byte_lo:]))) >> bit_off
	} else {
		shift := uint(0)
		for b := byte_lo; b < len(br.src) && shift < 64; b += 1 {
			val |= u64(br.src[b]) << shift
			shift += 8
		}
		val >>= bit_off
	}
	mask := (u64(1) << avail) - 1
	return (val & mask) << pad
}

@(private)
bit_consume :: #force_inline proc "contextless" (br: ^Bit_Reader, n: uint) {
	br.bits_left -= i64(n)
}

@(private)
high_bit32 :: #force_inline proc "contextless" (v: u32) -> u32 {
	return 31 - intrinsics.count_leading_zeros(v)
}

// Forward LSB-first bit reader for FSE table distribution headers (RFC 8878 §4.1.1).
@(private = "file")
Fwd_Bits :: struct {
	src: []u8,
	pos: int, // bit offset from start of `src`
}

@(private = "file")
fwd_peek :: proc "contextless" (fb: ^Fwd_Bits, n: uint) -> u32 #no_bounds_check {
	if n == 0 {
		return 0
	}
	byte_pos := fb.pos >> 3
	bit_off := uint(fb.pos & 7)
	if byte_pos >= len(fb.src) {
		return 0
	}
	val: u64
	if byte_pos + 8 <= len(fb.src) {
		val = u64(intrinsics.unaligned_load((^u64le)(raw_data(fb.src)[byte_pos:]))) >> bit_off
	} else {
		shift := uint(0)
		for b := byte_pos; b < len(fb.src) && shift < 64; b += 1 {
			val |= u64(fb.src[b]) << shift
			shift += 8
		}
		val >>= bit_off
	}
	return u32(val & ((u64(1) << n) - 1))
}

@(private = "file")
fwd_bytes_used :: #force_inline proc "contextless" (fb: ^Fwd_Bits) -> int {
	return (fb.pos + 7) >> 3
}

// Builds an FSE decoding table from normalized symbol probabilities `probs[0..<num_syms]` (RFC 8878 §4.1.1).
// Negative probability `-1` means "less than 1" (allocated from the top of the table downward with `num_bits = log`).
@(private)
fse_build_table :: proc "contextless" (tbl: ^FSE_Table, probs: []i16, accuracy_log: u8) -> bool #no_bounds_check {
	if accuracy_log > FSE_MAX_LOG {
		return false
	}
	table_size := u32(1) << accuracy_log
	table_mask := table_size - 1
	step := (table_size >> 1) + (table_size >> 3) + 3

	sym_next: [256]u16
	high_threshold := table_size - 1
	pos := u32(0)

	// Pass 1: place "less than 1" (`prob == -1`) symbols at top of table, and verify total probability == table_size.
	sum := i32(0)
	for p, s in probs {
		if p == -1 {
			if sum >= i32(table_size) {
				return false
			}
			tbl.entries[high_threshold].symbol = u8(s)
			high_threshold -= 1
			sym_next[s] = 1
			sum += 1
		} else if p > 0 {
			sym_next[s] = u16(p)
			sum += i32(p)
		} else if p < -1 {
			return false
		}
	}
	if sum != i32(table_size) {
		return false
	}

	// Pass 2: spread remaining symbols across `0..=high_threshold`.
	for p, s in probs {
		if p <= 0 {
			continue
		}
		for _ in 0 ..< int(p) {
			tbl.entries[pos].symbol = u8(s)
			pos = (pos + step) & table_mask
			for pos > high_threshold {
				pos = (pos + step) & table_mask
			}
		}
	}
	if pos != 0 {
		return false
	}

	// Pass 3: compute `num_bits` and `new_state` baseline for every table entry.
	for i in 0 ..< table_size {
		s := tbl.entries[i].symbol
		next_state := u32(sym_next[s])
		sym_next[s] += 1
		nb := u32(accuracy_log) - high_bit32(next_state)
		tbl.entries[i].num_bits = u8(nb)
		tbl.entries[i].new_state = u16((next_state << nb) - table_size)
	}

	tbl.log = accuracy_log
	tbl.ready = true
	return true
}

// Builds a single-entry RLE FSE table that always emits `sym` without reading any bits.
@(private)
fse_build_rle :: proc "contextless" (tbl: ^FSE_Table, sym: u8) {
	tbl.entries[0] = {new_state = 0, symbol = sym, num_bits = 0}
	tbl.log = 0
	tbl.ready = true
}

// Parses a compressed FSE distribution header from `src` (RFC 8878 §4.1.1) and populates `tbl`.
// Returns bytes consumed from `src`.
@(private)
fse_read_table :: proc "contextless" (tbl: ^FSE_Table, src: []u8, max_sym: int, max_log: u8) -> (consumed: int, ok: bool) #no_bounds_check {
	if len(src) == 0 {
		return 0, false
	}
	fb := Fwd_Bits{src = src, pos = 0}
	total_bits := len(src) * 8
	if total_bits < 4 {
		return 0, false
	}

	accuracy_log := u8(fwd_peek(&fb, 4) + 5)
	fb.pos += 4
	if accuracy_log > max_log || accuracy_log > FSE_MAX_LOG {
		return 0, false
	}

	remaining := i32(1 << accuracy_log) + 1
	threshold := i32(1 << accuracy_log)
	nb_bits := uint(accuracy_log) + 1

	probs: [256]i16
	sym := 0
	prev_zero := false

	for remaining > 1 && sym <= max_sym {
		if prev_zero {
			// Repeat-zero run: 2 bits at a time; value 3 adds 3 and continues.
			for {
				if fb.pos + 2 > total_bits {
					return 0, false
				}
				rep := int(fwd_peek(&fb, 2))
				fb.pos += 2
				sym += rep
				if sym > max_sym + 1 {
					return 0, false
				}
				if rep < 3 {
					break
				}
			}
			prev_zero = false
			if sym > max_sym {
				break
			}
		}

		if fb.pos >= total_bits {
			return 0, false
		}
		max_val := 2 * threshold - 1 - remaining
		low_bits := nb_bits - 1
		small := i32(fwd_peek(&fb, low_bits))
		val: i32
		if small < max_val {
			val = small
			fb.pos += int(low_bits)
		} else {
			if fb.pos + int(nb_bits) > total_bits {
				return 0, false
			}
			full := i32(fwd_peek(&fb, nb_bits))
			val = full
			if val >= threshold {
				val -= max_val
			}
			fb.pos += int(nb_bits)
		}

		prob := val - 1
		if prob == -1 {
			remaining -= 1
		} else {
			remaining -= prob
		}
		if remaining < 1 {
			return 0, false
		}
		probs[sym] = i16(prob)
		sym += 1
		prev_zero = (prob == 0)

		for remaining < threshold {
			nb_bits -= 1
			threshold >>= 1
		}
	}

	if remaining != 1 {
		return 0, false
	}
	used := fwd_bytes_used(&fb)
	if used > len(src) {
		return 0, false
	}
	if !fse_build_table(tbl, probs[:sym], accuracy_log) {
		return 0, false
	}
	return used, true
}

// RFC 8878 Appendix A predefined FSE distributions.
@(private, rodata)
PREDEF_LL_PROBS := [36]i16 {
	4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
	-1, -1, -1, -1,
}

@(private, rodata)
PREDEF_ML_PROBS := [53]i16 {
	1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1,
	-1, -1, -1, -1, -1,
}

@(private, rodata)
PREDEF_OF_PROBS := [29]i16 {
	1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1,
}

@(private)
fse_build_predefined_ll :: proc "contextless" (tbl: ^FSE_Table) {
	p := PREDEF_LL_PROBS
	_ = fse_build_table(tbl, p[:], 6)
}

@(private)
fse_build_predefined_ml :: proc "contextless" (tbl: ^FSE_Table) {
	p := PREDEF_ML_PROBS
	_ = fse_build_table(tbl, p[:], 6)
}

@(private)
fse_build_predefined_of :: proc "contextless" (tbl: ^FSE_Table) {
	p := PREDEF_OF_PROBS
	_ = fse_build_table(tbl, p[:], 5)
}

// RFC 8878 §3.1.1.3.2.1.1 Literal Length and Match Length base + extra-bit tables.
@(private, rodata)
LL_BASE := [36]u32 {
	0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
	16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096,
	8192, 16384, 32768, 65536,
}

@(private, rodata)
LL_BITS := [36]u8 {
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12,
	13, 14, 15, 16,
}

@(private, rodata)
ML_BASE := [53]u32 {
	3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
	19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34,
	35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051,
	4099, 8195, 16387, 32771, 65539,
}

@(private, rodata)
ML_BITS := [53]u8 {
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11,
	12, 13, 14, 15, 16,
}
