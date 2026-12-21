package msgpack

// Shortest-encoding (`.Compact`) validation rules for MessagePack items and Timestamps.

@(private, rodata)
COMPACT_UINT_MIN := [4]u64{0x80, 0x100, 0x1_0000, 0x1_0000_0000}

@(private, rodata)
COMPACT_STR_MIN := [4]u64{32, 256, 65536, 0}

@(private)
compact_uint_ok :: #force_inline proc "contextless" (b: u8, arg: u64) -> bool {
	return arg >= COMPACT_UINT_MIN[b & 3]
}

// Non-negative values must use positive fixint or uint*; negative values use negative fixint (-32..-1) or narrowest int*.
// Caller passes raw big-endian `arg` of width `1 << (b & 3)` for `b` in `0xd0..=0xd3`.
@(private)
compact_int_ok :: #force_inline proc "contextless" (b: u8, arg: u64) -> bool {
	switch b & 3 {
	case 0: return i8(arg) < -32
	case 1: return i16(arg) < -128
	case 2: return i32(arg) < -32768
	case:   return i64(arg) < -2_147_483_648
	}
}

// Caller passes `b` in `0xd9..=0xdb`.
@(private)
compact_str_ok :: #force_inline proc "contextless" (b: u8, n: u64) -> bool {
	return n >= COMPACT_STR_MIN[(b - 0xd9) & 3]
}

@(private)
compact_bin_ok :: #force_inline proc "contextless" (b: u8, n: u64) -> bool {
	return b == 0xc4 || n >= (0x100 if b == 0xc5 else 0x1_0000)
}

// Caller passes `b` in `0xdc..=0xdf` (fixarray/fixmap are always compact).
@(private)
compact_container_ok :: #force_inline proc "contextless" (b: u8, count: u64) -> bool {
	return count >= (16 if b & 1 == 0 else 65536)
}

// Caller passes `b` in `0xc7..=0xc9` (fixext `0xd4..=0xd8` never enters here).
@(private)
compact_ext_ok :: #force_inline proc "contextless" (b: u8, n: u64) -> bool {
	if n == 1 || n == 2 || n == 4 || n == 8 || n == 16 {
		return false
	}
	return b == 0xc7 || n >= (0x100 if b == 0xc8 else 0x1_0000)
}

@(private)
timestamp_preferred :: #force_inline proc "contextless" (payload_len: u64, sec: i64, nsec: u32) -> bool {
	want := u64(4) if (nsec == 0 && sec >= 0 && sec <= 0xFFFF_FFFF) else (u64(8) if (sec >= 0 && sec <= 0x3_FFFF_FFFF) else u64(12))
	return payload_len == want
}
