package engine

import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:compress/lz4"
import "stury:lib/base/bzip2"
import "stury:lib/base/xz"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Transparent multi-codec decompression over byte buffers:
// Multi-member Gzip (RFC 1952), Zlib (RFC 1950), LZ4 Frame, Zstandard (RFC 8878 + dictionaries),
// Bzip2, and XZ / LZMA2, all guarded by uniform output, window, and expansion-ratio limits.

// Default decompressed output ceiling when callers do not set `Budget.memory` or `Budget.expansion` (256 MiB).
DEFAULT_MAX_DECOMPRESS_BYTES :: u64(256 * 1024 * 1024)

// Re-exported immutable Zstandard dictionary handle and lifecycle procs.
Zstd_Dict         :: zstd.Dictionary
zstd_dict_parse   :: zstd.dict_parse
zstd_dict_destroy :: zstd.dict_destroy

Decompress_Error :: enum u8 {
	None,
	Unsupported,
	Limit_Exceeded,
	Out_Of_Memory,
	Invalid,
}

Decompress_Options :: struct {
	max_output: u64,        // maximum decompressed bytes allowed (0 = `DEFAULT_MAX_DECOMPRESS_BYTES`)
	max_window: u64,        // maximum codec history window size (0 = codec default, 128 MiB)
	max_ratio:  u64,        // optional expansion ratio ceiling above a 64 KiB floor (0 = disabled)
	force:      bool,       // bypass `.Magic_Decomp_Collide` check (e.g. explicit filename suffix)
	zstd_dict:  ^Zstd_Dict, // optional Zstandard dictionary for `.Zstd` frames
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

@(private = "file")
effective_output_cap :: proc "contextless" (src_len: int, opts: Decompress_Options) -> u64 {
	eff := opts.max_output if opts.max_output > 0 else DEFAULT_MAX_DECOMPRESS_BYTES
	if opts.max_ratio > 0 {
		RATIO_FLOOR :: u64(64 * 1024)
		ratio_cap: u64
		if u64(src_len) > max(u64) / opts.max_ratio {
			ratio_cap = max(u64)
		} else {
			ratio_cap = max(u64(src_len) * opts.max_ratio, RATIO_FLOOR)
		}
		if ratio_cap < eff {
			eff = ratio_cap
		}
	}
	return eff
}

@(private = "file")
map_stdlib_compress_error :: proc "contextless" (derr: compress.Error) -> Decompress_Error {
	if ge, is_ge := derr.(compress.General_Error); is_ge && (ge == .Output_Too_Short || ge == .Memory_Limit_Exceeded) {
		return .Limit_Exceeded
	}
	if _, is_ae := derr.(runtime.Allocator_Error); is_ae {
		return .Out_Of_Memory
	}
	return .Invalid
}

// Decompresses `src` (of detected `comp` kind) and appends the result to `dst`.
// Supports `.Gzip` (single and multi-member), `.Zlib`, `.Lz4`, `.Zstd`, `.Bzip2`, and `.Xz`.
// On error, `dst` is restored to its initial length.
// Returns `.Unsupported` for other compression kinds (such as `.Brotli`, `.Lzma`, `.Lzip`).
@(require_results)
decompress_into :: proc(
	dst: ^[dynamic]u8,
	comp: Compression_Kind,
	src: []u8,
	opts := Decompress_Options{},
	allocator := context.allocator,
) -> (err: Decompress_Error) {
	if dst.allocator.procedure == nil {
		dst.allocator = allocator
	}
	init_len := len(dst^)
	defer if err != .None {
		resize(dst, init_len)
	}
	eff_max := effective_output_cap(len(src), opts)
	#partial switch comp {
	case .None:
		return .None

	case .Gzip, .Zlib, .Lz4:
		lim := int(min(eff_max, u64(max(int))))
		copts := compress.Options {
			max_output_size = lim,
			max_memory      = int(min(opts.max_window, u64(max(int)))) if opts.max_window > 0 else 0,
		}
		inp := src
		// `core:compress` replaces `zctx.output`; decode directly into `dst` when empty to avoid double-buffering.
		scratch: [dynamic]u8
		defer delete(scratch)
		out_buf := dst
		if init_len > 0 {
			scratch.allocator = allocator
			out_buf = &scratch
		}
		zctx := compress.init_context_from_slice(&inp, output = out_buf)
		derr: compress.Error
		#partial switch comp {
		case .Gzip:
			derr = deflate.decompress_gzip_from_context(&zctx, options = copts, allocator = allocator)
		case .Zlib:
			derr = deflate.decompress_zlib_from_context(&zctx, options = copts, allocator = allocator)
		case .Lz4:
			derr = lz4.decompress_frame_from_context(&zctx, options = copts, allocator = allocator)
		}
		if derr != nil {
			return map_stdlib_compress_error(derr)
		}
		if _, berr := compress.peek_data(&zctx, u8); berr == nil {
			return .Invalid
		}
		if init_len > 0 && len(scratch) > 0 {
			if _, aerr := append(dst, ..scratch[:]); aerr != nil {
				return .Out_Of_Memory
			}
		}
		return .None

	case .Zstd:
		zopts := zstd.Options {
			max_output_size = eff_max,
			max_window_size = opts.max_window if opts.max_window > 0 else zstd.DEFAULT_MAX_WINDOW_SIZE,
			max_ratio       = opts.max_ratio,
			dict            = opts.zstd_dict,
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

	case .Bzip2:
		bopts := bzip2.Options {
			max_output_size = eff_max,
			max_ratio       = opts.max_ratio,
		}
		berr := bzip2.decompress_into(dst, src, bopts, allocator)
		if berr == .None {
			return .None
		}
		if berr == .Output_Limit_Exceeded {
			return .Limit_Exceeded
		}
		if berr == .Out_Of_Memory {
			return .Out_Of_Memory
		}
		if berr == .Unsupported_Feature {
			return .Unsupported
		}
		return .Invalid

	case .Xz:
		xopts := xz.Options {
			max_output_size = eff_max,
			max_window_size = opts.max_window if opts.max_window > 0 else xz.DEFAULT_MAX_WINDOW_SIZE,
			max_ratio       = opts.max_ratio,
		}
		xerr := xz.decompress_into(dst, src, xopts, allocator)
		if xerr == .None {
			return .None
		}
		if xerr == .Output_Limit_Exceeded || xerr == .Window_Too_Large {
			return .Limit_Exceeded
		}
		if xerr == .Out_Of_Memory {
			return .Out_Of_Memory
		}
		if xerr == .Unsupported_Check || xerr == .Unsupported_Filter {
			return .Unsupported
		}
		return .Invalid
	}
	return .Unsupported
}

// Inspects `src` for supported compression framing and transparently decompresses it when present.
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
	comp = detect_compression(src, allow_weak = opts.force)
	if comp == .None {
		return src, .None, false, .None
	}
	#partial switch comp {
	case .Gzip, .Zstd, .Zlib, .Lz4, .Bzip2, .Xz:
	case:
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
