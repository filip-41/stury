package cbor

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:slice"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// CBOR's writer: the layout of a document's values as an item of `spec`, and the spelling of its scalars. `.Cbor`
// copies a whole CBOR document verbatim where it can; `.Preferred`, `.Deterministic` and `.Length_First` write every
// head in its shortest form, every float in its narrowest form (RFC 8949 section 4.1), and every container with a
// definite length. `.Deterministic` and `.Length_First` write each map's members in the order of their keys'
// encodings (length-first, then byte order for text keys) and refuse repeated keys. A number past 64 bits with an
// integer value is a bignum, a byte string is a byte string, and every other scalar is the text of its value. A tag of
// a CBOR document is kept on its value.

Write_Options :: write.Options
Write_Error :: write.Error
Token_Kind :: write.Token_Kind
Record_Framing :: write.Record_Framing
Refused :: write.Refused
Refusal :: write.Refusal

// Writes value `opts.node` of `doc`, a document of any format, as an item of `spec` in a buffer from `allocator` that
// the caller owns. Returns the kinds of the facts `doc` holds that the item does not: every kind but `.Tag`, and the
// tags of a document that is no CBOR's. A value with no CBOR spelling is `Refused` with its node: a number that is no
// integer past 64 bits, and under `.Deterministic` and `.Length_First` a key that is no text or a repeated key. A
// partial container is `Refused{.Partial}`.
write :: proc(doc: ^tape.Document, spec := Spec.Cbor, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// `write` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. A sink with no procedure is
// `Bad_Option{"sink"}`. On a refusal or a failed sink the sink may hold a prefix of the item.
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Cbor, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

@(private)
check_cbor_write_opts :: #force_inline proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	if spec > u8(max(Spec)) {
		return tape.Bad_Option{"spec"}
	}
	if opts.format != nil || opts.indent != 0 || opts.tab || opts.ascii || opts.framing != .None || opts.grow_header || len(opts.header) > 0 {
		opt := "format" if opts.format != nil else "header" if len(opts.header) > 0 || opts.grow_header else "indent"
		return tape.Bad_Option{opt}
	}
	return nil
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if err := check_cbor_write_opts(spec, opts); err != nil {
		return {}, err
	}
	target := Spec(spec)
	strict := target != .Cbor
	if text, whole := verbatim_item(doc, target, opts); whole {
		write.put(out, text)
		return doc.present - {.Tag_Number}, out.err
	}
	ordered := target == .Deterministic || target == .Length_First
	is_cbor := read_as_cbor(doc)
	tabular := doc.ext != nil && doc.ext.format != nil
	has_facts := doc.present & {.Tag_Number, .Tag} != {}
	// Plain non-tabular, non-held writes with no tags to emit bypass `write.Tree` completely:
	// unsorted writes stream `doc.nodes` linearly in preorder; sorted writes sort objects in-place on stack.
	if !tabular && !has_facts && .Held not_in doc.flags && (opts.node == tape.ROOT || doc.present == {}) && (is_cbor || doc.format.number != nil) {
		if !ordered && !opts.sort_keys {
			switch {
			case is_cbor && strict:  return write_preorder_plain(out, doc, opts.node, true, true, allocator)
			case is_cbor && !strict: return write_preorder_plain(out, doc, opts.node, false, true, allocator)
			case strict:             return write_preorder_plain(out, doc, opts.node, true, false, allocator)
			case:                    return write_preorder_plain(out, doc, opts.node, false, false, allocator)
			}
		}
		if ordered {
			if is_cbor {
				return write_sorted_plain(out, doc, opts.node, true, true, true, allocator)
			}
			return write_sorted_plain(out, doc, opts.node, true, true, false, allocator)
		}
		switch {
		case is_cbor && strict:  return write_sorted_plain(out, doc, opts.node, true, false, true, allocator)
		case is_cbor && !strict: return write_sorted_plain(out, doc, opts.node, false, false, true, allocator)
		case strict:             return write_sorted_plain(out, doc, opts.node, true, false, false, allocator)
		case:                    return write_sorted_plain(out, doc, opts.node, false, false, false, allocator)
		}
	}
	w: write.Tree
	frames: write.Tree_Frames = ---
	if e := write.tree_start(&w, doc, opts, {.Tag_Number, .Tag}, allocator, frames[:]); e != nil {
		return {}, e
	}
	w.sort_keys, w.length_first, w.no_dups = w.sort_keys || ordered, ordered, ordered
	facts, tables := write.tree_facts(&w), write.tree_tables(&w)
	lost: tape.Facts
	switch {
	case facts && tables: write_steps(out, &w, strict, ordered, is_cbor, &lost, true, true)
	case facts: write_steps(out, &w, strict, ordered, is_cbor, &lost, true, false)
	case tables: write_steps(out, &w, strict, ordered, is_cbor, &lost, false, true)
	case: write_steps(out, &w, strict, ordered, is_cbor, &lost, false, false)
	}
	dropped := write.tree_end(&w) + lost
	if w.err == nil {
		w.err = out.err
	}
	return dropped, w.err
}

// The source of a document read whole from CBOR when its source spec already satisfies `target`: `.Cbor` accepts any
// CBOR spec, any spec accepts itself, and `.Preferred` accepts both deterministic specs. False for partial, tabular,
// held, dropped, subtree, or sorted writes.
@(private)
verbatim_item :: proc "contextless" (doc: ^tape.Document, target: Spec, opts: Write_Options) -> (text: []u8, whole: bool) {
	if !read_as_cbor(doc) || opts.node != tape.ROOT || opts.sort_keys || doc.partial != nil || len(doc.nodes) == 0 {
		return nil, false
	}
	if doc.ext != nil && doc.ext.format != nil {
		return nil, false
	}
	if doc.flags - {.Owns_Src, .Mapped_Nodes} != {} || doc.root_close != u64(len(doc.src)) || doc.nodes[0].role != .Value {
		return nil, false
	}
	src_spec := Spec(doc.format.id - ID)
	if !(target == .Cbor || src_spec == target || (target == .Preferred && src_spec > .Preferred)) {
		return nil, false
	}
	return doc.src, true
}

@(private = "file")
PREORDER_SLOP :: 512

#assert(PREORDER_SLOP <= write.ROOM_MAX)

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

// Writes one scalar node `n` at `j` into register-cached `(buf, p, limit)` (caller guarantees `uintptr(p) <= uintptr(limit)`).
@(private = "file")
write_plain_scalar :: #force_inline proc(
	out: ^write.Out, doc: ^tape.Document, src: [^]u8, j: tape.Node_Index, n: tape.Node,
	buf0, p0, limit0: [^]u8, scratch: ^[]u8, allocator: runtime.Allocator,
	$STRICT, $IS_CBOR: bool,
) -> (buf, p, limit: [^]u8, err: write.Error) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	#partial switch n.kind {
	case .String, .Plain, .Bytes:
		clean := n.spelling & (tape.SPELLING_DECODE | STR_INDEF | tape.SPELLING_LAX) == 0 when IS_CBOR else n.spelling & tape.SPELLING_DECODE == 0
		if intrinsics.expect(clean && int(n.n) <= PREORDER_SLOP - 9, true) {
			when IS_CBOR {
				head := int(head_of_spelling(n.spelling))
				if intrinsics.expect(head > 0 && (!STRICT || head == head_length(n.n)) && n.lo >= u64(head), true) {
					whole := head + int(n.n)
					cbor_copy_small(p, src[n.lo - u64(head):], whole)
					return buf, p[whole:], limit, nil
				}
			}
			hl := cbor_put_head(p, 2 if n.kind == .Bytes else 3, u64(n.n))
			if n.n > 0 {
				cbor_copy_small(p[hl:], src[n.lo:], int(n.n))
			}
			return buf, p[hl + int(n.n):], limit, nil
		}
		out.cursor = int(intrinsics.ptr_sub(p, buf))
		if cerr := preorder_put_text_cold(out, doc, j, n, clean, scratch, allocator); cerr != nil {
			return buf, p, limit, cerr
		}
		if out.err != nil {
			return buf, p, limit, out.err
		}
		buf = out.buf
		p = buf[out.cursor:]
		limit = buf[max(out.size - PREORDER_SLOP, 0):]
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
				write.put(out, span)
			} else {
				put_cbor_folded(out, span, nk)
			}
			if out.err != nil {
				return buf, p, limit, out.err
			}
			buf = out.buf
			p = buf[out.cursor:]
			limit = buf[max(out.size - PREORDER_SLOP, 0):]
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
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				if cerr := preorder_put_wide_number(out, doc, j, num, scratch, allocator); cerr != nil {
					return buf, p, limit, cerr
				}
				if out.err != nil {
					return buf, p, limit, out.err
				}
				buf = out.buf
				p = buf[out.cursor:]
				limit = buf[max(out.size - PREORDER_SLOP, 0):]
			case .Wide:
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				if cerr := preorder_put_wide_number(out, doc, j, num, scratch, allocator); cerr != nil {
					return buf, p, limit, cerr
				}
				if out.err != nil {
					return buf, p, limit, out.err
				}
				buf = out.buf
				p = buf[out.cursor:]
				limit = buf[max(out.size - PREORDER_SLOP, 0):]
			}
		}
	case .Null:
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
	scratch: []u8
	defer if len(scratch) > 0 {
		delete(scratch, allocator)
	}
	dropped := doc.present if root == tape.ROOT else tape.Facts{}

	buf := out.buf
	p := buf[out.cursor:]
	limit := buf[max(out.size - PREORDER_SLOP, 0):]

	for j := root; j < end; j += 1 {
		if intrinsics.expect(uintptr(p) > uintptr(limit), false) {
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			q := write.room(out, PREORDER_SLOP)
			if intrinsics.expect(q == nil, false) {
				return dropped, out.err
			}
			buf = out.buf
			p = q
			limit = buf[max(out.size - PREORDER_SLOP, 0):]
		}
		n := nodes[j]
		#partial switch n.kind {
		case .Array, .Object:
			if intrinsics.expect(n.role == .Key, false) {
				j += tape.Node_Index(n.n) - 1
				continue
			}
			if intrinsics.expect(n.spelling & tape.CONTAINER_PARTIAL != 0, false) {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{j, .Partial}
			}
			count := int(n.spelling & tape.MAX_CHILDREN)
			if intrinsics.expect(count == int(tape.MAX_CHILDREN), false) {
				count = tape.child_count(doc, j, n)
				if count < 0 {
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return dropped, write.Refused{j, .Partial}
				}
			}
			p = p[cbor_put_head(p, 5 if n.kind == .Object else 4, u64(count)):]
		case .String, .Plain, .Bytes, .Number, .Null, .False, .True:
			err: write.Error
			buf, p, limit, err = write_plain_scalar(out, doc, src, j, n, buf, p, limit, &scratch, allocator, STRICT, IS_CBOR)
			if intrinsics.expect(err != nil, false) {
				return dropped, err
			}
		}
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	return dropped, out.err
}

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
	val:    tape.Node_Index,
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

// Sorted/deterministic plain CBOR writer for non-tabular, non-held documents with no kept tags.
// Keeps `(buf, p, limit)` in registers, sorts small objects (`count <= 64`) on the stack with `(len, u64be prefix)`,
// and emits leaf objects directly without pushing frames or heap pair buffers.
@(private)
write_sorted_plain :: proc(out: ^write.Out, doc: ^tape.Document, root: tape.Node_Index, $STRICT, $ORDERED, $IS_CBOR: bool, allocator: runtime.Allocator) -> (tape.Facts, write.Error) #no_bounds_check {
	if err := write.tree_check_root(doc, root); err != nil {
		return {}, err
	}
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	src_len := u64(len(doc.src))
	dropped := doc.present if root == tape.ROOT else tape.Facts{}

	scratch: []u8
	defer if len(scratch) > 0 {
		delete(scratch, allocator)
	}
	pair_buf: [dynamic]Node_Pair
	pair_buf.allocator = allocator
	defer delete(pair_buf)
	key_buf: [dynamic]u8
	key_buf.allocator = allocator
	defer delete(key_buf)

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
			if intrinsics.expect(q == nil, false) {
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
				if kn.kind < .Array {
					err: write.Error
					buf, p, limit, err = write_plain_scalar(out, doc, src, pr.key, kn, buf, p, limit, &scratch, allocator, STRICT, IS_CBOR)
					if intrinsics.expect(err != nil, false) {
						return dropped, err
					}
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
			buf, p, limit, err = write_plain_scalar(out, doc, src, cur_node, n, buf, p, limit, &scratch, allocator, STRICT, IS_CBOR)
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
		p = p[cbor_put_head(p, 5, u64(count)):]
		if count == 0 {
			continue
		}
		if intrinsics.expect(count <= SORT_INLINE_MAX, true) {
			pairs: [SORT_INLINE_MAX]Sort_Pair = ---
			all_clean := true
			all_scalars := true
			k := cur_node + 1
			for idx in 0 ..< count {
				kn := nodes[k]
				val := tape.node_after(doc, k)
				k_clean := (kn.kind == .String || kn.kind == .Plain) && (kn.spelling & (tape.SPELLING_DECODE | STR_INDEF | tape.SPELLING_LAX) == 0 when IS_CBOR else kn.spelling & tape.SPELLING_DECODE == 0)
				if !k_clean {
					all_clean = false
					break
				}
				if nodes[val].kind >= .Array {
					all_scalars = false
				}
				pairs[idx] = {
					prefix = key_prefix_u64(src, kn.lo, kn.n, src_len),
					lo     = kn.lo,
					len    = kn.n,
					key    = k,
					val    = val,
				}
				k = tape.node_after(doc, val)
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
				if all_scalars {
					for idx in 0 ..< count {
						pr := pairs[idx]
						if buf, p, limit, ok = ensure_room(out, buf, p, limit); !ok {
							return dropped, out.err
						}
						kn := nodes[pr.key]
						err: write.Error
						buf, p, limit, err = write_plain_scalar(out, doc, src, pr.key, kn, buf, p, limit, &scratch, allocator, STRICT, IS_CBOR)
						if intrinsics.expect(err != nil, false) {
							return dropped, err
						}
						if buf, p, limit, ok = ensure_room(out, buf, p, limit); !ok {
							return dropped, out.err
						}
						vn := nodes[pr.val]
						buf, p, limit, err = write_plain_scalar(out, doc, src, pr.val, vn, buf, p, limit, &scratch, allocator, STRICT, IS_CBOR)
						if intrinsics.expect(err != nil, false) {
							return dropped, err
						}
					}
					continue
				}
				lo_p := u32(len(pair_buf))
				if rerr := reserve(&pair_buf, len(pair_buf) + count); rerr != nil {
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return dropped, rerr
				}
				for idx in 0 ..< count {
					append(&pair_buf, Node_Pair{key = pairs[idx].key, val = pairs[idx].val})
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
		lo_p, hi_p, cerr := sort_object_cold(doc, cur_node, count, ORDERED, &pair_buf, &key_buf, &scratch, allocator)
		if cerr != nil {
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			return dropped, cerr
		}
		if depth == len(frames) {
			if err := grow_sorted_frames(&frames, &heap_frames, depth); err != nil {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, err
			}
		}
		frames[depth] = {is_obj = true, pairs_lo = lo_p, pairs_at = lo_p, pairs_hi = hi_p}
		depth += 1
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
sort_object_cold :: #force_no_inline proc(
	doc: ^tape.Document, obj: tape.Node_Index, count: int, $ORDERED: bool,
	pair_buf: ^[dynamic]Node_Pair, key_buf: ^[dynamic]u8, scratch: ^[]u8, allocator: runtime.Allocator,
) -> (lo_p, hi_p: u32, err: write.Error) {
	Cold_Entry :: struct {
		key:    tape.Node_Index,
		val:    tape.Node_Index,
		name:   string,
		buf_lo: int,
		buf_n:  int,
	}
	entries, aerr := make([]Cold_Entry, count, allocator)
	if aerr != nil {
		return 0, 0, aerr
	}
	defer delete(entries, allocator)
	clear(key_buf)
	has_buf := false
	nodes := doc.nodes
	k := obj + 1
	for idx in 0 ..< count {
		val := tape.node_after(doc, k)
		kn := nodes[k]
		if kn.kind > .Plain {
			entries[idx] = {key = k, val = val, buf_lo = -1}
		} else {
			need := tape.text_room(doc, k)
			if need < 0 {
				return 0, 0, write.Refused{k, .No_Spelling}
			}
			if need > len(scratch^) {
				nbuf, serr := make([]u8, max(need, len(scratch^) * 2, 256), allocator)
				if serr != nil || len(nbuf) < need {
					return 0, 0, serr if serr != nil else runtime.Allocator_Error.Out_Of_Memory
				}
				delete(scratch^, allocator)
				scratch^ = nbuf
			}
			s, ok := tape.node_text(doc, k, scratch^)
			if !ok {
				return 0, 0, write.Refused{k, .No_Spelling}
			}
			in_scr := len(scratch^) > 0 && uintptr(raw_data(s)) >= uintptr(raw_data(scratch^)) && uintptr(raw_data(s)) < uintptr(raw_data(scratch^)) + uintptr(len(scratch^))
			if in_scr {
				blo := len(key_buf)
				if _, berr := append(key_buf, s); berr != nil {
					return 0, 0, berr
				}
				entries[idx] = {key = k, val = val, buf_lo = blo, buf_n = len(s)}
				has_buf = true
			} else {
				entries[idx] = {key = k, val = val, name = s, buf_lo = -1}
			}
		}
		k = tape.node_after(doc, val)
	}
	if has_buf {
		for &e in entries {
			if e.buf_lo >= 0 {
				e.name = string(key_buf[e.buf_lo:][:e.buf_n])
			}
		}
	}
	when ORDERED {
		slice.stable_sort_by(entries, proc(a, b: Cold_Entry) -> bool {
			if len(a.name) != len(b.name) {
				return len(a.name) < len(b.name)
			}
			return a.name < b.name
		})
		prev := -1
		for e, idx in entries {
			if nodes[e.key].kind > .Plain {
				continue
			}
			if prev >= 0 && e.name == entries[prev].name {
				return 0, 0, write.Refused{e.key, .No_Spelling}
			}
			prev = idx
		}
		for e in entries {
			if nodes[e.key].kind != .String && nodes[e.key].kind != .Plain {
				return 0, 0, write.Refused{e.key, .No_Spelling}
			}
		}
	} else {
		slice.stable_sort_by(entries, proc(a, b: Cold_Entry) -> bool {
			return a.name < b.name
		})
	}
	lo_p = u32(len(pair_buf))
	if rerr := reserve(pair_buf, len(pair_buf) + count); rerr != nil {
		return 0, 0, rerr
	}
	for e in entries {
		append(pair_buf, Node_Pair{key = e.key, val = e.val})
	}
	return lo_p, lo_p + u32(count), nil
}

@(private = "file", cold)
preorder_put_text_cold :: #force_no_inline proc(out: ^write.Out, doc: ^tape.Document, at: tape.Node_Index, n: tape.Node, clean: bool, scratch: ^[]u8, allocator: runtime.Allocator) -> write.Error {
	major := u8(2) if n.kind == .Bytes else u8(3)
	if clean {
		put_head(out, major, u64(n.n))
		write.put(out, doc.src[n.lo:][:n.n])
		return nil
	}
	need := tape.text_room(doc, at)
	if need < 0 {
		return write.Refused{at, .No_Spelling}
	}
	if need > len(scratch^) {
		if allocator.procedure == nil {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		nbuf, aerr := make([]u8, max(need, len(scratch^) * 2, 256), allocator)
		if aerr != nil || len(nbuf) < need || raw_data(nbuf) == nil {
			return aerr if aerr != nil else runtime.Allocator_Error.Out_Of_Memory
		}
		if len(scratch^) > 0 {
			delete(scratch^, allocator)
		}
		scratch^ = nbuf
	}
	s, ok := tape.node_text(doc, at, scratch^)
	if !ok {
		return write.Refused{at, .No_Spelling}
	}
	put_head(out, major, u64(len(s)))
	write.put(out, transmute([]u8)s)
	return nil
}

@(private = "file", cold)
preorder_put_wide_number :: #force_no_inline proc(out: ^write.Out, doc: ^tape.Document, at: tape.Node_Index, num: Number, scratch: ^[]u8, allocator: runtime.Allocator) -> write.Error {
	buf: [write.NUMBER_ROOM]u8
	need := tape.text_room(doc, at)
	text: string
	spelled := false
	if need >= 0 && need <= len(buf) {
		text, spelled = tape.node_text(doc, at, buf[:])
	} else if need > 0 {
		if need > len(scratch^) {
			if allocator.procedure == nil {
				return runtime.Allocator_Error.Out_Of_Memory
			}
			nbuf, aerr := make([]u8, max(need, len(scratch^) * 2, 256), allocator)
			if aerr != nil || len(nbuf) < need || raw_data(nbuf) == nil {
				return aerr if aerr != nil else runtime.Allocator_Error.Out_Of_Memory
			}
			if len(scratch^) > 0 {
				delete(scratch^, allocator)
			}
			scratch^ = nbuf
		}
		text, spelled = tape.node_text(doc, at, scratch^)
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

@(private)
write_steps :: proc(out: ^write.Out, w: ^write.Tree, strict, ordered, is_cbor: bool, lost: ^tape.Facts, $FACTS, $TABLES: bool) {
	for {
		s := write.tree_next(w, FACTS, TABLES)
		if s.kind == .Done {
			return
		}
		if s.kind == .Close {
			continue
		}
		when TABLES {
			if s.cell {
				k, ok := write.step_key_text(w, s)
				if !ok {
					return
				}
				put_head(out, 3, u64(len(k)))
				write.put(out, transmute([]u8)k)
			}
		}
		if s.key != tape.NO_NODE {
			if ordered && w.nodes[s.key].kind != .String && w.nodes[s.key].kind != .Plain {
				w.err = write.Refused{s.key, .No_Spelling}
				return
			}
			if !put_scalar(out, w, s.key, strict) {
				return
			}
		}
		when FACTS {
			put_node_tags(out, w, s, strict, is_cbor, lost)
		}
		if s.kind == .Open {
			node := w.nodes[s.node]
			count := write.tree_open_count(w, s.node, node)
			if count < 0 {
				w.err = write.Refused{s.node, .Partial}
				return
			}
			put_head(out, 5 if node.kind == .Object else 4, u64(count))
		} else if !put_scalar(out, w, s.node, strict) {
			return
		}
	}
}

// Writes the tags of node `s`: spelled dates (`.Dates`), `.Tag_Number` facts (via `tape.fact_number`), and text `.Tag`
// facts CBOR spells. Under `strict` on a CBOR-read folded number (tags 2..5), the innermost `.Tag_Number` is skipped
// because `put_cbor_folded` writes its preferred tag or collapses it to an integer. Records dropped kinds in `lost`.
@(private)
put_node_tags :: proc(out: ^write.Out, w: ^write.Tree, s: write.Step, strict, is_cbor: bool, lost: ^tape.Facts) {
	doc := w.doc
	d := tape.date_kind(doc, s.node)
	if d == .None && len(s.facts) == 0 {
		return
	}
	text: string
	have_text := false
	node_text_lazy :: #force_inline proc(w: ^write.Tree, at: tape.Node_Index, text: ^string, have: ^bool) -> string {
		if !have^ {
			have^ = true
			if w.nodes[at].kind <= .Plain && w.nodes[at].kind != .Null {
				text^, _ = write.text_of(w, at)
			}
		}
		return text^
	}
	if d != .None {
		if tt, ok := text_tag_of(tape.DATE_NAMES[d]); ok {
			tarr := [1]Text_Tag{tt}
			if put_text_tags(out, tarr[:], node_text_lazy(w, s.node, &text, &have_text)) < 1 {
				lost^ += {.Tag}
			}
		} else {
			lost^ += {.Tag}
		}
	}
	skip := -1
	if is_cbor && strict && is_cbor_folded(w.nodes[s.node]) {
		for i := len(s.facts) - 1; i >= 0; i -= 1 {
			if s.facts[i].kind == .Tag_Number {
				skip = i
				break
			}
		}
	}
	for f, i in s.facts {
		#partial switch f.kind {
		case .Tag_Number:
			if i == skip {
				continue
			}
			num, ok := tape.fact_number(doc, f)
			if !ok {
				lost^ += {.Tag_Number}
				continue
			}
			switch num.kind {
			case .Int:
				if i64(num.bits) < 0 {
					lost^ += {.Tag_Number}
				} else {
					put_head(out, 6, num.bits)
				}
			case .Uint:
				put_head(out, 6, num.bits)
			case .Float, .Wide:
				lost^ += {.Tag_Number}
			}
		case .Tag:
			if f.n == 0 {
				continue
			}
			if tt, ok := text_tag_of(string(tape.span_bytes(doc, f.lo, f.n))); ok {
				tarr := [1]Text_Tag{tt}
				if put_text_tags(out, tarr[:], node_text_lazy(w, s.node, &text, &have_text)) < 1 {
					lost^ += {.Tag}
				}
			} else {
				lost^ += {.Tag}
			}
		}
	}
}

// Whether CBOR number node `t` is a tag-folded number (bignum, decimal fraction or bigfloat).
@(private)
is_cbor_folded :: #force_inline proc "contextless" (t: tape.Node) -> bool {
	if t.kind != .Number || t.n == 0 {
		return false
	}
	switch t.spelling & tape.NUMBER_KIND {
	case NUMBER_BIG, NUMBER_BIG_NEGATIVE, NUMBER_DECIMAL, NUMBER_BIGFLOAT:
		return true
	}
	return false
}

// Writes the head of major type `major` with argument `arg`, in as few bytes as hold it.
@(private)
put_head :: #force_inline proc(out: ^write.Out, major: u8, arg: u64) #no_bounds_check {
	if p := write.room(out, 9); p != nil {
		out.cursor += cbor_put_head(p, major, arg)
	}
}

// Writes the scalar at node `at`. False with `w.err` set when it has no spelling or memory is refused.
@(private)
put_scalar :: proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, strict: bool) -> bool {
	t := w.nodes[at]
	#partial switch t.kind {
	case .Null:
		write.put_byte(out, 0xF6)
	case .False:
		write.put_byte(out, 0xF4)
	case .True:
		write.put_byte(out, 0xF5)
	case .Number:
		return put_number(out, w, at, t, strict)
	case .Bytes, .String, .Plain:
		s, ok := write.text_of(w, at)
		if !ok {
			return false
		}
		put_head(out, 2 if t.kind == .Bytes else 3, u64(len(s)))
		write.put(out, transmute([]u8)s)
	}
	return true
}

// Re-encodes a CBOR bignum payload `span` (definite or indefinite byte string) into preferred form: an integer head if
// its stripped magnitude fits 64 bits, else tag 2/3 with a definite byte string with no leading zero bytes.
@(private)
put_cbor_bignum :: proc(out: ^write.Out, span: []u8, negative: bool) {
	r := string_run(span)
	total := 0
	arg: u64
	for chunk in text_next(&r) {
		for b in chunk {
			if total == 0 && b == 0 {
				continue
			}
			if total < 8 {
				arg = arg << 8 | u64(b)
			}
			total += 1
		}
	}
	if total <= 8 {
		put_head(out, 1 if negative else 0, arg)
		return
	}
	put_head(out, 6, 3 if negative else 2)
	put_head(out, 2, u64(total))
	r2 := string_run(span)
	started := false
	for chunk in text_next(&r2) {
		if started {
			write.put(out, chunk)
			continue
		}
		for b, i in chunk {
			if b != 0 {
				started = true
				write.put(out, chunk[i:])
				break
			}
		}
	}
}

// Re-encodes a CBOR folded number (bignum, decimal fraction or bigfloat) in preferred definite form.
@(private)
put_cbor_folded :: proc(out: ^write.Out, span: []u8, kind: u16) {
	switch kind {
	case NUMBER_BIG, NUMBER_BIG_NEGATIVE:
		put_cbor_bignum(out, span, kind == NUMBER_BIG_NEGATIVE)
	case NUMBER_DECIMAL, NUMBER_BIGFLOAT:
		put_head(out, 6, 5 if kind == NUMBER_BIGFLOAT else 4)
		write.put_byte(out, 0x82)
		pos := array_body(span)
		emajor, earg, ehl := head_of(span[pos:])
		put_head(out, emajor, earg)
		m := span[pos + ehl:]
		if m[0] >> 5 <= 1 {
			mmajor, marg, _ := head_of(m)
			put_head(out, mmajor, marg)
		} else {
			_, mtag, mhl := head_of(m)
			put_cbor_bignum(out, m[mhl:], mtag == 3)
		}
	}
}

@(private)
put_number :: proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, t: tape.Node, strict: bool) -> bool {
	if read_as_cbor(w.doc) && t.n > 0 {
		span := tape.span_bytes(w.doc, t.lo, t.n)
		nk := t.spelling & tape.NUMBER_KIND
		switch nk {
		case NUMBER_INT:
			if len(span) == 1 || !strict {
				write.put(out, span)
			} else {
				major, arg := cbor_int_head(raw_data(span), u32(len(span)))
				put_head(out, major, arg)
			}
			return true
		case NUMBER_FLOAT:
			put_float(out, transmute(f64)float_bits(span))
			return true
		case NUMBER_BIG, NUMBER_BIG_NEGATIVE, NUMBER_DECIMAL, NUMBER_BIGFLOAT:
			if !strict {
				write.put(out, span)
			} else {
				put_cbor_folded(out, span, nk)
			}
			return true
		}
	}
	n, ok := tape.node_number(w.doc, at)
	if ok {
		switch n.kind {
		case .Int:
			if i64(n.bits) < 0 {
				put_head(out, 1, ~n.bits)
			} else {
				put_head(out, 0, n.bits)
			}
			return true
		case .Uint:
			put_head(out, 0, n.bits)
			return true
		case .Float:
			// A whole number past 64 bits (>= 19 decimal digits) reads as the nearest float, and is written by its text.
			if t.n >= 19 {
				buf: [write.NUMBER_ROOM]u8
				if text, spelled := write.number_text(w, at, &buf); spelled && is_integer_text(text) && put_bignum(out, text) {
					return true
				}
			}
			put_float(out, transmute(f64)n.bits)
			return true
		case .Wide:
		}
	}
	buf: [write.NUMBER_ROOM]u8
	text, spelled := write.number_text(w, at, &buf)
	if spelled && is_integer_text(text) && put_bignum(out, text) {
		return true
	}
	if w.err == nil {
		w.err = write.Refused{at, .No_Spelling}
	}
	return false
}

// Writes the integer `text` (an optional minus sign and digits) as a bignum, tag 2 or 3 and its magnitude as a byte
// string. False for any other text, and for a magnitude past 4096 digits.
@(private)
put_bignum :: proc(out: ^write.Out, text: string) -> bool {
	negative := len(text) > 0 && text[0] == '-'
	digits := text[1:] if negative else text
	if len(digits) == 0 || len(digits) > 4096 {
		return false
	}
	// Base 10^9 limbs, most significant first, the first group padded with zeros on its left.
	limbs: [457]u32
	n := (len(digits) + 8) / 9
	lead := n * 9 - len(digits)
	for c, i in transmute([]u8)digits {
		if c < '0' || c > '9' {
			return false
		}
		g := (i + lead) / 9
		limbs[g] = limbs[g] * 10 + u32(c - '0')
	}
	// The magnitude of -n is n - 1 in the encoding of tag 3.
	if negative {
		for i := n - 1; i >= 0; i -= 1 {
			if limbs[i] == 0 {
				limbs[i] = 999_999_999
			} else {
				limbs[i] -= 1
				break
			}
		}
	}
	// Divide by 256 until nothing is left, the remainders the bytes from the least significant.
	bytes: [1792]u8
	k := 0
	for {
		zero := true
		carry := u64(0)
		for i in 0 ..< n {
			cur := carry * 1_000_000_000 + u64(limbs[i])
			limbs[i] = u32(cur / 256)
			carry = cur % 256
			zero &&= limbs[i] == 0
		}
		bytes[k] = u8(carry)
		k += 1
		if zero {
			break
		}
	}
	// A magnitude that fits 64 bits is an integer head, as the preferred form has it.
	if k <= 8 {
		arg := u64(0)
		for i := k - 1; i >= 0; i -= 1 {
			arg = arg << 8 | u64(bytes[i])
		}
		put_head(out, 1 if negative else 0, arg)
		return true
	}
	put_head(out, 6, 3 if negative else 2)
	put_head(out, 2, u64(k))
	for i := k - 1; i >= 0; i -= 1 {
		write.put_byte(out, bytes[i])
	}
	return true
}

// Writes `f` as the narrowest float that holds it: binary16, binary32 or binary64, and a NaN as `f97e00`.
@(private)
put_float :: #force_inline proc(out: ^write.Out, f: f64) #no_bounds_check {
	if p := write.room(out, 9); p != nil {
		out.cursor += cbor_put_f64(p, f)
	}
}

// Whether `text` is an optional minus sign and digits alone.
@(private)
is_integer_text :: proc "contextless" (text: string) -> bool {
	for c, i in transmute([]u8)text {
		if (c < '0' || c > '9') && !(c == '-' && i == 0) {
			return false
		}
	}
	return len(text) > 0
}

// Whether `doc` was read from CBOR, so its tag facts and number bytes are CBOR heads.
@(private)
read_as_cbor :: #force_inline proc "contextless" (doc: ^tape.Document) -> bool {
	return doc.format.id >= ID && doc.format.id < ID + tape.Format_Id(len(Spec))
}
