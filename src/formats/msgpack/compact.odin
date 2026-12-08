package msgpack

import "base:intrinsics"

// Shortest-encoding (`.Compact`) validation rules for MessagePack items and Timestamps.

@(private)
compact_uint_ok :: #force_inline proc "contextless" (b: u8, arg: u64) -> bool {
	switch b {
	case 0xcc:
		return arg >= 0x80
	case 0xcd:
		return arg >= 0x100
	case 0xce:
		return arg >= 0x1_0000
	case 0xcf:
		return arg >= 0x1_0000_0000
	}
	return true
}

// Non-negative values must use positive fixint or uint*; negative values use negative fixint (-32..-1) or narrowest int*.
@(private)
compact_int_ok :: #force_inline proc "contextless" (b: u8, v: i64) -> bool {
	switch b {
	case 0xd0:
		return v < -32
	case 0xd1:
		return v < -128
	case 0xd2:
		return v < -32768
	case 0xd3:
		return v < -2_147_483_648
	}
	return true
}

@(private)
compact_str_ok :: #force_inline proc "contextless" (b: u8, n: u64) -> bool {
	switch b {
	case 0xd9:
		return n >= 32
	case 0xda:
		return n >= 256
	case 0xdb:
		return n >= 65536
	}
	return true
}

@(private)
compact_bin_ok :: #force_inline proc "contextless" (b: u8, n: u64) -> bool {
	switch b {
	case 0xc5:
		return n >= 256
	case 0xc6:
		return n >= 65536
	}
	return true
}

@(private)
compact_container_ok :: #force_inline proc "contextless" (b: u8, count: u64) -> bool {
	switch b {
	case 0xdc, 0xde:
		return count >= 16
	case 0xdd, 0xdf:
		return count >= 65536
	}
	return true
}

@(private)
compact_ext_ok :: #force_inline proc "contextless" (b: u8, n: u64) -> bool {
	if b >= 0xd4 && b <= 0xd8 {
		return true
	}
	if n == 1 || n == 2 || n == 4 || n == 8 || n == 16 {
		return false
	}
	switch b {
	case 0xc8:
		return n >= 256
	case 0xc9:
		return n >= 65536
	}
	return true
}

// Includes Inf, -0.0, and canonical qNaN bits.
@(private)
double_fits_single :: #force_inline proc "contextless" (bits: u64) -> bool {
	if transmute(u64)f64(f32(transmute(f64)bits)) == bits {
		return true
	}
	return intrinsics.expect((bits >> 52) & 0x7ff == 0x7ff && bits & 0x1fff_ffff == 0, false)
}

@(private)
timestamp_preferred :: #force_inline proc "contextless" (payload_len: u64, sec: i64, nsec: u32) -> bool {
	switch payload_len {
	case 4:
		return true
	case 8:
		return !(nsec == 0 && sec >= 0 && sec <= 0xFFFF_FFFF)
	case 12:
		return !(sec >= 0 && sec <= 0x3_FFFF_FFFF)
	}
	return false
}
