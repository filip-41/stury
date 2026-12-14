package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Sorted/deterministic plain CBOR writer for non-tabular, non-held documents with no kept tags.
// Keeps `(buf, p, limit)` in registers, sorts small objects (`count <= 64`) on the stack with `(len, u64be prefix)`,
// and emits leaf objects directly without pushing frames or heap pair buffers.

@(private = "file")
SORT_INLINE_MAX :: 64
@(private = "file")
SORT_INSERTION_MAX :: 32

@(private = "file")
Sort_Pair :: struct {
	prefix: u64,
	lo:     u64,
	len:    u32,
	key:    tape.Node_Index,
}

@(private = "file")
Node_Pair :: struct {
	key: tape.Node_Index,
	val: tape.Node_Index,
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
	pair_buf: [dynamic]Node_Pair
	pair_buf.allocator = allocator
	defer delete(pair_buf)

	inline_frames: [64]Sorted_Frame = ---
	frames := inline_frames[:]
	heap_frames: [dynamic]Sorted_Frame
	heap_frames.allocator = allocator
	defer delete(heap_frames)
	depth := 0

	buf := out.buf
	p := buf[out.cursor:]
	limit := buf[max(out.size - PREORDER_SLOP, 0):]

	ensure_room :: #force_inline proc(out: ^write.Out, buf0, p0, limit0: [^]u8) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		if intrinsics.expect(uintptr(p0) > uintptr(limit0), false) {
			out.cursor = int(intrinsics.ptr_sub(p0, buf0))
			q := write.room(out, PREORDER_SLOP)
			if intrinsics.expect(q == nil || out.err != nil, false) {
				return buf0, p0, limit0, false
			}
			nb := out.buf
			return nb, q, nb[max(out.size - PREORDER_SLOP, 0):], true
		}
		return buf0, p0, limit0, true
	}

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
				pr := pair_buf[f.pairs_at]
				f.pairs_at += 1
				ok: bool
				if buf, p, limit, ok = ensure_room(out, buf, p, limit); !ok {
					return dropped, out.err
				}
				kn := nodes[pr.key]
				when !IS_CBOR {
					if !valid_cbor_key(doc, pr.key, ORDERED) {
						out.cursor = int(intrinsics.ptr_sub(p, buf))
						return dropped, write.Refused{pr.key, .No_Spelling}
					}
				}
				if kn.kind < .Array {
					err: write.Error
					buf, p, limit, err = write_plain_scalar(out, doc, src, src_len, pr.key, kn, buf, p, limit, &scratch, STRICT, IS_CBOR)
					if intrinsics.expect(err != nil, false) {
						return dropped, err
					}
				} else {
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return dropped, write.Refused{pr.key, .No_Spelling}
				}
				cur_node = pr.val
				have_node = true
			}
		}
		have_node = false
		ok: bool
		if buf, p, limit, ok = ensure_room(out, buf, p, limit); !ok {
			return dropped, out.err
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
		count := int(n.spelling & tape.MAX_CHILDREN)
		if intrinsics.expect(count == int(tape.MAX_CHILDREN), false) {
			count = tape.child_count(doc, cur_node, n)
			if count < 0 {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{cur_node, .Partial}
			}
		}
		if n.kind == .Array {
			p = p[cbor_put_head(p, 4, u64(count)):]
			if count == 0 {
				continue
			}
			if depth == len(frames) {
				if err := grow_sorted_frames(&frames, &heap_frames, depth); err != nil {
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
				if count <= SORT_INSERTION_MAX {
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
				} else {
					sort_pairs_large(src, pairs[:count], ORDERED)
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
						if buf, p, limit, ok = ensure_room(out, buf, p, limit); !ok {
							return dropped, out.err
						}
						kn := nodes[pr.key]
						err: write.Error
						buf, p, limit, err = write_plain_scalar(out, doc, src, src_len, pr.key, kn, buf, p, limit, &scratch, STRICT, IS_CBOR)
						if intrinsics.expect(err != nil, false) {
							return dropped, err
						}
						if buf, p, limit, ok = ensure_room(out, buf, p, limit); !ok {
							return dropped, out.err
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
				lo_p := u32(len(pair_buf))
				want_pairs := len(pair_buf) + count
				if rerr := reserve(&pair_buf, want_pairs); rerr != nil || cap(pair_buf) < want_pairs {
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return dropped, rerr if rerr != nil else .Out_Of_Memory
				}
				for idx in 0 ..< count {
					pk := pairs[idx].key
					append(&pair_buf, Node_Pair{key = pk, val = pk + 1})
				}
				if depth == len(frames) {
					if err := grow_sorted_frames(&frames, &heap_frames, depth); err != nil {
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
		buf = out.buf
		p = buf[out.cursor:]
		limit = buf[max(out.size - PREORDER_SLOP, 0):]
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	return dropped, out.err
}

@(private = "file", cold)
grow_sorted_frames :: #force_no_inline proc(frames: ^[]Sorted_Frame, heap: ^[dynamic]Sorted_Frame, depth: int) -> runtime.Allocator_Error {
	new_cap := max(depth * 2, 128)
	if len(heap^) == 0 {
		if err := non_zero_resize(heap, new_cap); err != nil || len(heap^) < new_cap {
			return err if err != nil else .Out_Of_Memory
		}
		copy(heap[:depth], frames^[:depth])
	} else {
		if err := non_zero_resize(heap, new_cap); err != nil || len(heap^) < new_cap {
			return err if err != nil else .Out_Of_Memory
		}
	}
	frames^ = heap[:]
	return nil
}

@(private = "file", cold)
sort_pairs_large :: #force_no_inline proc "contextless" (src: [^]u8, pairs: []Sort_Pair, $ORDERED: bool) #no_bounds_check {
	// Stable sort for 33..64 entries using a stack merge buffer.
	tmp: [SORT_INLINE_MAX]Sort_Pair = ---
	n := len(pairs)
	// Insertion sort runs of 16, then bottom-up stable merge.
	for start := 0; start < n; start += 16 {
		end := min(start + 16, n)
		for i := start + 1; i < end; i += 1 {
			e := pairs[i]
			j := i
			for ; j > start; j -= 1 {
				if !sort_pair_less(src, e, pairs[j - 1], ORDERED) {
					break
				}
				pairs[j] = pairs[j - 1]
			}
			pairs[j] = e
		}
	}
	for width := 16; width < n; width *= 2 {
		for lo := 0; lo < n; lo += width * 2 {
			mid := min(lo + width, n)
			hi := min(lo + width * 2, n)
			if mid >= hi {
				continue
			}
			i, j, k := lo, mid, lo
			for i < mid && j < hi {
				if sort_pair_less(src, pairs[j], pairs[i], ORDERED) {
					tmp[k] = pairs[j]
					j += 1
				} else {
					tmp[k] = pairs[i]
					i += 1
				}
				k += 1
			}
			for i < mid {
				tmp[k] = pairs[i]
				i += 1
				k += 1
			}
			for j < hi {
				tmp[k] = pairs[j]
				j += 1
				k += 1
			}
			for m in lo ..< hi {
				pairs[m] = tmp[m]
			}
		}
	}
}

@(private = "file", cold)
write_sorted_object_cold :: #force_no_inline proc(out: ^write.Out, doc: ^tape.Document, obj: tape.Node_Index, strict, ordered, is_cbor: bool, allocator: runtime.Allocator) -> write.Error {
	w: write.Tree
	frames: write.Tree_Frames = ---
	write.tree_start(&w, doc, {node = obj, sort_keys = true}, {}, allocator, frames[:]) or_return
	w.length_first, w.no_dups = ordered, ordered
	lost: tape.Facts
	write_steps(out, &w, strict, ordered, is_cbor, &lost, false, false)
	_ = write.tree_end(&w)
	return w.err if w.err != nil else out.err
}
