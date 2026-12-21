#+private
package zstd

import "base:intrinsics"

// Finite State Entropy (tANS) decoder, prebuilt RFC 8878 Appendix A tables, and 64-bit backward bitstream reader.

FSE_MIN_LOG :: 5
FSE_MAX_LOG :: 9
FSE_MAX_TABLE_SIZE :: 1 << FSE_MAX_LOG

FSE_Entry :: bit_field u32 {
	new_state: u16 | 16,
	symbol:    u8  | 8,
	num_bits:  u8  | 8,
}
#assert(size_of(FSE_Entry) == 4)

// 64-bit refillable backward bitstream reader (RFC 8878 §4.1 / §4.2.2).
// Streams end with a sentinel `1` bit in the final byte; payload bits are consumed from MSB down to bit 0 of byte 0.
Bit_Reader :: struct {
	bits:          u64,   // 64-bit bit window; bit (63 - bits_consumed) is the next unread bit
	bits_consumed: uint,  // 0..=64 in valid state; > 64 indicates overflow past bit 0
	ptr:           [^]u8, // current 8-byte load cursor; always in [start, end-8] while ptr > start
	start:         [^]u8, // base pointer of the bitstream buffer
}

@(require_results)
bit_reader_init :: #force_inline proc "contextless" (src: []u8) -> (br: Bit_Reader, ok: bool) {
	n := len(src)
	if n == 0 {
		return {}, false
	}
	start := raw_data(src)
	last := start[n - 1]
	if last == 0 {
		return {}, false
	}
	lead := uint(intrinsics.count_leading_zeros(last))
	if n >= 8 {
		ptr := start[n - 8:]
		return Bit_Reader{
			bits          = u64(intrinsics.unaligned_load((^u64le)(ptr))),
			bits_consumed = lead + 1,
			ptr           = ptr,
			start         = start,
		}, true
	}
	return Bit_Reader{
		bits          = fwd_load(src, 0),
		bits_consumed = uint(8 - n) * 8 + lead + 1,
		ptr           = start,
		start         = start,
	}, true
}

// Reloads the 64-bit bit window so at least 57 unread bits are buffered while `ptr > start` after refill
// (or the entire remaining stream once `ptr == start`). Returns false on prior overflow (`bits_consumed > 64`).
bit_reader_refill :: #force_inline proc "contextless" (br: ^Bit_Reader) -> bool {
	if br.bits_consumed > 64 {
		return false
	}
	avail := uintptr(br.ptr) - uintptr(br.start)
	bytes := br.bits_consumed >> 3
	if avail >= 8 {
		br.ptr = ([^]u8)(uintptr(br.ptr) - uintptr(bytes))
		br.bits_consumed &= 7
		br.bits = u64(intrinsics.unaligned_load((^u64le)(br.ptr)))
		return true
	}
	if avail == 0 {
		return true
	}
	step := min(uintptr(bytes), avail)
	br.ptr = ([^]u8)(uintptr(br.ptr) - step)
	br.bits_consumed -= uint(step) * 8
	br.bits = u64(intrinsics.unaligned_load((^u64le)(br.ptr)))
	return true
}

// Reads `n` bits (`0..=56`) from the top of the buffered window and advances `bits_consumed`.
// Caller must refill beforehand and verify `br.bits_consumed <= 64` afterward to detect underflow.
bit_reader_read :: #force_inline proc "contextless" (br: ^Bit_Reader, n: uint) -> u64 {
	bc := br.bits_consumed
	br.bits_consumed = bc + n
	return ((br.bits << (bc & 63)) >> 1) >> ((63 - n) & 63)
}

@(require_results)
bit_reader_finished :: #force_inline proc "contextless" (br: ^Bit_Reader) -> bool {
	return br.ptr == br.start && br.bits_consumed == 64
}

// Returns the 0-based index of the highest set bit. Precondition: `v != 0`.
@(require_results)
high_bit32 :: #force_inline proc "contextless" (v: u32) -> u32 {
	return 31 - intrinsics.count_leading_zeros(v)
}

// Loads up to 8 little-endian bytes from `src[byte_pos:]`, zero-padded past `len(src)`. Precondition: `byte_pos >= 0`.
fwd_load :: #force_no_inline proc "contextless" (src: []u8, byte_pos: int) -> u64 #no_bounds_check {
	rem := len(src) - byte_pos
	if rem >= 8 {
		return u64(intrinsics.unaligned_load((^u64le)(raw_data(src)[byte_pos:])))
	}
	if rem <= 0 {
		return 0
	}
	val := u64(0)
	for i := rem - 1; i >= 0; i -= 1 {
		val = (val << 8) | u64(src[byte_pos + i])
	}
	return val
}

// Spreads normalized FSE symbol probabilities `probs` into `table_sym[0 ..< 1<<accuracy_log]` (RFC 8878 §4.1.1).
// Enforces `FSE_MIN_LOG <= accuracy_log <= FSE_MAX_LOG`, `len(probs) <= 256`, `len(table_sym) >= 1 << accuracy_log`,
// total probability == `1 << accuracy_log`, and exact cursor wrap (`pos == 0`).
@(require_results)
fse_spread_symbols :: proc "contextless" (table_sym: []u8, probs: []i16, accuracy_log: u8) -> bool #no_bounds_check {
	if accuracy_log < FSE_MIN_LOG || accuracy_log > FSE_MAX_LOG || len(probs) > 256 {
		return false
	}
	table_size := u32(1) << accuracy_log
	if len(table_sym) < int(table_size) {
		return false
	}
	table_mask := table_size - 1
	step := (table_size >> 1) + (table_size >> 3) + 3
	high_threshold := i32(table_size) - 1

	// Pass 1: place "less than 1" (`prob == -1`) symbols at top of table, and verify total probability == table_size.
	sum := i32(0)
	for p, s in probs {
		if p == -1 {
			if sum >= i32(table_size) {
				return false
			}
			table_sym[high_threshold] = u8(s)
			high_threshold -= 1
			sum += 1
		} else if p > 0 {
			sum += i32(p)
		} else if p < -1 {
			return false
		}
	}
	if sum != i32(table_size) {
		return false
	}

	// Pass 2: spread remaining symbols across `0..=high_threshold`.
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
	return pos == 0
}

// Builds an FSE decoding table into `entries[0 ..< 1<<accuracy_log]` from normalized symbol probabilities.
@(private = "file", require_results)
fse_build_table :: proc "contextless" (entries: []FSE_Entry, probs: []i16, accuracy_log: u8) -> bool #no_bounds_check {
	if accuracy_log < FSE_MIN_LOG || accuracy_log > FSE_MAX_LOG || len(probs) > 256 {
		return false
	}
	table_size := u32(1) << accuracy_log
	if len(entries) < int(table_size) {
		return false
	}
	table_sym: [FSE_MAX_TABLE_SIZE]u8 = ---
	if !fse_spread_symbols(table_sym[:], probs, accuracy_log) {
		return false
	}
	sym_next: [256]u16 = ---
	for p, s in probs {
		sym_next[s] = 1 if p == -1 else u16(p)
	}
	// Pass 3: compute `num_bits` and `new_state` baseline for every table entry in one 32-bit store.
	for i in 0 ..< table_size {
		s := table_sym[i]
		next_state := u32(sym_next[s])
		sym_next[s] += 1
		nb := u32(accuracy_log) - high_bit32(next_state)
		entries[i] = FSE_Entry{new_state = u16((next_state << (nb & 31)) - table_size), symbol = s, num_bits = u8(nb)}
	}
	return true
}

// Parses a compressed FSE distribution header from `src` (RFC 8878 §4.1.1) into `entries`.
// Returns accuracy log and bytes consumed from `src`. Internal guards bound `sym <= max_sym <= 255` and `len(entries)`.
@(require_results)
fse_read_table :: proc "contextless" (entries: []FSE_Entry, src: []u8, max_sym: int, max_log: u8) -> (accuracy_log: u8, consumed: int, ok: bool) #no_bounds_check {
	if len(src) == 0 || max_sym < 0 || max_sym > 255 {
		return 0, 0, false
	}
	total_bits := i64(len(src)) * 8
	byte_pos := 0
	bit_pos := 0
	bits := fwd_load(src, 0)

	accuracy_log = u8((bits & 0x0F) + 5)
	bit_pos = 4
	if accuracy_log > max_log || accuracy_log > FSE_MAX_LOG {
		return 0, 0, false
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
				if bit_pos >= 32 {
					byte_pos += bit_pos >> 3
					bit_pos &= 7
					bits = fwd_load(src, byte_pos)
				}
				if i64(byte_pos) * 8 + i64(bit_pos) + 2 > total_bits {
					return 0, 0, false
				}
				rep := int((bits >> (uint(bit_pos) & 63)) & 3)
				bit_pos += 2
				sym += rep
				if sym > max_sym {
					return 0, 0, false
				}
				if rep < 3 {
					break
				}
			}
			prev_zero = false
		}

		if bit_pos >= 32 {
			byte_pos += bit_pos >> 3
			bit_pos &= 7
			bits = fwd_load(src, byte_pos)
		}
		cur_bits := i64(byte_pos) * 8 + i64(bit_pos)
		max_val := 2 * threshold - 1 - remaining
		low_bits := nb_bits - 1
		if cur_bits + i64(low_bits) > total_bits {
			return 0, 0, false
		}
		window := bits >> (uint(bit_pos) & 63)
		small := i32(window & u64(threshold - 1))
		val: i32
		if small < max_val {
			val = small
			bit_pos += int(low_bits)
		} else {
			if cur_bits + i64(nb_bits) > total_bits {
				return 0, 0, false
			}
			val = i32(window & u64(2 * threshold - 1))
			if val >= threshold {
				val -= max_val
			}
			bit_pos += int(nb_bits)
		}

		prob := val - 1
		if prob == -1 {
			remaining -= 1
		} else {
			remaining -= prob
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
		return 0, 0, false
	}
	used := byte_pos + ((bit_pos + 7) >> 3)
	if !fse_build_table(entries, probs[:sym], accuracy_log) {
		return 0, 0, false
	}
	return accuracy_log, used, true
}

// Prebuilt RFC 8878 Appendix A predefined FSE tables (LL log=6, ML log=6, OF log=5).
@(rodata)
PREDEF_LL_ENTRIES := [64]FSE_Entry {
	{new_state = 0, symbol = 0, num_bits = 4}, {new_state = 16, symbol = 0, num_bits = 4}, {new_state = 32, symbol = 1, num_bits = 5}, {new_state = 0, symbol = 3, num_bits = 5}, {new_state = 0, symbol = 4, num_bits = 5}, {new_state = 0, symbol = 6, num_bits = 5}, {new_state = 0, symbol = 7, num_bits = 5}, {new_state = 0, symbol = 9, num_bits = 5},
	{new_state = 0, symbol = 10, num_bits = 5}, {new_state = 0, symbol = 12, num_bits = 5}, {new_state = 0, symbol = 14, num_bits = 6}, {new_state = 0, symbol = 16, num_bits = 5}, {new_state = 0, symbol = 18, num_bits = 5}, {new_state = 0, symbol = 19, num_bits = 5}, {new_state = 0, symbol = 21, num_bits = 5}, {new_state = 0, symbol = 22, num_bits = 5},
	{new_state = 0, symbol = 24, num_bits = 5}, {new_state = 32, symbol = 25, num_bits = 5}, {new_state = 0, symbol = 26, num_bits = 5}, {new_state = 0, symbol = 27, num_bits = 6}, {new_state = 0, symbol = 29, num_bits = 6}, {new_state = 0, symbol = 31, num_bits = 6}, {new_state = 32, symbol = 0, num_bits = 4}, {new_state = 0, symbol = 1, num_bits = 4},
	{new_state = 0, symbol = 2, num_bits = 5}, {new_state = 32, symbol = 4, num_bits = 5}, {new_state = 0, symbol = 5, num_bits = 5}, {new_state = 32, symbol = 7, num_bits = 5}, {new_state = 0, symbol = 8, num_bits = 5}, {new_state = 32, symbol = 10, num_bits = 5}, {new_state = 0, symbol = 11, num_bits = 5}, {new_state = 0, symbol = 13, num_bits = 6},
	{new_state = 32, symbol = 16, num_bits = 5}, {new_state = 0, symbol = 17, num_bits = 5}, {new_state = 32, symbol = 19, num_bits = 5}, {new_state = 0, symbol = 20, num_bits = 5}, {new_state = 32, symbol = 22, num_bits = 5}, {new_state = 0, symbol = 23, num_bits = 5}, {new_state = 0, symbol = 25, num_bits = 4}, {new_state = 16, symbol = 25, num_bits = 4},
	{new_state = 32, symbol = 26, num_bits = 5}, {new_state = 0, symbol = 28, num_bits = 6}, {new_state = 0, symbol = 30, num_bits = 6}, {new_state = 48, symbol = 0, num_bits = 4}, {new_state = 16, symbol = 1, num_bits = 4}, {new_state = 32, symbol = 2, num_bits = 5}, {new_state = 32, symbol = 3, num_bits = 5}, {new_state = 32, symbol = 5, num_bits = 5},
	{new_state = 32, symbol = 6, num_bits = 5}, {new_state = 32, symbol = 8, num_bits = 5}, {new_state = 32, symbol = 9, num_bits = 5}, {new_state = 32, symbol = 11, num_bits = 5}, {new_state = 32, symbol = 12, num_bits = 5}, {new_state = 0, symbol = 15, num_bits = 6}, {new_state = 32, symbol = 17, num_bits = 5}, {new_state = 32, symbol = 18, num_bits = 5},
	{new_state = 32, symbol = 20, num_bits = 5}, {new_state = 32, symbol = 21, num_bits = 5}, {new_state = 32, symbol = 23, num_bits = 5}, {new_state = 32, symbol = 24, num_bits = 5}, {new_state = 0, symbol = 35, num_bits = 6}, {new_state = 0, symbol = 34, num_bits = 6}, {new_state = 0, symbol = 33, num_bits = 6}, {new_state = 0, symbol = 32, num_bits = 6},
}

@(rodata)
PREDEF_ML_ENTRIES := [64]FSE_Entry {
	{new_state = 0, symbol = 0, num_bits = 6}, {new_state = 0, symbol = 1, num_bits = 4}, {new_state = 32, symbol = 2, num_bits = 5}, {new_state = 0, symbol = 3, num_bits = 5}, {new_state = 0, symbol = 5, num_bits = 5}, {new_state = 0, symbol = 6, num_bits = 5}, {new_state = 0, symbol = 8, num_bits = 5}, {new_state = 0, symbol = 10, num_bits = 6},
	{new_state = 0, symbol = 13, num_bits = 6}, {new_state = 0, symbol = 16, num_bits = 6}, {new_state = 0, symbol = 19, num_bits = 6}, {new_state = 0, symbol = 22, num_bits = 6}, {new_state = 0, symbol = 25, num_bits = 6}, {new_state = 0, symbol = 28, num_bits = 6}, {new_state = 0, symbol = 31, num_bits = 6}, {new_state = 0, symbol = 33, num_bits = 6},
	{new_state = 0, symbol = 35, num_bits = 6}, {new_state = 0, symbol = 37, num_bits = 6}, {new_state = 0, symbol = 39, num_bits = 6}, {new_state = 0, symbol = 41, num_bits = 6}, {new_state = 0, symbol = 43, num_bits = 6}, {new_state = 0, symbol = 45, num_bits = 6}, {new_state = 16, symbol = 1, num_bits = 4}, {new_state = 0, symbol = 2, num_bits = 4},
	{new_state = 32, symbol = 3, num_bits = 5}, {new_state = 0, symbol = 4, num_bits = 5}, {new_state = 32, symbol = 6, num_bits = 5}, {new_state = 0, symbol = 7, num_bits = 5}, {new_state = 0, symbol = 9, num_bits = 6}, {new_state = 0, symbol = 12, num_bits = 6}, {new_state = 0, symbol = 15, num_bits = 6}, {new_state = 0, symbol = 18, num_bits = 6},
	{new_state = 0, symbol = 21, num_bits = 6}, {new_state = 0, symbol = 24, num_bits = 6}, {new_state = 0, symbol = 27, num_bits = 6}, {new_state = 0, symbol = 30, num_bits = 6}, {new_state = 0, symbol = 32, num_bits = 6}, {new_state = 0, symbol = 34, num_bits = 6}, {new_state = 0, symbol = 36, num_bits = 6}, {new_state = 0, symbol = 38, num_bits = 6},
	{new_state = 0, symbol = 40, num_bits = 6}, {new_state = 0, symbol = 42, num_bits = 6}, {new_state = 0, symbol = 44, num_bits = 6}, {new_state = 32, symbol = 1, num_bits = 4}, {new_state = 48, symbol = 1, num_bits = 4}, {new_state = 16, symbol = 2, num_bits = 4}, {new_state = 32, symbol = 4, num_bits = 5}, {new_state = 32, symbol = 5, num_bits = 5},
	{new_state = 32, symbol = 7, num_bits = 5}, {new_state = 32, symbol = 8, num_bits = 5}, {new_state = 0, symbol = 11, num_bits = 6}, {new_state = 0, symbol = 14, num_bits = 6}, {new_state = 0, symbol = 17, num_bits = 6}, {new_state = 0, symbol = 20, num_bits = 6}, {new_state = 0, symbol = 23, num_bits = 6}, {new_state = 0, symbol = 26, num_bits = 6},
	{new_state = 0, symbol = 29, num_bits = 6}, {new_state = 0, symbol = 52, num_bits = 6}, {new_state = 0, symbol = 51, num_bits = 6}, {new_state = 0, symbol = 50, num_bits = 6}, {new_state = 0, symbol = 49, num_bits = 6}, {new_state = 0, symbol = 48, num_bits = 6}, {new_state = 0, symbol = 47, num_bits = 6}, {new_state = 0, symbol = 46, num_bits = 6},
}

@(rodata)
PREDEF_OF_ENTRIES := [32]FSE_Entry {
	{new_state = 0, symbol = 0, num_bits = 5}, {new_state = 0, symbol = 6, num_bits = 4}, {new_state = 0, symbol = 9, num_bits = 5}, {new_state = 0, symbol = 15, num_bits = 5}, {new_state = 0, symbol = 21, num_bits = 5}, {new_state = 0, symbol = 3, num_bits = 5}, {new_state = 0, symbol = 7, num_bits = 4}, {new_state = 0, symbol = 12, num_bits = 5},
	{new_state = 0, symbol = 18, num_bits = 5}, {new_state = 0, symbol = 23, num_bits = 5}, {new_state = 0, symbol = 5, num_bits = 5}, {new_state = 0, symbol = 8, num_bits = 4}, {new_state = 0, symbol = 14, num_bits = 5}, {new_state = 0, symbol = 20, num_bits = 5}, {new_state = 0, symbol = 2, num_bits = 5}, {new_state = 16, symbol = 7, num_bits = 4},
	{new_state = 0, symbol = 11, num_bits = 5}, {new_state = 0, symbol = 17, num_bits = 5}, {new_state = 0, symbol = 22, num_bits = 5}, {new_state = 0, symbol = 4, num_bits = 5}, {new_state = 16, symbol = 8, num_bits = 4}, {new_state = 0, symbol = 13, num_bits = 5}, {new_state = 0, symbol = 19, num_bits = 5}, {new_state = 0, symbol = 1, num_bits = 5},
	{new_state = 16, symbol = 6, num_bits = 4}, {new_state = 0, symbol = 10, num_bits = 5}, {new_state = 0, symbol = 16, num_bits = 5}, {new_state = 0, symbol = 28, num_bits = 5}, {new_state = 0, symbol = 27, num_bits = 5}, {new_state = 0, symbol = 26, num_bits = 5}, {new_state = 0, symbol = 25, num_bits = 5}, {new_state = 0, symbol = 24, num_bits = 5},
}

// RFC 8878 §3.1.1.3.2.1.1 Literal Length and Match Length base + extra-bit tables.
@(rodata)
LL_BASE := [36]u32 {
	0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
	16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096,
	8192, 16384, 32768, 65536,
}

@(rodata)
LL_BITS := [36]u8 {
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12,
	13, 14, 15, 16,
}

@(rodata)
ML_BASE := [53]u32 {
	3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
	19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34,
	35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051,
	4099, 8195, 16387, 32771, 65539,
}

@(rodata)
ML_BITS := [53]u8 {
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11,
	12, 13, 14, 15, 16,
}
