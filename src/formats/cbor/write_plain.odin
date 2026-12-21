package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Register-cached flat preorder CBOR document writer and shared inline scalar emitter for plain non-tabular,
// non-held documents without kept tags.

@(private)
ensure_preorder_room :: #force_inline proc(out: ^write.Out, buf0, p0, limit0: [^]u8) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if intrinsics.expect(uintptr(p0) > uintptr(limit0), false) {
		out.cursor = int(intrinsics.ptr_sub(p0, buf0))
		q := write.room(out, write.FAST_WRITE_SLOP)
		if intrinsics.expect(q == nil || out.err != nil, false) {
			return buf0, p0, limit0, false
		}
		nb := out.buf
		return nb, q, nb[max(out.size - write.FAST_WRITE_SLOP, 0):], true
	}
	return buf0, p0, limit0, true
}

// Length of the shortest CBOR head for argument `n`.
@(private = "file")
head_length :: #force_inline proc "contextless" (n: u32) -> int {
	switch {
	case n < 24:
		return 1
	case n < 1 << 8:
		return 2
	case n < 1 << 16:
		return 3
	}
	return 5
}

// Inline overlapping copy for `n <= 64` (never reads or writes outside `src[:n]` / `dst[:n]`).
@(private)
cbor_copy_small :: #force_inline proc "contextless" (dst, src: [^]u8, n: int) #no_bounds_check {
	if n < 16 {
		switch {
		case n >= 8:
			intrinsics.unaligned_store((^u64)(dst), intrinsics.unaligned_load((^u64)(src)))
			intrinsics.unaligned_store((^u64)(dst[n - 8:]), intrinsics.unaligned_load((^u64)(src[n - 8:])))
		case n >= 4:
			intrinsics.unaligned_store((^u32)(dst), intrinsics.unaligned_load((^u32)(src)))
			intrinsics.unaligned_store((^u32)(dst[n - 4:]), intrinsics.unaligned_load((^u32)(src[n - 4:])))
		case n >= 2:
			intrinsics.unaligned_store((^u16)(dst), intrinsics.unaligned_load((^u16)(src)))
			dst[n - 1] = src[n - 1]
		case n == 1:
			dst[0] = src[0]
		}
		return
	}
	when !kernel.NO_SIMD {
		if n <= 32 {
			kernel.store16(dst, kernel.load16(src))
			kernel.store16(dst[n - 16:], kernel.load16(src[n - 16:]))
			return
		}
		if n <= 64 {
			kernel.store16(dst, kernel.load16(src))
			kernel.store16(dst[16:], kernel.load16(src[16:]))
			kernel.store16(dst[n - 32:], kernel.load16(src[n - 32:]))
			kernel.store16(dst[n - 16:], kernel.load16(src[n - 16:]))
			return
		}
	}
	intrinsics.mem_copy_non_overlapping(dst, src, n)
}

// Decodes a CBOR integer token's `(major, arg)` directly from its known byte width `n` (`1/2/3/5/9`).
@(private)
cbor_int_head :: #force_inline proc "contextless" (sp: [^]u8, n: u32) -> (major: u8, arg: u64) #no_bounds_check {
	b := sp[0]
	major = b >> 5
	switch n {
	case 1: return major, u64(b & 31)
	case 2: return major, u64(sp[1])
	case 3: return major, u64(intrinsics.unaligned_load((^u16be)(sp[1:])))
	case 5: return major, u64(intrinsics.unaligned_load((^u32be)(sp[1:])))
	case:   return major, u64(intrinsics.unaligned_load((^u64be)(sp[1:])))
	}
}

@(private)
resync_preorder_room :: #force_inline proc(out: ^write.Out, buf0, p0, limit0: [^]u8) -> (buf, p, limit: [^]u8, err: write.Error) #no_bounds_check {
	if out.err != nil {
		return buf0, p0, limit0, out.err
	}
	buf = out.buf
	p = buf[out.cursor:]
	limit = buf[max(out.size - write.FAST_WRITE_SLOP, 0):]
	return
}

// Writes one scalar node `n` at `j` into register-cached `(buf, p, limit)`. Requires `uintptr(p) <= uintptr(limit)`.
@(private)
write_plain_scalar :: #force_inline proc(
	out: ^write.Out, doc: ^tape.Document, src: [^]u8, src_len: u64, j: tape.Node_Index, n: tape.Node,
	buf0, p0, limit0: [^]u8, scratch: ^[dynamic]u8,
	$STRICT, $IS_CBOR: bool,
) -> (buf, p, limit: [^]u8, err: write.Error) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	#partial switch n.kind {
	case .String, .Plain, .Bytes:
		clean := n.spelling & (tape.SPELLING_DECODE | STR_INDEF | tape.SPELLING_LAX) == 0 when IS_CBOR else n.spelling & tape.SPELLING_DECODE == 0
		if intrinsics.expect(clean && n.n <= write.FAST_WRITE_SLOP - 9, true) {
			when IS_CBOR {
				head := int(head_of_spelling(n.spelling))
				if intrinsics.expect(head > 0 && (!STRICT || head == 1 || head == head_length(n.n)) && n.lo >= u64(head), true) {
					off := n.lo - u64(head)
					whole := head + int(n.n)
					when !kernel.NO_SIMD {
						if intrinsics.expect(whole <= 16 && off + 16 <= src_len, true) {
							kernel.store16(p, kernel.load16(src[off:]))
							return buf, p[whole:], limit, nil
						}
					}
					cbor_copy_small(p, src[off:], whole)
					return buf, p[whole:], limit, nil
				}
			}
			hl := cbor_put_head(p, 2 if n.kind == .Bytes else 3, u64(n.n))
			if n.n > 0 {
				when !kernel.NO_SIMD {
					if intrinsics.expect(n.n <= 16 && n.lo + 16 <= src_len, true) {
						kernel.store16(p[hl:], kernel.load16(src[n.lo:]))
						return buf, p[hl + int(n.n):], limit, nil
					}
				}
				cbor_copy_small(p[hl:], src[n.lo:], int(n.n))
			}
			return buf, p[hl + int(n.n):], limit, nil
		}
		out.cursor = int(intrinsics.ptr_sub(p, buf))
		if cerr := preorder_put_text_cold(out, doc, j, n, clean, scratch, IS_CBOR); cerr != nil {
			return buf, p, limit, cerr
		}
		if out.err != nil {
			return buf, p, limit, out.err
		}
		buf = out.buf
		p = buf[out.cursor:]
		limit = buf[max(out.size - write.FAST_WRITE_SLOP, 0):]
	case .Number:
		when IS_CBOR {
			nk := n.spelling & tape.NUMBER_KIND
			if nk == NUMBER_INT {
				sp := src[n.lo:]
				if n.n == 1 {
					p[0] = sp[0]
					return buf, p[1:], limit, nil
				}
				when !STRICT {
					cbor_copy_small(p, sp, int(n.n))
					return buf, p[int(n.n):], limit, nil
				} else {
					major, arg := cbor_int_head(sp, n.n)
					return buf, p[cbor_put_head(p, major, arg):], limit, nil
				}
			}
			if nk == NUMBER_FLOAT {
				return buf, p[cbor_put_f64(p, transmute(f64)float_bits(doc.src[n.lo:][:n.n])):], limit, nil
			}
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			span := doc.src[n.lo:][:n.n]
			when !STRICT {
				// Plain path only runs when `doc.present` has no `.Tag_Number` facts (e.g. `scan` without facts).
				put_head(out, 6, folded_tag_of(nk))
				write.put(out, span)
			} else {
				put_cbor_folded(out, span, nk)
			}
			return resync_preorder_room(out, buf, p, limit)
		} else {
			num := doc.format.number(doc.src, n)
			switch num.kind {
			case .Int:
				return buf, p[cbor_put_i64(p, i64(num.bits)):], limit, nil
			case .Uint:
				return buf, p[cbor_put_head(p, 0, num.bits):], limit, nil
			case .Float:
				if intrinsics.expect(n.n < 19, true) {
					return buf, p[cbor_put_f64(p, transmute(f64)num.bits):], limit, nil
				}
				fallthrough
			case .Wide:
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				if cerr := preorder_put_wide_number(out, doc, j, num, scratch); cerr != nil {
					return buf, p, limit, cerr
				}
				return resync_preorder_room(out, buf, p, limit)
			}
		}
	case .Null:
		when IS_CBOR {
			if intrinsics.expect(n.spelling != 0, false) {
				p = p[cbor_put_head(p, 7, u64((n.spelling >> 1) - 1)):]
				break
			}
		}
		p[0] = 0xF6
		p = p[1:]
	case .False:
		p[0] = 0xF4
		p = p[1:]
	case .True:
		p[0] = 0xF5
		p = p[1:]
	}
	return buf, p, limit, nil
}

// Flat preorder CBOR writer for unsorted, non-tabular, non-held documents with no kept tags.
// Keeps `(buf, p, limit)` in registers and copies preferred CBOR scalars and short clean strings directly.
@(private)
write_preorder_plain :: proc(out: ^write.Out, doc: ^tape.Document, root: tape.Node_Index, $STRICT, $IS_CBOR: bool, allocator: runtime.Allocator) -> (tape.Facts, write.Error) #no_bounds_check {
	if err := write.tree_check_root(doc, root); err != nil {
		return {}, err
	}
	end := tape.node_after(doc, root)
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	src_len := u64(len(doc.src))
	scratch: [dynamic]u8
	scratch.allocator = allocator
	defer if cap(scratch) > 0 {
		delete(scratch)
	}
	dropped := doc.present if root == tape.ROOT else tape.Facts{}

	buf := out.buf
	p := buf[out.cursor:]
	limit := buf[max(out.size - write.FAST_WRITE_SLOP, 0):]

	for j := root; j < end; j += 1 {
		if intrinsics.expect(uintptr(p) > uintptr(limit), false) {
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			q := write.room(out, write.FAST_WRITE_SLOP)
			if intrinsics.expect(q == nil || out.err != nil, false) {
				return dropped, out.err
			}
			buf = out.buf
			p = q
			limit = buf[max(out.size - write.FAST_WRITE_SLOP, 0):]
		}
		n := nodes[j]
		#partial switch n.kind {
		case .Array, .Object:
			if intrinsics.expect(n.role == .Key, false) {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{j, .No_Spelling}
			}
			if intrinsics.expect(n.spelling & tape.CONTAINER_PARTIAL != 0, false) {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{j, .Partial}
			}
			count := tape.child_count(doc, j, n)
			if intrinsics.expect(count < 0, false) {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{j, .Partial}
			}
			p = p[cbor_put_head(p, 5 if n.kind == .Object else 4, u64(count)):]
		case .String, .Plain, .Bytes, .Number, .Null, .False, .True:
			when !IS_CBOR {
				if n.role == .Key && !valid_cbor_key(doc, j, false) {
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return dropped, write.Refused{j, .No_Spelling}
				}
			}
			err: write.Error
			buf, p, limit, err = write_plain_scalar(out, doc, src, src_len, j, n, buf, p, limit, &scratch, STRICT, IS_CBOR)
			if intrinsics.expect(err != nil, false) {
				return dropped, err
			}
		}
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	return dropped, out.err
}

@(private = "file", cold)
preorder_put_text_cold :: #force_no_inline proc(out: ^write.Out, doc: ^tape.Document, at: tape.Node_Index, n: tape.Node, clean: bool, scratch: ^[dynamic]u8, is_cbor: bool) -> write.Error {
	major := u8(2) if n.kind == .Bytes else u8(3)
	if clean {
		put_head(out, major, u64(n.n))
		write.put(out, doc.src[n.lo:][:n.n])
		return nil
	}
	if n.kind == .Bytes {
		if is_cbor {
			put_cbor_bytes(out, doc.src[n.lo:][:n.n], n.spelling & STR_INDEF != 0)
			return nil
		}
		if n.role != .Value {
			put_head(out, 2, u64(n.n))
			write.put(out, doc.src[n.lo:][:n.n])
			return nil
		}
	}
	s, st := tape.decode_text_into(doc, at, scratch)
	if st != .Ok {
		return .Out_Of_Memory if st == .Out_Of_Memory else write.Refused{at, .No_Spelling}
	}
	put_head(out, major, u64(len(s)))
	write.put(out, transmute([]u8)s)
	return nil
}

// Handles both `.Wide` and `.Float` numbers with `n.n >= 19` (possible wide decimal integers).
@(private = "file", cold)
preorder_put_wide_number :: #force_no_inline proc(out: ^write.Out, doc: ^tape.Document, at: tape.Node_Index, num: spell.Number, scratch: ^[dynamic]u8) -> write.Error {
	buf: [write.NUMBER_ROOM]u8 = ---
	text, spelled := tape.node_text(doc, at, buf[:])
	if !spelled {
		st: tape.Text_Decode_Status
		text, st = tape.decode_text_into(doc, at, scratch)
		if st == .Out_Of_Memory {
			return .Out_Of_Memory
		}
		spelled = st == .Ok
	}
	if spelled && is_integer_text(text) && put_bignum(out, text) {
		return nil
	}
	if num.kind == .Float {
		put_float(out, transmute(f64)num.bits)
		return nil
	}
	return write.Refused{at, .No_Spelling}
}
