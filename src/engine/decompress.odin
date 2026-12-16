package engine

import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:compress/lz4"
import "core:compress/xz"
import "core:io"
import "stury:lib/base/bzip2"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Transparent multi-codec decompression over byte buffers:
// Multi-member Gzip (RFC 1952), Zlib (RFC 1950), LZ4 Frame, Zstandard (RFC 8878 + dictionaries),
// Bzip2, and XZ / LZMA2, all guarded by uniform output, window, and expansion-ratio limits.

// Default decompressed output ceiling when callers do not set `Budget.memory` or `Budget.expansion` (256 MiB).
DEFAULT_MAX_DECOMPRESS_BYTES :: u64(256 * 1024 * 1024)

// Default expansion ratio ceiling above a 64 KiB floor when `Decompress_Options.max_ratio` is 0
// and `no_ratio_cap` is false. Stops decompression bombs early before hitting `DEFAULT_MAX_DECOMPRESS_BYTES`.
DEFAULT_MAX_DECOMPRESS_RATIO :: u64(100)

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
	max_output:   u64,        // maximum decompressed bytes allowed (0 = `DEFAULT_MAX_DECOMPRESS_BYTES`)
	max_window:   u64,        // maximum codec history window size (0 = codec default, 128 MiB)
	max_ratio:    u64,        // expansion ratio ceiling above a 64 KiB floor (0 = `DEFAULT_MAX_DECOMPRESS_RATIO` unless `no_ratio_cap`)
	no_ratio_cap: bool,       // disable default expansion ratio ceiling when `max_ratio == 0`
	force:        bool,       // bypass `.Magic_Decomp_Collide` check (e.g. explicit filename suffix)
	zstd_dict:    ^Zstd_Dict, // optional Zstandard dictionary for `.Zstd` frames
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

// Builds `Decompress_Options` from `budget`: bounds output by `decompress_limit(budget)` and
// disables the default expansion-ratio cap whenever `budget.expansion > 0` (explicit expansion limit).
decompress_opts_for_budget :: proc "contextless" (budget: tape.Budget, zstd_dict: ^Zstd_Dict = nil) -> Decompress_Options {
	return {
		max_output   = decompress_limit(budget),
		no_ratio_cap = budget.expansion > 0,
		zstd_dict    = zstd_dict,
	}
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
effective_ratio_cap :: proc "contextless" (opts: Decompress_Options) -> u64 {
	if opts.max_ratio > 0 {
		return opts.max_ratio
	}
	if opts.no_ratio_cap {
		return 0
	}
	return DEFAULT_MAX_DECOMPRESS_RATIO
}

@(private = "file")
effective_output_cap :: proc "contextless" (src_len: int, opts: Decompress_Options) -> (eff: u64, ratio_limited: bool) {
	eff = opts.max_output if opts.max_output > 0 else DEFAULT_MAX_DECOMPRESS_BYTES
	ratio := effective_ratio_cap(opts)
	if ratio > 0 {
		RATIO_FLOOR :: u64(64 * 1024)
		ratio_cap: u64
		if u64(src_len) > max(u64) / ratio {
			ratio_cap = max(u64)
		} else {
			ratio_cap = max(u64(src_len) * ratio, RATIO_FLOOR)
		}
		if ratio_cap < eff {
			eff = ratio_cap
			ratio_limited = true
		}
	}
	return eff, ratio_limited
}

@(private = "file")
map_stdlib_compress_error :: proc "contextless" (derr: compress.Error, comp: Compression_Kind) -> (err: Decompress_Error, detail: string) {
	switch e in derr {
	case compress.General_Error:
		#partial switch e {
		case .Output_Too_Short:
			return .Limit_Exceeded, ""
		case .Memory_Limit_Exceeded:
			return .Limit_Exceeded, "decompression working memory exceeds limit"
		case .Checksum_Failed:
			return .Invalid, "checksum mismatch"
		case .Stream_Too_Short, .File_Too_Short:
			return .Invalid, "truncated compressed stream"
		case .Size_Mismatch:
			return .Invalid, "decompressed size mismatch"
		case .Unknown_Compression_Method:
			return .Invalid, "unknown compression method"
		case .Allocation_Failed:
			return .Out_Of_Memory, "out of memory"
		}
		return .Invalid, "corrupt compressed stream"
	case compress.GZIP_Error:
		#partial switch e {
		case .Payload_CRC_Invalid:     return .Invalid, "gzip CRC mismatch"
		case .Header_CRC_Invalid:      return .Invalid, "gzip header CRC mismatch"
		case .Payload_Length_Invalid:  return .Invalid, "gzip payload length mismatch"
		case .Invalid_GZIP_Signature:  return .Invalid, "invalid gzip header"
		}
		return .Invalid, "corrupt gzip header"
	case compress.ZLIB_Error:
		#partial switch e {
		case .Unsupported_Window_Size: return .Invalid, "unsupported zlib window size"
		case .FDICT_Unsupported:       return .Unsupported, "unsupported zlib preset dictionary"
		case .Code_Buffer_Malformed:   return .Invalid, "corrupt zlib stream"
		}
		return .Invalid, "corrupt zlib stream"
	case compress.Deflate_Error:
		#partial switch e {
		case .Bad_Distance:            return .Invalid, "corrupt deflate stream (invalid back-reference distance)"
		case .Len_Nlen_Mismatch:       return .Invalid, "corrupt deflate stream (block length mismatch)"
		}
		return .Invalid, "corrupt deflate stream"
	case compress.LZ4_Error:
		#partial switch e {
		case .Header_Checksum_Failed:  return .Invalid, "lz4 header checksum mismatch"
		case .Block_Checksum_Failed:   return .Invalid, "lz4 block checksum mismatch"
		case .Content_Checksum_Failed: return .Invalid, "lz4 content checksum mismatch"
		case .Dictionary_Required:     return .Invalid, "lz4 frame requires dictionary"
		case .Invalid_Magic:           return .Invalid, "invalid lz4 header"
		}
		return .Invalid, "corrupt lz4 stream"
	case compress.XZ_Error:
		#partial switch e {
		case .Unsupported_Filter:      return .Unsupported, "unsupported xz filter"
		case .Header_Checksum_Failed:  return .Invalid, "xz header checksum mismatch"
		case .Block_Checksum_Failed:   return .Invalid, "xz block checksum mismatch"
		case .Invalid_Magic:           return .Invalid, "invalid xz header"
		case .Footer_Mismatch:         return .Invalid, "xz footer mismatch"
		case .Index_Mismatch:          return .Invalid, "xz index mismatch"
		case .Data_After_End:          return .Invalid, "trailing data after xz stream"
		}
		return .Invalid, "corrupt xz stream"
	case compress.LZMA_Error:
		return .Invalid, "corrupt lzma stream"
	case runtime.Allocator_Error:
		return .Out_Of_Memory, "out of memory"
	case compress.BZip2_Error, compress.PKZIP_Legacy_Error, compress.PPMd_Error, compress.BCJ2_Error, compress.LZIP_Error, io.Error:
	}
	return .Invalid, "corrupt gzip stream" if comp == .Gzip else ("corrupt zlib stream" if comp == .Zlib else "corrupt compressed stream")
}

// Decompresses `src` (of detected `comp` kind) and appends the result to `dst`.
// Supports `.Gzip` (single and multi-member), `.Zlib`, `.Lz4`, `.Zstd`, `.Bzip2`, and `.Xz`.
// On error, `dst` is restored to its initial length and optional `detail` receives a human-readable codec reason.
// Returns `.Unsupported` for other compression kinds (such as `.Brotli`, `.Lzma`, `.Lzip`).
@(require_results)
decompress_into :: proc(
	dst: ^[dynamic]u8,
	comp: Compression_Kind,
	src: []u8,
	opts := Decompress_Options{},
	allocator := context.allocator,
	detail: ^string = nil,
) -> (err: Decompress_Error) {
	set_detail :: proc "contextless" (d: ^string, msg: string) {
		if d != nil { d^ = msg }
	}
	if detail != nil { detail^ = "" }
	if dst.allocator.procedure == nil {
		dst.allocator = allocator
	}
	init_len := len(dst^)
	defer if err != .None {
		resize(dst, init_len)
	}
	eff_max, ratio_limited := effective_output_cap(len(src), opts)
	eff_ratio := effective_ratio_cap(opts)
	#partial switch comp {
	case .None:
		return .None

	case .Gzip, .Zlib, .Lz4, .Xz:
		lim := int(min(eff_max, u64(max(int))))
		default_mem := 128 * 1024 * 1024 if comp == .Xz else 0
		copts := compress.Options {
			max_output_size = lim,
			max_memory      = int(min(opts.max_window, u64(max(int)))) if opts.max_window > 0 else default_mem,
		}
		inp := src
		// `core:compress` replaces `output`; decode directly into `dst` when empty to avoid double-buffering.
		scratch: [dynamic]u8
		defer delete(scratch)
		out_buf := dst
		if init_len > 0 {
			scratch.allocator = allocator
			out_buf = &scratch
		}
		derr: compress.Error
		if comp == .Xz {
			derr = xz.decompress_from_bytes(out_buf, inp, {}, -1, copts, allocator)
		} else {
			zctx := compress.init_context_from_slice(&inp, output = out_buf)
			#partial switch comp {
			case .Gzip:
				derr = deflate.decompress_gzip_from_context(&zctx, options = copts, allocator = allocator)
			case .Zlib:
				derr = deflate.decompress_zlib_from_context(&zctx, options = copts, allocator = allocator)
			case .Lz4:
				derr = lz4.decompress_frame_from_context(&zctx, options = copts, allocator = allocator)
			}
			if derr == nil {
				if _, berr := compress.peek_data(&zctx, u8); berr == nil {
					set_detail(detail, "trailing data after compressed stream")
					return .Invalid
				}
			}
		}
		if derr != nil {
			mapped, msg := map_stdlib_compress_error(derr, comp)
			if mapped == .Limit_Exceeded && msg == "" && ratio_limited {
				msg = "compressed input exceeds default expansion ratio limit"
			}
			set_detail(detail, msg)
			return mapped
		}
		if init_len > 0 && len(scratch) > 0 {
			if _, aerr := append(dst, ..scratch[:]); aerr != nil {
				set_detail(detail, "out of memory")
				return .Out_Of_Memory
			}
		}
		return .None

	case .Zstd:
		zopts := zstd.Options {
			max_output_size = eff_max,
			max_window_size = opts.max_window if opts.max_window > 0 else zstd.DEFAULT_MAX_WINDOW_SIZE,
			max_ratio       = eff_ratio,
			dict            = opts.zstd_dict,
		}
		zerr := zstd.decompress_into(dst, src, zopts, allocator)
		#partial switch zerr {
		case .None:
			return .None
		case .Output_Limit_Exceeded:
			if ratio_limited {
				set_detail(detail, "compressed input exceeds default expansion ratio limit")
			}
			return .Limit_Exceeded
		case .Window_Too_Large:
			set_detail(detail, "zstd frame window exceeds limit")
			return .Limit_Exceeded
		case .Out_Of_Memory:
			set_detail(detail, "out of memory")
			return .Out_Of_Memory
		case .Checksum_Mismatch:
			set_detail(detail, "zstd checksum mismatch")
			return .Invalid
		case .Content_Size_Mismatch:
			set_detail(detail, "zstd content size mismatch")
			return .Invalid
		case .Truncated_Input:
			set_detail(detail, "truncated zstd stream")
			return .Invalid
		case .Dictionary_Mismatch:
			set_detail(detail, "zstd dictionary mismatch")
			return .Invalid
		case .Unsupported_Dictionary, .Malformed_Dictionary:
			set_detail(detail, "unsupported or malformed zstd dictionary")
			return .Invalid
		case .Bad_Magic:
			set_detail(detail, "invalid zstd header")
			return .Invalid
		}
		set_detail(detail, "corrupt zstd stream")
		return .Invalid

	case .Bzip2:
		bopts := bzip2.Options {
			max_output_size = eff_max,
			max_ratio       = eff_ratio,
		}
		berr := bzip2.decompress_into(dst, src, bopts, allocator)
		#partial switch berr {
		case .None:
			return .None
		case .Output_Limit_Exceeded:
			if ratio_limited {
				set_detail(detail, "compressed input exceeds default expansion ratio limit")
			}
			return .Limit_Exceeded
		case .Out_Of_Memory:
			set_detail(detail, "out of memory")
			return .Out_Of_Memory
		case .Unsupported_Feature:
			set_detail(detail, "unsupported bzip2 feature")
			return .Unsupported
		case .Checksum_Mismatch:
			set_detail(detail, "bzip2 CRC mismatch")
			return .Invalid
		case .Truncated_Input:
			set_detail(detail, "truncated bzip2 stream")
			return .Invalid
		case .Bad_Magic:
			set_detail(detail, "invalid bzip2 header")
			return .Invalid
		}
		set_detail(detail, "corrupt bzip2 stream")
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
