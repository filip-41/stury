package parquet

import "base:intrinsics"
import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:compress/lz4"
import "stury:lib/base/kernel"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parquet page decompression and compression (UNCOMPRESSED, SNAPPY, GZIP, LZ4_RAW, ZSTD).

// Decompresses a Parquet page payload into `out`, checking `uncomp_size` against `max_decomp`.
// Precondition: `out.allocator` must match `allocator` (used by Snappy helpers).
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
		src_copy := src
		ctx := compress.init_context_from_slice(&src_copy, output = out)
		copts := compress.Options{max_output_size = uncomp_size if uncomp_size > 0 else 1}
		if derr := deflate.decompress_gzip_from_context(&ctx, uncomp_size, copts, allocator); derr != nil {
			if ge, is_ge := derr.(compress.General_Error); is_ge && ge == .Memory_Limit_Exceeded {
				return nil, tape.Exceeded{at = at, kind = .Memory}
			}
			if _, is_oom := derr.(runtime.Allocator_Error); is_oom {
				return nil, runtime.Allocator_Error.Out_Of_Memory
			}
			return nil, fault_at(at, .Bad_Compression)
		}
		if len(ctx.window) != 0 || len(out^) != uncomp_size {
			return nil, fault_at(at, .Bad_Compression)
		}
		return out[:], nil
	case .Lz4_Raw:
		clear(out)
		if uncomp_size == 0 {
			if len(src) != 0 && !(len(src) == 1 && src[0] == 0) {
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
		if serr := snappy_decompress(out, src, u64(uncomp_size), max_decomp, at); serr != nil {
			return nil, serr
		}
		return out[:], nil
	case .Zstd:
		return build.zstd_decompress_exact(zdec, src, uncomp_size, out, max_decomp, at, &RULES, u8(Detail.Bad_Compression), allocator)
	case:
		return nil, fault_at(at, .Unsupported_Compression)
	}
}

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
	case .Snappy:
		clear(out)
		snappy_compress(out, src) or_return
		return out[:], nil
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
	case .Zstd:
		clear(out)
		if zerr := zstd.compress_into(out, src, {level = 1}, allocator); zerr != .None {
			return nil, .Out_Of_Memory
		}
		return out[:], nil
	}
	return nil, .Invalid_Argument
}

// Snappy raw block compressor (hash-table LZ77 in 64 KiB blocks, matching Google Snappy format).
// Precondition: `out.allocator` must match the caller's intended allocator.
@(private = "file", require_results)
snappy_compress :: proc(out: ^[dynamic]u8, src: []u8) -> runtime.Allocator_Error #no_bounds_check {
	n := len(src)
	// Worst-case Snappy length: varint (<=10) + 32 + n + n/6.
	if n > max(int) - 42 - n / 6 {
		return .Out_Of_Memory
	}
	base := len(out^)
	max_out := 10 + 32 + n + n / 6
	if max_out > max(int) - base {
		return .Out_Of_Memory
	}
	non_zero_reserve(out, base + max_out) or_return
	dst := raw_data(out^)
	w := base
	w += kernel.write_uvarint_raw(dst[w:], u64(n))
	if n == 0 {
		non_zero_resize(out, w) or_return
		return nil
	}

	emit_lit_raw :: #force_inline proc "contextless" (dst: [^]u8, w: ^int, lit_p: [^]u8, lit_len: int) #no_bounds_check {
		if lit_len == 0 { return }
		nm1 := lit_len - 1
		pos := w^
		if nm1 < 60 {
			dst[pos] = u8(nm1 << 2)
			pos += 1
		} else if nm1 < 256 {
			dst[pos] = 60 << 2
			dst[pos + 1] = u8(nm1)
			pos += 2
		} else {
			dst[pos] = 61 << 2
			dst[pos + 1] = u8(nm1 & 0xFF)
			dst[pos + 2] = u8((nm1 >> 8) & 0xFF)
			pos += 3
		}
		if lit_len <= 16 {
			kernel.copy_short(dst[pos:], lit_p, lit_len)
		} else {
			intrinsics.mem_copy_non_overlapping(dst[pos:], lit_p, lit_len)
		}
		w^ = pos + lit_len
	}
	emit_copy_raw :: #force_inline proc "contextless" (dst: [^]u8, w: ^int, off, length: int) #no_bounds_check {
		pos := w^
		rem := length
		for rem > 0 {
			chunk := min(rem, 64)
			if chunk >= 4 && chunk <= 11 && off < 2048 {
				dst[pos] = u8(1 | ((chunk - 4) << 2) | ((off >> 8) << 5))
				dst[pos + 1] = u8(off & 0xFF)
				pos += 2
			} else {
				dst[pos] = u8(2 | ((chunk - 1) << 2))
				dst[pos + 1] = u8(off & 0xFF)
				dst[pos + 2] = u8((off >> 8) & 0xFF)
				pos += 3
			}
			rem -= chunk
		}
		w^ = pos
	}

	HASH_BITS :: 12
	HASH_SIZE :: 1 << HASH_BITS
	BLOCK_SIZE :: 65536
	table: [HASH_SIZE]u16 = ---

	for blk_start := 0; blk_start < n; blk_start += BLOCK_SIZE {
		blen := min(BLOCK_SIZE, n - blk_start)
		bp := raw_data(src)[blk_start:]
		if blen < 15 {
			emit_lit_raw(dst, &w, bp, blen)
			continue
		}
		runtime.mem_zero(&table[0], size_of(table))
		ip_limit := blen - 4
		next_emit := 0
		ip := 1
		skip := u32(32)
		for ip <= ip_limit {
			v := u32(intrinsics.unaligned_load((^u32le)(bp[ip:])))
			h := (v * 0x1e35a7bd) >> (32 - HASH_BITS)
			cand := int(table[h])
			table[h] = u16(ip)
			if cand >= ip || u32(intrinsics.unaligned_load((^u32le)(bp[cand:]))) != v {
				step := int(skip >> 5)
				skip += 1
				ip += step
				continue
			}
			emit_lit_raw(dst, &w, bp[next_emit:], ip - next_emit)
			off := ip - cand
			mlen := 4
			for ip + mlen + 8 <= blen &&
				u64(intrinsics.unaligned_load((^u64le)(bp[cand + mlen:]))) == u64(intrinsics.unaligned_load((^u64le)(bp[ip + mlen:]))) {
				mlen += 8
			}
			for ip + mlen < blen && bp[cand + mlen] == bp[ip + mlen] {
				mlen += 1
			}
			emit_copy_raw(dst, &w, off, mlen)
			ip += mlen
			next_emit = ip
			skip = 32
			if ip <= ip_limit {
				pv := u32(intrinsics.unaligned_load((^u32le)(bp[ip - 1:])))
				table[(pv * 0x1e35a7bd) >> (32 - HASH_BITS)] = u16(ip - 1)
			}
		}
		emit_lit_raw(dst, &w, bp[next_emit:], blen - next_emit)
	}
	non_zero_resize(out, w) or_return
	return nil
}

// Snappy raw block decompressor with output cap, pre-sized buffer, inline tag decoding, and strict bounds checks.
@(private = "file", require_results)
snappy_decompress :: proc(out: ^[dynamic]u8, src: []u8, expected_len: u64, max_decomp: u64, at: u64) -> tape.Error #no_bounds_check {
	pos := 0
	u_len, uok := kernel.read_uvarint(src, &pos)
	if !uok {
		return fault_at(at, .Bad_Compression)
	}
	if u_len > max_decomp {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	if u_len != expected_len || u_len > u64(max(int)) {
		return fault_at(at, .Bad_Compression)
	}
	u_len_i := int(u_len)
	if u_len > 0 {
		if (u_len - 1) / 22 >= u64(len(src) - pos) {
			return fault_at(at, .Bad_Compression)
		}
		if rerr := non_zero_resize(out, u_len_i); rerr != nil {
			return rerr
		}
	}

	sp := raw_data(src)[pos:]
	sp_end := raw_data(src)[len(src):]
	dp := raw_data(out^)
	w := 0

	for uintptr(sp) < uintptr(sp_end) {
		tag := sp[0]
		sp = sp[1:]
		kind := tag & 3
		rem_src := int(uintptr(sp_end) - uintptr(sp))
		if kind == 0 {
			code := int(tag >> 2)
			lit_len: int
			if code < 60 {
				lit_len = code + 1
			} else {
				nbytes := code - 59
				if nbytes > rem_src {
					return fault_at(at, .Bad_Compression)
				}
				v := u64(0)
				for k in 0 ..< nbytes {
					v |= u64(sp[k]) << uint(8 * k)
				}
				sp = sp[nbytes:]
				rem_src -= nbytes
				if v >= u64(u_len_i - w) {
					return fault_at(at, .Bad_Compression)
				}
				lit_len = int(v) + 1
			}
			if lit_len > rem_src || lit_len > u_len_i - w {
				return fault_at(at, .Bad_Compression)
			}
			if lit_len <= 16 {
				if u_len_i - w >= 16 && rem_src >= 16 {
					a := intrinsics.unaligned_load((^u64)(sp))
					b := intrinsics.unaligned_load((^u64)(sp[8:]))
					intrinsics.unaligned_store((^u64)(dp[w:]), a)
					intrinsics.unaligned_store((^u64)(dp[w + 8:]), b)
				} else {
					kernel.copy_short(dp[w:], sp, lit_len)
				}
			} else {
				intrinsics.mem_copy_non_overlapping(dp[w:], sp, lit_len)
			}
			sp = sp[lit_len:]
			w += lit_len
			continue
		}

		length: int
		offset: int
		switch kind {
		case 1:
			if 1 > rem_src { return fault_at(at, .Bad_Compression) }
			length = int((tag >> 2) & 7) + 4
			offset = (int(tag & 0xE0) << 3) | int(sp[0])
			sp = sp[1:]
		case 2:
			if 2 > rem_src { return fault_at(at, .Bad_Compression) }
			length = int(tag >> 2) + 1
			offset = int(u16(intrinsics.unaligned_load((^u16le)(sp))))
			sp = sp[2:]
		case 3:
			if 4 > rem_src { return fault_at(at, .Bad_Compression) }
			length = int(tag >> 2) + 1
			off32 := u32(intrinsics.unaligned_load((^u32le)(sp)))
			if u64(off32) > u64(w) {
				return fault_at(at, .Bad_Compression)
			}
			offset = int(off32)
			sp = sp[4:]
		}
		if offset <= 0 || offset > w || length > u_len_i - w {
			return fault_at(at, .Bad_Compression)
		}
		src_p := dp[w - offset:]
		dst_p := dp[w:]
		if offset >= 8 {
			if length <= 16 && u_len_i - w >= 16 && offset >= 16 {
				a := intrinsics.unaligned_load((^u64)(src_p))
				b := intrinsics.unaligned_load((^u64)(src_p[8:]))
				intrinsics.unaligned_store((^u64)(dst_p), a)
				intrinsics.unaligned_store((^u64)(dst_p[8:]), b)
			} else {
				c := 0
				for c + 8 <= length {
					v := intrinsics.unaligned_load((^u64)(src_p[c:]))
					intrinsics.unaligned_store((^u64)(dst_p[c:]), v)
					c += 8
				}
				if c < length {
					if c + 8 <= u_len_i - w {
						v := intrinsics.unaligned_load((^u64)(src_p[c:]))
						intrinsics.unaligned_store((^u64)(dst_p[c:]), v)
					} else {
						for ; c < length; c += 1 {
							dst_p[c] = src_p[c]
						}
					}
				}
			}
		} else {
			// Overlapping copy with offset < 8:
			// For power-of-two offsets (1, 2, 4), repeat an 8-byte tile; for 3, 5, 6, 7, copy period-exact bytes.
			if offset == 1 || offset == 2 || offset == 4 {
				copied := 0
				for copied < offset && copied < length {
					dst_p[copied] = src_p[copied]
					copied += 1
				}
				for copied < 8 && copied < length {
					dst_p[copied] = dst_p[copied - offset]
					copied += 1
				}
				if copied < length {
					pat := intrinsics.unaligned_load((^u64)(dst_p))
					for copied + 8 <= length {
						intrinsics.unaligned_store((^u64)(dst_p[copied:]), pat)
						copied += 8
					}
					for ; copied < length; copied += 1 {
						dst_p[copied] = dst_p[copied - offset]
					}
				}
			} else {
				for i in 0 ..< length {
					dst_p[i] = src_p[i]
				}
			}
		}
		w += length
	}
	if w != u_len_i {
		return fault_at(at, .Bad_Compression)
	}
	return nil
}
