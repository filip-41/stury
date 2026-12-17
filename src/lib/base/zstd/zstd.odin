package zstd

import "base:intrinsics"
import "base:runtime"

// RFC 8878 Zstandard decoder with configurable output, window, and expansion limits.

@(private)
MAGIC :: u32(0xFD2FB528)
@(private = "file")
SKIPPABLE_MAGIC_LO :: u32(0x184D2A50)
@(private = "file")
SKIPPABLE_MAGIC_HI :: u32(0x184D2A5F)

DEFAULT_MAX_WINDOW_SIZE :: u64(128 * 1024 * 1024) // 128 MiB RFC 8878 recommended decoder cap

Error :: enum u8 {
	None,
	Truncated_Input,
	Bad_Magic,
	Malformed_Header,
	Malformed_Block,
	Malformed_Literals,
	Malformed_Huffman,
	Malformed_Fse,
	Malformed_Sequences,
	Checksum_Mismatch,
	Content_Size_Mismatch,
	Unsupported_Dictionary,
	Malformed_Dictionary,
	Dictionary_Mismatch,
	Window_Too_Large,
	Output_Limit_Exceeded,
	Out_Of_Memory,
	Io_Error,
}

Options :: struct {
	// Maximum total decompressed bytes across all frames (0 = unlimited unless `enforce_output_limit` is true).
	max_output_size:      u64,
	// Maximum permitted window size per frame (0 = `DEFAULT_MAX_WINDOW_SIZE`, 128 MiB).
	max_window_size:      u64,
	// Optional maximum expansion ratio `output / input` above a 64 KiB floor (0 = disabled).
	max_ratio:            u64,
	// Optional immutable dictionary for decoding dictionary-compressed frames.
	dict:                 ^Dictionary,
	// When true, enforces `max_output_size` even when it is 0 (rejecting any non-empty decompressed output).
	enforce_output_limit: bool,
}

// Reusable Zstandard decoder holding scratch tables and a lazily grown literal buffer across frames/pages.
// A zero-valued `Decoder` is safe to pass to `decoder_destroy`.
Decoder :: struct {
	st:        ^Frame_State,
	allocator: runtime.Allocator,
}

@(require_results)
decoder_init :: proc(allocator := context.allocator) -> (d: Decoder, err: Error) {
	st, serr := new(Frame_State, allocator)
	if serr != nil || st == nil {
		return {}, .Out_Of_Memory
	}
	st.lit_scratch.allocator = allocator
	return Decoder{st = st, allocator = allocator}, .None
}

// Frees scratch memory held by `d`. Safe to call on `nil` or a zero-valued `Decoder`.
decoder_destroy :: proc(d: ^Decoder) {
	if d != nil && d.st != nil {
		if cap(d.st.lit_scratch) > 0 {
			delete(d.st.lit_scratch)
		}
		free(d.st, d.allocator)
		d.st = nil
	}
}

// Decompresses one or more concatenated Zstandard frames from `src` into a newly allocated slice.
@(require_results)
decompress :: proc(src: []u8, opts := Options{}, allocator := context.allocator) -> (out: []u8, err: Error) {
	buf: [dynamic]u8
	buf.allocator = allocator
	err = decompress_into(&buf, src, opts, allocator)
	if err != .None {
		delete(buf)
		return nil, err
	}
	if cap(buf) > len(buf) {
		shrink(&buf)
	}
	return buf[:], .None
}

// Decompresses one or more concatenated Zstandard frames from `src`, appending into `out`.
// On error, `out` is truncated back to its initial length and all scratch memory is freed.
@(require_results)
decompress_into :: proc(out: ^[dynamic]u8, src: []u8, opts := Options{}, scratch_allocator := context.allocator) -> (err: Error) {
	d, derr := decoder_init(scratch_allocator)
	if derr != .None {
		return derr
	}
	defer decoder_destroy(&d)
	return decoder_decompress_into(&d, out, src, opts)
}

// Decompresses one or more concatenated Zstandard frames using a reusable `Decoder`.
@(require_results)
decoder_decompress_into :: proc(d: ^Decoder, out: ^[dynamic]u8, src: []u8, opts := Options{}) -> (err: Error) {
	if d == nil || d.st == nil {
		return .Out_Of_Memory
	}
	if len(src) == 0 {
		return .Truncated_Input
	}
	init_len := len(out^)
	defer if err != .None {
		(^runtime.Raw_Dynamic_Array)(out).len = init_len
	}

	has_limit := opts.enforce_output_limit || opts.max_output_size > 0
	eff_limit := opts.max_output_size
	if opts.max_ratio > 0 {
		RATIO_FLOOR :: u64(64 * 1024)
		ratio_cap: u64
		if u64(len(src)) > max(u64) / opts.max_ratio {
			ratio_cap = max(u64)
		} else {
			ratio_cap = max(u64(len(src)) * opts.max_ratio, RATIO_FLOOR)
		}
		if !has_limit || ratio_cap < eff_limit {
			eff_limit = ratio_cap
			has_limit = true
		}
	}
	max_win := opts.max_window_size if opts.max_window_size > 0 else DEFAULT_MAX_WINDOW_SIZE
	st := d.st

	max_total: u64
	if has_limit {
		if eff_limit > max(u64) - u64(init_len) {
			max_total = max(u64)
		} else {
			max_total = u64(init_len) + eff_limit
		}
	}

	pos := 0
	for pos < len(src) {
		if len(src) - pos < 4 {
			return .Truncated_Input
		}
		magic := u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:])))
		pos += 4

		// Skippable frame (RFC 8878 §3.1.2).
		if magic >= SKIPPABLE_MAGIC_LO && magic <= SKIPPABLE_MAGIC_HI {
			if len(src) - pos < 4 {
				return .Truncated_Input
			}
			skip_len := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:]))))
			pos += 4
			if skip_len > u64(len(src) - pos) {
				return .Truncated_Input
			}
			pos += int(skip_len)
			continue
		}

		if magic != MAGIC {
			return .Bad_Magic
		}

		// Parse Frame_Header (RFC 8878 §3.1.1.1).
		if pos >= len(src) {
			return .Truncated_Input
		}
		fhd := src[pos]
		pos += 1
		if (fhd & 0x08) != 0 {
			// Bit 3 (Reserved_Bit) MUST be 0 per RFC 8878 §3.1.1.1.1; Bit 4 (Unused_Bit) is ignored by decoders.
			return .Malformed_Header
		}
		fcs_flag := (fhd >> 6) & 3
		single_segment := (fhd & 0x20) != 0
		has_checksum := (fhd & 0x04) != 0
		dict_flag := fhd & 0x03

		window_size: u64
		if !single_segment {
			if pos >= len(src) {
				return .Truncated_Input
			}
			wd := src[pos]
			pos += 1
			// RFC 8878 §3.1.1.1.2: windowLog = 10 + (wd >> 3) in [10..41], max window_size = 3.75 TiB.
			exp := uint(wd >> 3)
			mant := u64(wd & 7)
			base := u64(1) << (10 + exp)
			window_size = base + (base >> 3) * mant
			if window_size > max_win {
				return .Window_Too_Large
			}
		}

		if dict_flag != 0 {
			dict_bytes := 1 << (dict_flag - 1) // 1, 2, or 4
			if len(src) - pos < dict_bytes {
				return .Truncated_Input
			}
			dict_id: u32
			switch dict_flag {
			case 1: dict_id = u32(src[pos])
			case 2: dict_id = u32(u16(intrinsics.unaligned_load((^u16le)(raw_data(src)[pos:]))))
			case 3: dict_id = u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:])))
			}
			pos += dict_bytes
			// Note: `dict_id == 0` with `opts.dict != nil` intentionally applies the caller's dictionary
			// (supporting raw content dictionaries and `--no-dictID` frames per RFC 8878).
			if dict_id != 0 {
				if opts.dict == nil {
					return .Unsupported_Dictionary
				}
				if opts.dict.dict_id != dict_id {
					return .Dictionary_Mismatch
				}
			}
		}

		has_fcs := false
		fcs := u64(0)
		switch fcs_flag {
		case 0:
			if single_segment {
				if pos >= len(src) { return .Truncated_Input }
				fcs = u64(src[pos])
				pos += 1
				has_fcs = true
			}
		case 1:
			if len(src) - pos < 2 { return .Truncated_Input }
			fcs = u64(u16(intrinsics.unaligned_load((^u16le)(raw_data(src)[pos:])))) + 256
			pos += 2
			has_fcs = true
		case 2:
			if len(src) - pos < 4 { return .Truncated_Input }
			fcs = u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:]))))
			pos += 4
			has_fcs = true
		case 3:
			if len(src) - pos < 8 { return .Truncated_Input }
			fcs = u64(intrinsics.unaligned_load((^u64le)(raw_data(src)[pos:])))
			pos += 8
			has_fcs = true
		}

		if single_segment {
			window_size = fcs
			if window_size > max_win {
				return .Window_Too_Large
			}
		}

		frame_start := len(out^)
		if has_fcs {
			if has_limit && (u64(frame_start - init_len) > eff_limit || fcs > eff_limit - u64(frame_start - init_len)) {
				return .Output_Limit_Exceeded
			}
			// Pre-reserve safely (capped at 16 MiB per single hint so a corrupt header with large fcs cannot OOM upfront).
			// Grow geometrically across concatenated frames (`frame_start > init_len`) to avoid O(F^2) realloc copies.
			hint := min(fcs, u64(16 * 1024 * 1024))
			if hint > 0 && u64(frame_start) <= u64(max(int)) - hint {
				needed := frame_start + int(hint)
				if cap(out^) < needed {
					target := needed
					if frame_start > init_len {
						target = max(needed, cap(out^) * 2 if cap(out^) <= max(int) / 2 else max(int))
						if has_limit && u64(target) > max_total {
							target = int(max_total)
						}
					}
					if rerr := non_zero_reserve(out, target); rerr != nil || cap(out^) < needed {
						return .Out_Of_Memory
					}
				}
			}
		}

		max_block_out := int(min(window_size, u64(MAX_BLOCK_SIZE)))
		frame_state_reset(st, opts.dict)

		// Decode blocks until `Last_Block == 1`.
		for {
			if len(src) - pos < 3 {
				return .Truncated_Input
			}
			bh := u32(src[pos]) | (u32(src[pos + 1]) << 8) | (u32(src[pos + 2]) << 16)
			pos += 3

			last_block := (bh & 1) != 0
			block_type := (bh >> 1) & 3
			block_size := int(bh >> 3)

			switch block_type {
			case 0: // Raw_Block
				if block_size > max_block_out {
					return .Malformed_Block
				}
				if block_size > len(src) - pos {
					return .Truncated_Input
				}
				if has_limit && (u64(block_size) > max_total || u64(len(out^)) > max_total - u64(block_size)) {
					return .Output_Limit_Exceeded
				}
				if block_size > 0 {
					old_len := len(out^)
					dst_base := raw_data(out^)
					if block_size > cap(out^) - old_len {
						ok: bool
						dst_base, _, ok = grow_out(out, old_len, block_size, has_limit, max_total)
						if !ok {
							return .Out_Of_Memory
						}
					}
					intrinsics.mem_copy_non_overlapping(dst_base[old_len:], raw_data(src)[pos:], block_size)
					(^runtime.Raw_Dynamic_Array)(out).len = old_len + block_size
					pos += block_size
				}
			case 1: // RLE_Block
				if block_size > max_block_out {
					return .Malformed_Block
				}
				if pos >= len(src) {
					return .Truncated_Input
				}
				b := src[pos]
				pos += 1
				if has_limit && (u64(block_size) > max_total || u64(len(out^)) > max_total - u64(block_size)) {
					return .Output_Limit_Exceeded
				}
				if block_size > 0 {
					old_len := len(out^)
					dst_base := raw_data(out^)
					if block_size > cap(out^) - old_len {
						ok: bool
						dst_base, _, ok = grow_out(out, old_len, block_size, has_limit, max_total)
						if !ok {
							return .Out_Of_Memory
						}
					}
					runtime.memset(dst_base[old_len:], i32(b), block_size)
					(^runtime.Raw_Dynamic_Array)(out).len = old_len + block_size
				}
			case 2: // Compressed_Block
				if block_size > max_block_out || block_size < 2 {
					return .Malformed_Block
				}
				if block_size > len(src) - pos {
					return .Truncated_Input
				}
				if berr := decode_compressed_block(st, src[pos:][:block_size], out, frame_start, window_size, max_block_out, has_limit, max_total); berr != .None {
					return berr
				}
				pos += block_size
			case 3: // Reserved
				return .Malformed_Block
			}

			if has_fcs && u64(len(out^) - frame_start) > fcs {
				return .Content_Size_Mismatch
			}
			if last_block {
				break
			}
		}

		frame_decoded := out^[frame_start:]
		if has_fcs && u64(len(frame_decoded)) != fcs {
			return .Content_Size_Mismatch
		}
		if has_checksum {
			if len(src) - pos < 4 {
				return .Truncated_Input
			}
			want := u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:])))
			pos += 4
			if xxh64_checksum32(frame_decoded) != want {
				return .Checksum_Mismatch
			}
		}
	}

	return .None
}

// Decompresses one or more concatenated Zstandard frames whose exact total uncompressed size is known up front
// (e.g. a Parquet or Arrow page).
@(require_results)
decompress_exact :: proc(src: []u8, expected_size: int, dst: ^[dynamic]u8, scratch_allocator := context.allocator, opts := Options{}) -> Error {
	d, derr := decoder_init(scratch_allocator)
	if derr != .None {
		return derr
	}
	defer decoder_destroy(&d)
	return decoder_decompress_exact(&d, src, expected_size, dst, opts)
}

// Lazily initializes `d` (when non-nil and uninitialized) and decompresses an exact-sized payload.
@(require_results)
decompress_exact_with :: proc(
	d: ^Decoder,
	src: []u8,
	expected_size: int,
	dst: ^[dynamic]u8,
	allocator := context.allocator,
	opts := Options{},
) -> Error {
	if d == nil {
		return decompress_exact(src, expected_size, dst, allocator, opts)
	}
	if d.st == nil {
		da := d.allocator if d.allocator.procedure != nil else allocator
		inited, derr := decoder_init(da)
		if derr != .None {
			return derr
		}
		d^ = inited
	}
	return decoder_decompress_exact(d, src, expected_size, dst, opts)
}

// Reuses `d` across pages when the exact total uncompressed size is known from page metadata.
@(require_results)
decoder_decompress_exact :: proc(d: ^Decoder, src: []u8, expected_size: int, dst: ^[dynamic]u8, opts := Options{}) -> Error {
	if expected_size < 0 {
		return .Output_Limit_Exceeded
	}
	if (opts.enforce_output_limit || opts.max_output_size > 0) && u64(expected_size) > opts.max_output_size {
		return .Output_Limit_Exceeded
	}
	if d == nil || d.st == nil {
		return .Out_Of_Memory
	}
	clear(dst)
	eff := opts
	eff.max_output_size = u64(expected_size)
	eff.enforce_output_limit = true
	if err := decoder_decompress_into(d, dst, src, eff); err != .None {
		return err
	}
	if len(dst^) != expected_size {
		clear(dst)
		return .Content_Size_Mismatch
	}
	return .None
}
