package engine

import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Transparent gzip (RFC 1952) and Zstandard (RFC 8878) decompression over byte buffers.

// Default decompressed output ceiling when callers do not set `Budget.memory` or `Budget.expansion` (256 MiB).
DEFAULT_MAX_DECOMPRESS_BYTES :: u64(256 * 1024 * 1024)

Decompress_Error :: enum u8 {
	None,
	Unsupported,
	Limit_Exceeded,
	Out_Of_Memory,
	Invalid,
}

Decompress_Options :: struct {
	max_output: u64,  // maximum decompressed bytes allowed (0 = `DEFAULT_MAX_DECOMPRESS_BYTES`)
	max_ratio:  u64,  // optional zstd expansion ratio ceiling above 64 KiB (0 = disabled)
	force:      bool, // bypass `.Magic_Decomp_Collide` check (e.g. explicit filename suffix)
}

// Effective transparent decompression cap from `budget`: the smallest positive limit among
// `budget.memory` and `budget.expansion`, or `DEFAULT_MAX_DECOMPRESS_BYTES` if neither is set.
decompress_limit :: proc "contextless" (budget: tape.Budget) -> u64 {
	lim := budget.memory
	if budget.expansion > 0 && (lim == 0 || budget.expansion < lim) {
		lim = budget.expansion
	}
	return lim if lim > 0 else DEFAULT_MAX_DECOMPRESS_BYTES
}

compression_name :: proc "contextless" (k: Compression_Kind) -> string {
	switch k {
	case .None:   return "none"
	case .Gzip:   return "gzip"
	case .Zstd:   return "zstd"
	case .Zlib:   return "zlib"
	case .Bzip2:  return "bzip2"
	case .Xz:     return "xz"
	case .Lz4:    return "lz4"
	case .Brotli: return "brotli"
	case .Lzma:   return "lzma"
	case .Lzip:   return "lzip"
	}
	return "unknown"
}

// Decompresses `src` (of detected `comp` kind) into `dst`.
// Supports `.Gzip` and `.Zstd`; returns `.Unsupported` for other compression kinds.
@(require_results)
decompress_into :: proc(
	dst: ^[dynamic]u8,
	comp: Compression_Kind,
	src: []u8,
	opts := Decompress_Options{},
	allocator := context.allocator,
) -> Decompress_Error {
	eff_max := opts.max_output if opts.max_output > 0 else DEFAULT_MAX_DECOMPRESS_BYTES
	#partial switch comp {
	case .None:
		return .None
	case .Gzip:
		lim := int(min(eff_max, u64(max(int))))
		copts := compress.Options{
			max_output_size = lim,
			max_memory      = lim,
		}
		inp := src
		zctx := compress.init_context_from_slice(&inp, output = dst)
		derr := deflate.decompress_gzip_from_context(&zctx, options = copts, allocator = allocator)
		if derr == nil {
			if _, berr := compress.peek_data(&zctx, u8); berr == nil {
				clear(dst)
				return .Invalid
			}
			return .None
		}
		if ge, is_ge := derr.(compress.General_Error); is_ge && (ge == .Output_Too_Short || ge == .Memory_Limit_Exceeded) {
			return .Limit_Exceeded
		}
		if _, is_ae := derr.(runtime.Allocator_Error); is_ae {
			return .Out_Of_Memory
		}
		return .Invalid
	case .Zstd:
		zopts := zstd.Options {
			max_output_size = eff_max,
			max_window_size = zstd.DEFAULT_MAX_WINDOW_SIZE,
			max_ratio       = opts.max_ratio,
		}
		zerr := zstd.decompress_into(dst, src, zopts, allocator)
		if zerr == .None {
			return .None
		}
		if zerr == .Output_Limit_Exceeded || zerr == .Window_Too_Large {
			return .Limit_Exceeded
		}
		if zerr == .Out_Of_Memory {
			return .Out_Of_Memory
		}
		return .Invalid
	}
	return .Unsupported
}

// Inspects `src` for gzip/zstd framing and transparently decompresses it when present.
// Formats with `.Magic_Decomp_Collide` (CBOR, MessagePack) skip magic-byte sniffing unless `opts.force` is true.
// When `owned` is true, caller frees `out` with `delete(out, allocator)`.
@(require_results)
maybe_decompress :: proc(
	src: []u8,
	spec: Spec = nil,
	opts := Decompress_Options{},
	allocator := context.allocator,
) -> (
	out: []u8,
	comp: Compression_Kind,
	owned: bool,
	err: Decompress_Error,
) {
	if len(src) == 0 {
		return src, .None, false, .None
	}
	if !opts.force && spec != nil {
		if e, ok := entry_of_spec(spec); ok && .Magic_Decomp_Collide in e.caps {
			return src, .None, false, .None
		}
	}
	comp = detect_compression(src)
	if comp == .None {
		return src, .None, false, .None
	}
	if comp != .Gzip && comp != .Zstd {
		return nil, comp, false, .Unsupported
	}
	buf := make([dynamic]u8, allocator)
	derr := decompress_into(&buf, comp, src, opts, allocator)
	if derr != .None {
		delete(buf)
		return nil, comp, false, derr
	}
	shrink(&buf)
	return buf[:], comp, true, .None
}
