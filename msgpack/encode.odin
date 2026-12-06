package msgpack

import "base:intrinsics"
import "base:runtime"
import "core:encoding/endian"
import "stury:lib/base/spell"
import "stury:lib/ops/write"

// Canonical shortest-form MessagePack wire encoders shared across document writing, marshaling,
// model dumping, overlay editing, and the streaming token writer.

// Encodes `i64` in canonical shortest MessagePack encoding into `p` (at least 9 bytes) and returns bytes written.
@(private)
encode_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> int #no_bounds_check {
	if v >= 0 {
		return encode_u64(p, u64(v))
	}
	if v >= -32 {
		p[0] = u8(i8(v))
		return 1
	}
	switch {
	case v >= -128:
		p[0], p[1] = 0xd0, u8(i8(v))
		return 2
	case v >= -32768:
		p[0] = 0xd1
		endian.unchecked_put_u16be(p[1:3], u16(i16(v)))
		return 3
	case v >= -2_147_483_648:
		p[0] = 0xd2
		endian.unchecked_put_u32be(p[1:5], u32(i32(v)))
		return 5
	case:
		p[0] = 0xd3
		endian.unchecked_put_u64be(p[1:9], u64(v))
		return 9
	}
}

// Encodes `u64` in canonical shortest MessagePack encoding into `p` (at least 9 bytes) and returns bytes written.
@(private)
encode_u64 :: #force_inline proc "contextless" (p: [^]u8, v: u64) -> int #no_bounds_check {
	switch {
	case v <= 0x7f:
		p[0] = u8(v)
		return 1
	case v <= 0xff:
		p[0], p[1] = 0xcc, u8(v)
		return 2
	case v <= 0xffff:
		p[0] = 0xcd
		endian.unchecked_put_u16be(p[1:3], u16(v))
		return 3
	case v <= 0xffff_ffff:
		p[0] = 0xce
		endian.unchecked_put_u32be(p[1:5], u32(v))
		return 5
	case:
		p[0] = 0xcf
		endian.unchecked_put_u64be(p[1:9], v)
		return 9
	}
}

// Encodes IEEE binary64 bits in canonical shortest float32 (`0xca`) or float64 (`0xcb`) into `p` (at least 9 bytes).
@(private)
encode_float_bits :: #force_inline proc "contextless" (p: [^]u8, bits: u64) -> int #no_bounds_check {
	s := f32(transmute(f64)bits)
	if transmute(u64)f64(s) == bits {
		p[0] = 0xca
		endian.unchecked_put_u32be(p[1:5], transmute(u32)s)
		return 5
	}
	if intrinsics.expect((bits >> 52) & 0x7ff == 0x7ff && bits & 0x1fff_ffff == 0, false) {
		p[0] = 0xca
		sign := u32(bits >> 32) & 0x8000_0000
		sbits := sign | 0x7f80_0000 | u32((bits & 0xf_ffff_ffff_ffff) >> 29)
		endian.unchecked_put_u32be(p[1:5], sbits)
		return 5
	}
	p[0] = 0xcb
	endian.unchecked_put_u64be(p[1:9], bits)
	return 9
}

@(private)
encode_str_head :: #force_inline proc "contextless" (p: [^]u8, n: u32) -> int #no_bounds_check {
	switch {
	case n <= 31:
		p[0] = 0xa0 | u8(n)
		return 1
	case n <= 0xff:
		p[0], p[1] = 0xd9, u8(n)
		return 2
	case n <= 0xffff:
		p[0] = 0xda
		endian.unchecked_put_u16be(p[1:3], u16(n))
		return 3
	case:
		p[0] = 0xdb
		endian.unchecked_put_u32be(p[1:5], n)
		return 5
	}
}

@(private)
encode_bin_head :: #force_inline proc "contextless" (p: [^]u8, n: u32) -> int #no_bounds_check {
	switch {
	case n <= 0xff:
		p[0], p[1] = 0xc4, u8(n)
		return 2
	case n <= 0xffff:
		p[0] = 0xc5
		endian.unchecked_put_u16be(p[1:3], u16(n))
		return 3
	case:
		p[0] = 0xc6
		endian.unchecked_put_u32be(p[1:5], n)
		return 5
	}
}

@(private)
encode_container_head :: #force_inline proc "contextless" (p: [^]u8, object: bool, count: u32) -> int #no_bounds_check {
	switch {
	case count <= 15:
		p[0] = (0x80 if object else 0x90) | u8(count)
		return 1
	case count <= 0xffff:
		p[0] = 0xde if object else 0xdc
		endian.unchecked_put_u16be(p[1:3], u16(count))
		return 3
	case:
		p[0] = 0xdf if object else 0xdd
		endian.unchecked_put_u32be(p[1:5], count)
		return 5
	}
}

@(private)
encode_ext_head :: #force_inline proc "contextless" (p: [^]u8, ext_type: i8, n: u32) -> int #no_bounds_check {
	switch n {
	case 1:
		p[0], p[1] = 0xd4, u8(ext_type)
		return 2
	case 2:
		p[0], p[1] = 0xd5, u8(ext_type)
		return 2
	case 4:
		p[0], p[1] = 0xd6, u8(ext_type)
		return 2
	case 8:
		p[0], p[1] = 0xd7, u8(ext_type)
		return 2
	case 16:
		p[0], p[1] = 0xd8, u8(ext_type)
		return 2
	case:
		switch {
		case n <= 0xff:
			p[0], p[1], p[2] = 0xc7, u8(n), u8(ext_type)
			return 3
		case n <= 0xffff:
			p[0] = 0xc8
			endian.unchecked_put_u16be(p[1:3], u16(n))
			p[3] = u8(ext_type)
			return 4
		case:
			p[0] = 0xc9
			endian.unchecked_put_u32be(p[1:5], n)
			p[5] = u8(ext_type)
			return 6
		}
	}
}

@(private)
encode_timestamp :: #force_inline proc "contextless" (p: [^]u8, sec: i64, nsec: u32) -> (total, head_len: int) #no_bounds_check {
	if nsec == 0 && sec >= 0 && sec <= 0xFFFF_FFFF {
		p[0], p[1] = 0xd6, 0xff
		endian.unchecked_put_u32be(p[2:6], u32(sec))
		return 6, 2
	}
	if sec >= 0 && sec <= 0x3_FFFF_FFFF {
		p[0], p[1] = 0xd7, 0xff
		endian.unchecked_put_u64be(p[2:10], (u64(nsec) << 34) | u64(sec))
		return 10, 2
	}
	p[0], p[1], p[2] = 0xc7, 12, 0xff
	endian.unchecked_put_u32be(p[3:7], nsec)
	endian.unchecked_put_u64be(p[7:15], u64(sec))
	return 15, 3
}

@(private)
put_i64 :: #force_inline proc(out: ^write.Out, v: i64) { if p := write.room(out, 9); p != nil { out.cursor += encode_i64(p, v) } }

@(private)
put_u64 :: #force_inline proc(out: ^write.Out, v: u64) { if p := write.room(out, 9); p != nil { out.cursor += encode_u64(p, v) } }

@(private)
put_float_bits :: #force_inline proc(out: ^write.Out, bits: u64) { if p := write.room(out, 9); p != nil { out.cursor += encode_float_bits(p, bits) } }

@(private)
put_str_head :: #force_inline proc(out: ^write.Out, n: u32) { if p := write.room(out, 5); p != nil { out.cursor += encode_str_head(p, n) } }

@(private)
put_bin_head :: #force_inline proc(out: ^write.Out, n: u32) { if p := write.room(out, 5); p != nil { out.cursor += encode_bin_head(p, n) } }

@(private)
put_container_head :: #force_inline proc(out: ^write.Out, object: bool, count: u32) { if p := write.room(out, 5); p != nil { out.cursor += encode_container_head(p, object, count) } }

@(private)
put_ext_head :: #force_inline proc(out: ^write.Out, ext_type: i8, n: u32) { if p := write.room(out, 6); p != nil { out.cursor += encode_ext_head(p, ext_type, n) } }

@(private)
put_ext :: proc(out: ^write.Out, ext_type: i8, payload: []u8) {
	put_ext_head(out, ext_type, u32(len(payload)))
	write.put(out, payload)
}

@(private)
put_timestamp :: #force_inline proc(out: ^write.Out, sec: i64, nsec: u32) {
	if p := write.room(out, 15); p != nil {
		total, _ := encode_timestamp(p, sec, nsec)
		out.cursor += total
	}
}

@(private)
put_compact_number_bytes :: proc(dst: ^[dynamic]u8, n: spell.Number) -> runtime.Allocator_Error {
	buf: [9]u8 = ---
	k: int
	#partial switch n.kind {
	case .Int:   k = encode_i64(&buf[0], i64(n.bits))
	case .Uint:  k = encode_u64(&buf[0], n.bits)
	case .Float: k = encode_float_bits(&buf[0], n.bits)
	case:        return nil
	}
	_, err := append(dst, ..buf[:k])
	return err
}
