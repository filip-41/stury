package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Sorted/deterministic plain CBOR writer for non-tabular, non-held documents with no kept tags.
// Keeps `(buf, p, limit)` in registers, sorts small objects (`count <= 64`) on the stack with `(len, u64be prefix)`,
// and emits leaf objects directly without pushing frames or heap pair buffers.

@(private = "file")
SORT_INLINE_MAX :: 64

@(private = "file")
Sort_Pair :: struct {
	prefix: u64,
	lo:     u64,
	len:    u32,
	key:    tape.Node_Index,
}

@(private = "file")
Sorted_Frame :: struct {
	is_obj:   bool,
	cur:      tape.Node_Index,
	end:      tape.Node_Index,
	pairs_lo: u32,
	pairs_at: u32,
	pairs_hi: u32,
}

@(private = "file")
key_prefix_u64 :: #force_inline proc "contextless" (src: [^]u8, lo: u64, n: u32, src_len: u64) -> u64 #no_bounds_check {
	if n == 0 {
		return 0
	}
	if intrinsics.expect(lo + 8 <= src_len, true) {
		w := u64(intrinsics.unaligned_load((^u64be)(src[lo:])))
		if n < 8 {
			return w & (~u64(0) << ((8 - u64(n)) * 8))
		}
		return w
	}
	w: u64
	m := min(u64(n), 8)
	for k in 0 ..< m {
		w = w << 8 | u64(src[lo + k])
	}
	return w << ((8 - m) * 8)
}

@(private = "file")
sort_pair_less :: #force_inline proc "contextless" (src: [^]u8, a, b: Sort_Pair, $ORDERED: bool) -> bool #no_bounds_check {
	when ORDERED {
		if a.len != b.len {
			return a.len < b.len
		}
		if a.prefix != b.prefix {
			return a.prefix < b.prefix
		}
		if a.len <= 8 {
			return false
		}
		return runtime.memory_compare(src[a.lo + 8:], src[b.lo + 8:], int(a.len - 8)) < 0
	} else {
		if a.prefix != b.prefix {
			return a.prefix < b.prefix
		}
		m := min(a.len, b.len)
		if m > 8 {
			if c := runtime.memory_compare(src[a.lo + 8:], src[b.lo + 8:], int(m - 8)); c != 0 {
				return c < 0
			}
		}
		return a.len < b.len
	}
}

@(private = "file")
write_sorted_clean_key :: #force_inline proc(
	out: ^write.Out, doc: ^tape.Document, src: [^]u8, src_len: u64, j: tape.Node_Index, n: tape.Node,
	buf0, p0, limit0: [^]u8, scratch: ^[dynamic]u8,
	$STRICT, $IS_CBOR: bool,
) -> (buf, p, limit: [^]u8, err: write.Error) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	if intrinsics.expect(n.n <= write.FAST_WRITE_SLOP - 9, true) {
		when IS_CBOR {
			head := int(head_of_spelling(n.spelling))
			if intrinsics.expect(head > 0 && (!STRICT || head == 1 || head == (1 if n.n < 24 else 2 if n.n < 256 else 3 if n.n < 65536 else 5)) && n.lo >= u64(head), true) {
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
		hl := cbor_put_head(p, 3, u64(n.n))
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
	return write_plain_scalar(out, doc, src, src_len, j, n, buf, p, limit, scratch, STRICT, IS_CBOR)
}

@(private)
write_sorted_plain :: proc(out: ^write.Out, doc: ^tape.Document, root: tape.Node_Index, $STRICT, $ORDERED, $IS_CBOR: bool, allocator: runtime.Allocator) -> (tape.Facts, write.Error) #no_bounds_check {
	if err := write.tree_check_root(doc, root); err != nil {
		return {}, err
	}
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	src_len := u64(len(doc.src))
	dropped := doc.present if root == tape.ROOT else tape.Facts{}

	scratch: [dynamic]u8
	scratch.allocator = allocator
	defer if cap(scratch) > 0 {
		delete(scratch)
	}
	pair_buf: [dynamic]tape.Node_Index
	pair_buf.allocator = allocator
	defer delete(pair_buf)

	inline_frames: [64]Sorted_Frame = ---
	frames: [^]Sorted_Frame = raw_data(inline_frames[:])
	held := len(inline_frames)
	defer hook.free_stack(frames, held, len(inline_frames), allocator)
	depth := 0

	buf := out.buf
	p := buf[out.cursor:]
	limit := buf[max(out.size - write.FAST_WRITE_SLOP, 0):]

	cur_node := root
	have_node := true
	for {
		if !have_node {
			if depth == 0 {
				break
			}
			f := &frames[depth - 1]
			if !f.is_obj {
				if f.cur >= f.end {
					depth -= 1
					continue
				}
				cur_node = f.cur
				f.cur = tape.node_after(doc, cur_node)
				have_node = true
			} else {
				if f.pairs_at >= f.pairs_hi {
					resize(&pair_buf, int(f.pairs_lo))
					depth -= 1
					continue
				}
				pk := pair_buf[f.pairs_at]
				f.pairs_at += 1
				if intrinsics.expect(uintptr(p) > uintptr(limit), false) {
					ok: bool
					if buf, p, limit, ok = ensure_preorder_room(out, buf, p, limit); !ok {
						return dropped, out.err
					}
				}
				kn := nodes[pk]
				err: write.Error
				buf, p, limit, err = write_sorted_clean_key(out, doc, src, src_len, pk, kn, buf, p, limit, &scratch, STRICT, IS_CBOR)
				if intrinsics.expect(err != nil, false) {
					return dropped, err
				}
				cur_node = pk + 1
				have_node = true
			}
		}
		have_node = false
		if intrinsics.expect(uintptr(p) > uintptr(limit), false) {
			ok: bool
			if buf, p, limit, ok = ensure_preorder_room(out, buf, p, limit); !ok {
				return dropped, out.err
			}
		}
		n := nodes[cur_node]
		if n.kind < .Array {
			err: write.Error
			buf, p, limit, err = write_plain_scalar(out, doc, src, src_len, cur_node, n, buf, p, limit, &scratch, STRICT, IS_CBOR)
			if intrinsics.expect(err != nil, false) {
				return dropped, err
			}
			continue
		}
		if intrinsics.expect(n.spelling & tape.CONTAINER_PARTIAL != 0, false) {
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			return dropped, write.Refused{cur_node, .Partial}
		}
		count := tape.child_count(doc, cur_node, n)
		if intrinsics.expect(count < 0, false) {
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			return dropped, write.Refused{cur_node, .Partial}
		}
		if n.kind == .Array {
			p = p[cbor_put_head(p, 4, u64(count)):]
			if count == 0 {
				continue
			}
			if depth == held {
				if err := hook.grow_stack(&frames, &held, len(inline_frames), allocator); err != nil {
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return dropped, err
				}
			}
			frames[depth] = {is_obj = false, cur = cur_node + 1, end = cur_node + tape.Node_Index(n.n)}
			depth += 1
			continue
		}
		// `.Object`
		if count == 0 {
			p = p[cbor_put_head(p, 5, 0):]
			continue
		}
		if intrinsics.expect(count <= SORT_INLINE_MAX, true) {
			pairs: [SORT_INLINE_MAX]Sort_Pair = ---
			all_clean := true
			all_scalars := true
			k := cur_node + 1
			for idx in 0 ..< count {
				kn := nodes[k]
				k_clean := (kn.kind == .String || kn.kind == .Plain) && (kn.spelling & (tape.SPELLING_DECODE | STR_INDEF | tape.SPELLING_LAX) == 0 when IS_CBOR else kn.spelling & tape.SPELLING_DECODE == 0)
				if !k_clean {
					all_clean = false
					break
				}
				val := k + 1
				vn := nodes[val]
				if vn.kind >= .Array {
					all_scalars = false
				}
				pairs[idx] = {
					prefix = key_prefix_u64(src, kn.lo, kn.n, src_len),
					lo     = kn.lo,
					len    = kn.n,
					key    = k,
				}
				k = val + tape.Node_Index(vn.n) if vn.kind > .Plain else val + 1
			}
			if intrinsics.expect(all_clean, true) {
				for i in 1 ..< count {
					e := pairs[i]
					j := i
					for ; j > 0; j -= 1 {
						if !sort_pair_less(src, e, pairs[j - 1], ORDERED) {
							break
						}
						pairs[j] = pairs[j - 1]
					}
					pairs[j] = e
				}
				when ORDERED {
					for idx in 1 ..< count {
						a, b := pairs[idx - 1], pairs[idx]
						if intrinsics.expect(a.len == b.len && a.prefix == b.prefix && (a.len <= 8 || runtime.memory_compare(src[a.lo + 8:], src[b.lo + 8:], int(a.len - 8)) == 0), false) {
							out.cursor = int(intrinsics.ptr_sub(p, buf))
							return dropped, write.Refused{b.key, .No_Spelling}
						}
					}
				}
				p = p[cbor_put_head(p, 5, u64(count)):]
				if all_scalars {
					for idx in 0 ..< count {
						pr := pairs[idx]
						if intrinsics.expect(uintptr(p) > uintptr(limit), false) {
							ok: bool
							if buf, p, limit, ok = ensure_preorder_room(out, buf, p, limit); !ok {
								return dropped, out.err
							}
						}
						kn := nodes[pr.key]
						err: write.Error
						buf, p, limit, err = write_sorted_clean_key(out, doc, src, src_len, pr.key, kn, buf, p, limit, &scratch, STRICT, IS_CBOR)
						if intrinsics.expect(err != nil, false) {
							return dropped, err
						}
						if intrinsics.expect(uintptr(p) > uintptr(limit), false) {
							ok: bool
							if buf, p, limit, ok = ensure_preorder_room(out, buf, p, limit); !ok {
								return dropped, out.err
							}
						}
						val := pr.key + 1
						vn := nodes[val]
						buf, p, limit, err = write_plain_scalar(out, doc, src, src_len, val, vn, buf, p, limit, &scratch, STRICT, IS_CBOR)
						if intrinsics.expect(err != nil, false) {
							return dropped, err
						}
					}
					continue
				}
				when size_of(int) > size_of(u32) {
					if len(pair_buf) > int(max(u32)) - count {
						out.cursor = int(intrinsics.ptr_sub(p, buf))
						return dropped, .Out_Of_Memory
					}
				}
				base := len(pair_buf)
				lo_p := u32(base)
				want_pairs := base + count
				if rerr := non_zero_resize(&pair_buf, want_pairs); rerr != nil || len(pair_buf) < want_pairs {
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return dropped, rerr if rerr != nil else .Out_Of_Memory
				}
				for idx in 0 ..< count {
					pair_buf[base + idx] = pairs[idx].key
				}
				if depth == held {
					if err := hook.grow_stack(&frames, &held, len(inline_frames), allocator); err != nil {
						out.cursor = int(intrinsics.ptr_sub(p, buf))
						return dropped, err
					}
				}
				frames[depth] = {is_obj = true, pairs_lo = lo_p, pairs_at = lo_p, pairs_hi = lo_p + u32(count)}
				depth += 1
				continue
			}
		}
		out.cursor = int(intrinsics.ptr_sub(p, buf))
		if cerr := write_sorted_object_cold(out, doc, cur_node, STRICT, ORDERED, IS_CBOR, allocator); cerr != nil {
			return dropped, cerr
		}
		buf, p, limit, _ = resync_preorder_room(out, buf, p, limit)
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	return dropped, out.err
}

@(private = "file", cold)
write_sorted_object_cold :: #force_no_inline proc(out: ^write.Out, doc: ^tape.Document, obj: tape.Node_Index, strict, ordered, is_cbor: bool, allocator: runtime.Allocator) -> write.Error {
	_, err := write_tree(out, doc, {node = obj, sort_keys = true}, {}, strict, ordered, is_cbor, allocator)
	return err
}
