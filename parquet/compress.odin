package parquet

import "base:intrinsics"
import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:compress/lz4"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Pure-Odin Parquet page decompression (UNCOMPRESSED, SNAPPY, GZIP, LZ4_RAW, ZSTD)
// and compression (UNCOMPRESSED, GZIP, LZ4_RAW).
// Zero `core:os`, zero `context.temp_allocator`, freestanding WASM-clean.

// Default per-page decompressed cap when `Budget.memory == 0` (256 MiB against malformed length bombs).
@(private = "file")
DEFAULT_MAX_DECOMP_BYTES :: u64(256 * 1024 * 1024)

@(private, require_results)
effective_decomp_limit :: #force_inline proc "contextless" (budget: tape.Budget) -> u64 {
	if budget.memory > 0 {
		return budget.memory
	}
	return DEFAULT_MAX_DECOMP_BYTES
}

// Decompresses a Parquet page payload into `out` (reusing its capacity), validating exact uncompressed length
// and enforcing `max_decomp` against decompression bombs.
@(private, require_results)
decompress_page :: proc(
	out: ^[dynamic]u8,
	codec: Compression_Codec,
	src: []u8,
	uncomp_size: int,
	max_decomp: u64,
	at: u64,
	allocator: runtime.Allocator,
	zdec: ^zstd.Decoder = nil,
) -> (data: []u8, err: tape.Error) {
	if uncomp_size < 0 {
		return nil, fault_at(at, .Bad_Page)
	}
	if u64(uncomp_size) > max_decomp {
		return nil, tape.Exceeded{at = at, kind = .Memory}
	}
	#partial switch codec {
	case .Uncompressed:
		if len(src) != uncomp_size {
			return nil, fault_at(at, .Bad_Compression)
		}
		return src, nil
	case .Gzip:
		clear(out)
		copts := compress.Options{
			max_output_size = uncomp_size if uncomp_size > 0 else 1,
			max_memory      = int(min(max_decomp, u64(max(int)))),
		}
		if derr := deflate.decompress_gzip_from_bytes(out, src, options = copts, allocator = allocator); derr != nil {
			if ge, is_ge := derr.(compress.General_Error); is_ge && (ge == .Output_Too_Short || ge == .Memory_Limit_Exceeded) {
				return nil, tape.Exceeded{at = at, kind = .Memory}
			}
			if _, is_oom := derr.(runtime.Allocator_Error); is_oom {
				return nil, runtime.Allocator_Error.Out_Of_Memory
			}
			return nil, fault_at(at, .Bad_Compression)
		}
		if len(out^) != uncomp_size {
			return nil, fault_at(at, .Bad_Compression)
		}
		return out[:], nil
	case .Lz4_Raw:
		clear(out)
		if uncomp_size == 0 {
			if len(src) != 0 {
				return nil, fault_at(at, .Bad_Compression)
			}
			return nil, nil
		}
		if derr := lz4.decompress_block(out, src, uncomp_size, allocator = allocator); derr != nil {
			if _, is_oom := derr.(runtime.Allocator_Error); is_oom {
				return nil, runtime.Allocator_Error.Out_Of_Memory
			}
			return nil, fault_at(at, .Bad_Compression)
		}
		if len(out^) != uncomp_size {
			return nil, fault_at(at, .Bad_Compression)
		}
		return out[:], nil
	case .Snappy:
		clear(out)
		if serr := snappy_decompress(out, src, uncomp_size, max_decomp, at); serr != nil {
			return nil, serr
		}
		return out[:], nil
	case .Zstd:
		zopts := zstd.Options{max_window_size = min(max_decomp, zstd.DEFAULT_MAX_WINDOW_SIZE)}
		zerr: zstd.Error
		if zdec != nil {
			if zdec.st == nil {
				d, derr := zstd.decoder_init(allocator)
				if derr != .None {
					return nil, runtime.Allocator_Error.Out_Of_Memory
				}
				zdec^ = d
			}
			zerr = zstd.decoder_decompress_exact(zdec, src, uncomp_size, out, zopts)
		} else {
			zerr = zstd.decompress_exact(src, uncomp_size, out, allocator, zopts)
		}
		if zerr != .None {
			if zerr == .Output_Limit_Exceeded || zerr == .Window_Too_Large {
				return nil, tape.Exceeded{at = at, kind = .Memory}
			}
			if zerr == .Out_Of_Memory {
				return nil, runtime.Allocator_Error.Out_Of_Memory
			}
			return nil, fault_at(at, .Bad_Compression)
		}
		return out[:], nil
	case:
		return nil, fault_at(at, .Unsupported_Compression)
	}
}

// Compresses a Parquet page payload into `out`.
@(private, require_results)
compress_page :: proc(
	out: ^[dynamic]u8,
	codec: Compression_Codec,
	src: []u8,
	allocator: runtime.Allocator,
) -> (data: []u8, err: runtime.Allocator_Error) {
	#partial switch codec {
	case .Uncompressed:
		return src, nil
	case .Gzip:
		clear(out)
		if cerr := deflate.compress_gzip(out, src, allocator = allocator); cerr != nil {
			return nil, .Out_Of_Memory
		}
		return out[:], nil
	case .Lz4_Raw:
		clear(out)
		if len(src) == 0 {
			return nil, nil
		}
		if cerr := lz4.compress_block(out, src, allocator = allocator); cerr != nil {
			return nil, .Out_Of_Memory
		}
		return out[:], nil
	}
	return src, nil
}

// Pure-Odin Snappy raw block decompressor with strict output cap and overflow-safe bounds checks.
@(private = "file", require_results)
snappy_decompress :: proc(out: ^[dynamic]u8, src: []u8, expected_len: int, max_decomp: u64, at: u64) -> tape.Error {
	pos := 0
	u_len := u64(0)
	shift := uint(0)
	for {
		if pos >= len(src) || shift >= 64 || (shift == 63 && src[pos] > 1) {
			return fault_at(at, .Bad_Compression)
		}
		b := src[pos]
		pos += 1
		u_len |= u64(b & 0x7F) << shift
		if b & 0x80 == 0 {
			break
		}
		shift += 7
	}
	if u_len > max_decomp {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	if expected_len >= 0 && u_len != u64(expected_len) {
		return fault_at(at, .Bad_Compression)
	}
	if u_len > u64(max(int)) {
		return fault_at(at, .Bad_Compression)
	}
	if u_len > 0 {
		if rerr := non_zero_reserve(out, int(u_len)); rerr != nil {
			return rerr
		}
	}

	for pos < len(src) {
		tag := src[pos]
		pos += 1
		switch tag & 3 {
		case 0:
			// Literal
			lit_len := u64(tag >> 2)
			if lit_len < 60 {
				lit_len += 1
			} else {
				nbytes := int(lit_len - 59)
				if pos + nbytes > len(src) {
					return fault_at(at, .Bad_Compression)
				}
				v := u64(0)
				for k in 0 ..< nbytes {
					v |= u64(src[pos + k]) << uint(8 * k)
				}
				pos += nbytes
				lit_len = v + 1
			}
			if lit_len > u64(len(src) - pos) || lit_len > u_len - u64(len(out^)) {
				return fault_at(at, .Bad_Compression)
			}
			if _, aerr := append(out, ..src[pos:][:int(lit_len)]); aerr != nil {
				return aerr
			}
			pos += int(lit_len)
		case 1:
			// Copy with 1-byte offset
			if pos >= len(src) {
				return fault_at(at, .Bad_Compression)
			}
			length := int((tag >> 2) & 7) + 4
			offset := (int(tag & 0xE0) << 3) | int(src[pos])
			pos += 1
			snappy_copy(out, offset, length, u_len, at) or_return
		case 2:
			// Copy with 2-byte offset
			if pos + 2 > len(src) {
				return fault_at(at, .Bad_Compression)
			}
			length := int(tag >> 2) + 1
			offset := int(u16(intrinsics.unaligned_load((^u16le)(raw_data(src)[pos:]))))
			pos += 2
			snappy_copy(out, offset, length, u_len, at) or_return
		case 3:
			// Copy with 4-byte offset
			if pos + 4 > len(src) {
				return fault_at(at, .Bad_Compression)
			}
			length := int(tag >> 2) + 1
			off32 := u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:])))
			pos += 4
			if u64(off32) > u64(len(out^)) {
				return fault_at(at, .Bad_Compression)
			}
			snappy_copy(out, int(off32), length, u_len, at) or_return
		}
	}
	if u64(len(out^)) != u_len {
		return fault_at(at, .Bad_Compression)
	}
	return nil
}

@(private = "file", require_results)
snappy_copy :: #force_inline proc(out: ^[dynamic]u8, offset, length: int, u_len: u64, at: u64) -> tape.Error {
	cur := len(out^)
	if offset <= 0 || offset > cur || u64(length) > u_len - u64(cur) {
		return fault_at(at, .Bad_Compression)
	}
	if offset >= length {
		start := cur - offset
		if rerr := non_zero_resize(out, cur + length); rerr != nil {
			return rerr
		}
		copy(out[cur:][:length], out[start:][:length])
		return nil
	}
	if rerr := non_zero_resize(out, cur + length); rerr != nil {
		return rerr
	}
	#no_bounds_check for i in 0 ..< length {
		out[cur + i] = out[cur - offset + i]
	}
	return nil
}
