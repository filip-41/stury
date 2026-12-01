package msgpack

import "base:intrinsics"
import "base:runtime"
import "core:encoding/endian"
import "core:io"
import "core:math"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// MessagePack encoder: writes a `tape.Document` (from MessagePack or any other format) under `.Msgpack` or `.Compact`,
// converting timestamps (`"datetime"` / CBOR tag 0 & 1 / `ext -1`), binaries (`.Bytes`), and `ext` facts.

Write_Options :: write.Options
Write_Error :: write.Error
Token_Kind :: write.Token_Kind
Record_Framing :: write.Record_Framing
Refused :: write.Refused
Refusal :: write.Refusal

// Writes value `opts.node` of `doc` as MessagePack of `spec` in a buffer from `allocator`.
write :: proc(doc: ^tape.Document, spec := Spec.Msgpack, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// Writes value `opts.node` of `doc` into `sink` as MessagePack of `spec`.
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Msgpack, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

@(private)
check_write_opts :: #force_inline proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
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
	if err := check_write_opts(spec, opts); err != nil {
		return {}, err
	}
	strict := Spec(spec) == .Compact
	if !strict || doc.format == as(.Compact) {
		if text, whole := verbatim_item(doc, opts); whole {
			write.put(out, text)
			return doc.present - {.Tag, .Tag_Number}, out.err
		}
	}
	is_msgpack := read_as_msgpack(doc)
	tabular := doc.ext != nil && doc.ext.format != nil
	has_facts := doc.present & {.Tag, .Tag_Number} != {}
	if !opts.sort_keys && !tabular && .Held not_in doc.flags && (opts.node == tape.ROOT || doc.present == {}) && (is_msgpack || (doc.format != nil && doc.format.number != nil)) {
		if is_msgpack {
			if has_facts {
				return write_preorder_plain(out, doc, opts.node, strict, true, true, allocator)
			}
			return write_preorder_plain(out, doc, opts.node, strict, true, false, allocator)
		}
		if !has_facts {
			return write_preorder_plain(out, doc, opts.node, strict, false, false, allocator)
		}
	}
	w: write.Tree
	frames: write.Tree_Frames = ---
	if e := write.tree_start(&w, doc, opts, {.Tag, .Tag_Number}, allocator, frames[:]); e != nil {
		return {}, e
	}
	facts, tables := write.tree_facts(&w), write.tree_tables(&w)
	lost: tape.Facts
	switch {
	case facts && tables: write_steps(out, &w, strict, is_msgpack, &lost, true, true)
	case facts: write_steps(out, &w, strict, is_msgpack, &lost, true, false)
	case tables: write_steps(out, &w, strict, is_msgpack, &lost, false, true)
	case: write_steps(out, &w, strict, is_msgpack, &lost, false, false)
	}
	dropped := write.tree_end(&w) + lost
	if w.err == nil {
		w.err = out.err
	}
	return dropped, w.err
}

@(private)
verbatim_item :: proc "contextless" (doc: ^tape.Document, opts: Write_Options) -> (text: []u8, whole: bool) {
	if !read_as_msgpack(doc) || opts.node != tape.ROOT || opts.sort_keys || doc.partial != nil || len(doc.nodes) == 0 {
		return nil, false
	}
	if doc.ext != nil && doc.ext.format != nil {
		return nil, false
	}
	if doc.flags - {.Owns_Src, .Mapped_Nodes, .Dates} != {} || doc.root_close == 0 || doc.root_close != u64(len(doc.src)) || doc.nodes[0].role != .Value {
		return nil, false
	}
	return doc.src, true
}

@(private = "file")
PREORDER_SLOP :: 512

#assert(PREORDER_SLOP <= write.ROOM_MAX)

@(private)
MP_V :: #simd[16]u8

// Loads `n` (`0 < n < 16`) bytes strictly within `src[:n]` and zero-pads remaining lanes. Little-endian only.
@(private, require_results)
mp_short_block :: #force_inline proc "contextless" (src: [^]u8, n: int) -> MP_V #no_bounds_check {
	when ODIN_ENDIAN != .Little {
		#panic("mp_short_block requires little-endian")
	}
	low, high := u64(0), u64(0)
	switch {
	case n > 8:
		low = u64(intrinsics.unaligned_load((^u64le)(src)))
		high = u64(intrinsics.unaligned_load((^u64le)(src[n - 8:]))) >> (8 * u64(16 - n))
	case n == 8:
		low = u64(intrinsics.unaligned_load((^u64le)(src)))
	case n >= 4:
		low = u64(intrinsics.unaligned_load((^u32le)(src))) | u64(intrinsics.unaligned_load((^u32le)(src[n - 4:]))) << (8 * u64(n - 4))
	case n > 0:
		mid := n / 2
		low = u64(src[0]) | u64(src[mid]) << (8 * u64(mid)) | u64(src[n - 1]) << (8 * u64(n - 1))
	}
	return transmute(MP_V)[2]u64{low, high}
}

// Copies `n` (`0 < n <= 64`) bytes from `src` to `dst` inline. Caller guarantees `>= max(n, 16)` writable bytes at `dst`.
@(private = "file")
preorder_copy_short :: #force_inline proc "contextless" (dst, src: [^]u8, n: int) #no_bounds_check {
	when !kernel.NO_SIMD && ODIN_ENDIAN == .Little {
		if n < 16 {
			if v, _, ok := kernel.head16(src, n); ok {
				kernel.store16(dst, v)
				return
			}
			kernel.store16(dst, mp_short_block(src, n))
			return
		}
		if n <= 32 {
			v0 := kernel.load16(src)
			v1 := kernel.load16(src[n - 16:])
			kernel.store16(dst, v0)
			kernel.store16(dst[n - 16:], v1)
			return
		}
		v0 := kernel.load16(src)
		v1 := kernel.load16(src[16:])
		v2 := kernel.load16(src[n - 32:])
		v3 := kernel.load16(src[n - 16:])
		kernel.store16(dst, v0)
		kernel.store16(dst[16:], v1)
		kernel.store16(dst[n - 32:], v2)
		kernel.store16(dst[n - 16:], v3)
		return
	}
	intrinsics.mem_copy_non_overlapping(dst, src, n)
}

@(private = "file")
str_head_len :: #force_inline proc "contextless" (n: u32) -> int {
	switch {
	case n <= 31:
		return 1
	case n <= 0xff:
		return 2
	case n <= 0xffff:
		return 3
	}
	return 5
}

@(private = "file")
bin_head_len :: #force_inline proc "contextless" (n: u32) -> int {
	switch {
	case n <= 0xff:
		return 2
	case n <= 0xffff:
		return 3
	}
	return 5
}

// Flat preorder MessagePack writer for unsorted, non-tabular, non-held documents.
// Keeps `(buf, p, limit)` in registers and avoids `write.Tree` frame push/pop and `.Close` steps.
@(private)
write_preorder_plain :: proc(out: ^write.Out, doc: ^tape.Document, root: tape.Node_Index, strict: bool, $IS_MSGPACK, $HAS_FACTS: bool, allocator: runtime.Allocator) -> (tape.Facts, write.Error) #no_bounds_check {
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
	dropped := (doc.present - {.Tag, .Tag_Number}) if root == tape.ROOT else tape.Facts{}
	when IS_MSGPACK {
		can_copy := !strict || doc.format == as(.Compact)
	}
	when HAS_FACTS {
		facts := doc.facts
		fact_idx := 0
		next_fact_node := facts[0].node if len(facts) > 0 else max(tape.Node_Index)
	}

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
		when HAS_FACTS {
			if intrinsics.expect(j >= next_fact_node, false) {
				for fact_idx < len(facts) && facts[fact_idx].node < j {
					dropped += {facts[fact_idx].kind} & {.Tag, .Tag_Number}
					fact_idx += 1
				}
				lo_f := fact_idx
				for fact_idx < len(facts) && facts[fact_idx].node == j {
					fact_idx += 1
				}
				next_fact_node = facts[fact_idx].node if fact_idx < len(facts) else max(tape.Node_Index)
				if fact_idx > lo_f {
					if n.role == .Key || n.kind >= .Array {
						for f in facts[lo_f:fact_idx] {
							if f.kind == .Tag || f.kind == .Tag_Number {
								dropped += {f.kind}
							}
						}
					} else {
						handled: bool
						err: write.Error
						buf, p, limit, handled, err = preorder_put_mp_facts(out, doc, buf, p, limit, j, n, facts[lo_f:fact_idx], can_copy, &dropped)
						if err != nil {
							return dropped, err
						}
						if handled {
							continue
						}
					}
				}
			}
		}
		#partial switch n.kind {
		case .String, .Plain:
			clean := n.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX) == 0 when IS_MSGPACK else n.spelling & tape.SPELLING_DECODE == 0
			if intrinsics.expect(clean && int(n.n) <= PREORDER_SLOP - 5, true) {
				when IS_MSGPACK {
					head := int(head_of_spelling(n.spelling))
					if intrinsics.expect(head > 0 && (can_copy || head == str_head_len(n.n)) && n.lo >= u64(head), true) {
						whole := head + int(n.n)
						if whole <= 64 {
							preorder_copy_short(p, src[n.lo - u64(head):], whole)
						} else {
							intrinsics.mem_copy_non_overlapping(p, src[n.lo - u64(head):], whole)
						}
						p = p[whole:]
						continue
					}
				}
				hl := encode_str_head(p, n.n)
				if n.n > 0 {
					if int(n.n) <= 64 {
						preorder_copy_short(p[hl:], src[n.lo:], int(n.n))
					} else {
						intrinsics.mem_copy_non_overlapping(p[hl:], src[n.lo:], int(n.n))
					}
				}
				p = p[hl + int(n.n):]
				continue
			}
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			if err := preorder_put_text_cold(out, doc, j, n, clean, false, &scratch, allocator); err != nil {
				return dropped, err
			}
			if out.err != nil {
				return dropped, out.err
			}
			buf = out.buf
			p = buf[out.cursor:]
			limit = buf[max(out.size - PREORDER_SLOP, 0):]
		case .Bytes:
			clean := true when IS_MSGPACK else (n.role == .Key || n.spelling & tape.SPELLING_DECODE == 0)
			if intrinsics.expect(clean && int(n.n) <= PREORDER_SLOP - 5, true) {
				when IS_MSGPACK {
					head := int(head_of_spelling(n.spelling))
					if intrinsics.expect(head > 0 && (can_copy || head == bin_head_len(n.n)) && n.lo >= u64(head), true) {
						whole := head + int(n.n)
						if whole <= 64 {
							preorder_copy_short(p, src[n.lo - u64(head):], whole)
						} else {
							intrinsics.mem_copy_non_overlapping(p, src[n.lo - u64(head):], whole)
						}
						p = p[whole:]
						continue
					}
				}
				hl := encode_bin_head(p, n.n)
				if n.n > 0 {
					if int(n.n) <= 64 {
						preorder_copy_short(p[hl:], src[n.lo:], int(n.n))
					} else {
						intrinsics.mem_copy_non_overlapping(p[hl:], src[n.lo:], int(n.n))
					}
				}
				p = p[hl + int(n.n):]
				continue
			}
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			if err := preorder_put_text_cold(out, doc, j, n, clean, true, &scratch, allocator); err != nil {
				return dropped, err
			}
			if out.err != nil {
				return dropped, out.err
			}
			buf = out.buf
			p = buf[out.cursor:]
			limit = buf[max(out.size - PREORDER_SLOP, 0):]
		case .Number:
			when IS_MSGPACK {
				if can_copy {
					if n.n == 1 {
						p[0] = src[n.lo]
						p = p[1:]
					} else {
						intrinsics.mem_copy_non_overlapping(p, src[n.lo:], int(n.n))
						p = p[n.n:]
					}
					continue
				}
				if n.spelling & tape.NUMBER_KIND == NUMBER_INT {
					if n.n == 1 {
						p[0] = src[n.lo]
						p = p[1:]
					} else {
						num := integer_value(doc.src[n.lo:][:n.n])
						if num.kind == .Int {
							p = p[encode_i64(p, i64(num.bits)):]
						} else {
							p = p[encode_u64(p, num.bits):]
						}
					}
					continue
				}
				if intrinsics.expect(n.role == .Key, false) {
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return dropped, write.Refused{j, .No_Spelling}
				}
				if n.n == 5 {
					intrinsics.mem_copy_non_overlapping(p, src[n.lo:], 5)
					p = p[5:]
				} else {
					bits := u64(intrinsics.unaligned_load((^u64be)(src[n.lo + 1:])))
					p = p[encode_float_bits(p, bits):]
				}
			} else {
				num := doc.format.number(doc.src, n)
				switch num.kind {
				case .Int:
					p = p[encode_i64(p, i64(num.bits)):]
				case .Uint:
					p = p[encode_u64(p, num.bits):]
				case .Float:
					if intrinsics.expect(n.role == .Key, false) {
						out.cursor = int(intrinsics.ptr_sub(p, buf))
						return dropped, write.Refused{j, .No_Spelling}
					}
					p = p[encode_float_bits(p, num.bits):]
				case .Wide:
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return dropped, write.Refused{j, .No_Spelling}
				}
			}
		case .Array, .Object:
			if intrinsics.expect(n.role == .Key, false) {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{j, .No_Spelling}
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
			if intrinsics.expect(u64(count) > u64(max(u32)), false) {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{j, .No_Spelling}
			}
			p = p[encode_container_head(p, n.kind == .Object, u32(count)):]
		case .Null:
			if intrinsics.expect(n.role == .Key, false) {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{j, .No_Spelling}
			}
			p[0] = 0xc0
			p = p[1:]
		case .False:
			if intrinsics.expect(n.role == .Key, false) {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{j, .No_Spelling}
			}
			p[0] = 0xc2
			p = p[1:]
		case .True:
			if intrinsics.expect(n.role == .Key, false) {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{j, .No_Spelling}
			}
			p[0] = 0xc3
			p = p[1:]
		}
	}
	when HAS_FACTS {
		for fact_idx < len(facts) && facts[fact_idx].node < end {
			dropped += {facts[fact_idx].kind} & {.Tag, .Tag_Number}
			fact_idx += 1
		}
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	return dropped, out.err
}

@(private = "file")
preorder_put_mp_facts :: #force_inline proc(
	out: ^write.Out, doc: ^tape.Document,
	buf0, p0, limit0: [^]u8,
	j: tape.Node_Index, n: tape.Node, node_facts: []tape.Fact,
	can_copy: bool, dropped: ^tape.Facts,
) -> (buf, p, limit: [^]u8, handled: bool, err: write.Error) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	tag_fact: tape.Fact
	has_tag := false
	for f in node_facts {
		if f.kind == .Tag_Number {
			tag_fact = f
			has_tag = true
		} else if f.kind == .Tag {
			dropped^ += {.Tag}
		}
	}
	if !has_tag {
		return buf, p, limit, false, nil
	}
	num, nok := tape.fact_number(doc, tag_fact)
	if !nok || num.kind != .Int {
		out.cursor = int(intrinsics.ptr_sub(p, buf))
		return buf, p, limit, true, write.Refused{j, .No_Spelling}
	}
	ext_val := i64(num.bits)
	if ext_val < -128 || ext_val > 127 {
		out.cursor = int(intrinsics.ptr_sub(p, buf))
		return buf, p, limit, true, write.Refused{j, .No_Spelling}
	}
	ext_type := i8(ext_val)
	payload := tape.span_bytes(doc, n.lo, n.n)
	if ext_type == -1 {
		if can_copy && tag_fact.n > 0 {
			total := int(tag_fact.n) + int(n.n)
			if intrinsics.expect(total <= 64 && tag_fact.lo + u64(tag_fact.n) == n.lo, true) {
				preorder_copy_short(p, raw_data(doc.src)[tag_fact.lo:], total)
				return buf, p[total:], limit, true, nil
			}
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			write.put(out, tape.span_bytes(doc, tag_fact.lo, tag_fact.n))
			write.put(out, payload)
			if out.err != nil {
				return buf, p, limit, true, out.err
			}
			return out.buf, out.buf[out.cursor:], out.buf[max(out.size - PREORDER_SLOP, 0):], true, nil
		}
		sec, nsec, ts_ok := timestamp_decode(payload)
		if !ts_ok {
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			return buf, p, limit, true, write.Refused{j, .No_Spelling}
		}
		total, _ := encode_timestamp(p, sec, nsec)
		return buf, p[total:], limit, true, nil
	}
	if can_copy && tag_fact.n > 0 {
		total := int(tag_fact.n) + int(n.n)
		if total <= PREORDER_SLOP && tag_fact.lo + u64(tag_fact.n) == n.lo {
			if total <= 64 {
				preorder_copy_short(p, raw_data(doc.src)[tag_fact.lo:], total)
			} else {
				intrinsics.mem_copy_non_overlapping(p, raw_data(doc.src)[tag_fact.lo:], total)
			}
			return buf, p[total:], limit, true, nil
		}
		out.cursor = int(intrinsics.ptr_sub(p, buf))
		write.put(out, tape.span_bytes(doc, tag_fact.lo, tag_fact.n))
		write.put(out, payload)
		if out.err != nil {
			return buf, p, limit, true, out.err
		}
		return out.buf, out.buf[out.cursor:], out.buf[max(out.size - PREORDER_SLOP, 0):], true, nil
	}
	if int(n.n) <= PREORDER_SLOP - 6 {
		hl := encode_ext_head(p, ext_type, n.n)
		if n.n > 0 {
			if int(n.n) <= 64 {
				preorder_copy_short(p[hl:], raw_data(payload), int(n.n))
			} else {
				intrinsics.mem_copy_non_overlapping(p[hl:], raw_data(payload), int(n.n))
			}
		}
		return buf, p[hl + int(n.n):], limit, true, nil
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	put_ext(out, ext_type, payload)
	if out.err != nil {
		return buf, p, limit, true, out.err
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - PREORDER_SLOP, 0):], true, nil
}

@(private = "file", cold)
preorder_put_text_cold :: #force_no_inline proc(out: ^write.Out, doc: ^tape.Document, at: tape.Node_Index, n: tape.Node, clean, is_bytes: bool, scratch: ^[]u8, allocator: runtime.Allocator) -> write.Error {
	if clean {
		if is_bytes {
			put_bin_head(out, n.n)
		} else {
			put_str_head(out, n.n)
		}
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
	if !ok || u64(len(s)) > u64(max(u32)) {
		return write.Refused{at, .No_Spelling}
	}
	if is_bytes {
		put_bin_head(out, u32(len(s)))
	} else {
		put_str_head(out, u32(len(s)))
	}
	write.put(out, transmute([]u8)s)
	return nil
}

@(private)
read_as_msgpack :: #force_inline proc "contextless" (doc: ^tape.Document) -> bool {
	return doc.format != nil && doc.format.id >= ID && doc.format.id < ID + tape.Format_Id(len(Spec))
}

@(private)
write_steps :: proc(out: ^write.Out, w: ^write.Tree, strict, is_msgpack: bool, lost: ^tape.Facts, $FACTS, $TABLES: bool) {
	for {
		s := write.tree_next(w, FACTS, TABLES)
		if w.err != nil {
			return
		}
		if s.kind == .Done {
			return
		}
		if s.kind == .Close {
			continue
		}
		when TABLES {
			if s.cell {
				if !put_cell_key(out, w) {
					return
				}
			}
		}
		if s.key != tape.NO_NODE {
			if !put_key(out, w, s.key, strict, is_msgpack) {
				return
			}
		}
		if s.kind == .Open {
			when FACTS {
				for f in s.facts {
					if f.kind == .Tag || f.kind == .Tag_Number {
						lost^ += {f.kind}
					}
				}
				if tape.date_kind(w.doc, s.node) != .None {
					lost^ += {.Tag}
				}
			}
			node := w.nodes[s.node]
			count := write.tree_open_count(w, s.node, node)
			if count < 0 {
				w.err = write.Refused{s.node, .Partial}
				return
			}
			if u64(count) > u64(max(u32)) {
				w.err = write.Refused{s.node, .No_Spelling}
				return
			}
			put_container_head(out, node.kind == .Object, u32(count))
			continue
		}
		when FACTS {
			handled, ok := try_put_tagged_scalar(out, w, s, strict, is_msgpack, lost)
			if !ok {
				return
			}
			if handled {
				continue
			}
		}
		if !put_scalar(out, w, s.node, strict, is_msgpack) {
			return
		}
	}
}

@(private)
try_put_tagged_scalar :: proc(out: ^write.Out, w: ^write.Tree, s: write.Step, strict, is_msgpack: bool, lost: ^tape.Facts) -> (handled, ok: bool) {
	doc := w.doc
	t := w.nodes[s.node]
	if is_msgpack {
		tag_fact: tape.Fact
		has_tag := false
		for f in s.facts {
			if f.kind == .Tag_Number {
				tag_fact = f
				has_tag = true
			} else if f.kind == .Tag {
				lost^ += {.Tag}
			}
		}
		if !has_tag {
			return false, true
		}
		num, nok := tape.fact_number(doc, tag_fact)
		if !nok || num.kind != .Int {
			w.err = write.Refused{s.node, .No_Spelling}
			return true, false
		}
		ext_val := i64(num.bits)
		if ext_val < -128 || ext_val > 127 {
			w.err = write.Refused{s.node, .No_Spelling}
			return true, false
		}
		ext_type := i8(ext_val)
		payload := tape.span_bytes(doc, t.lo, t.n)
		if ext_type == -1 {
			if !strict && tag_fact.n > 0 {
				write.put(out, tape.span_bytes(doc, tag_fact.lo, tag_fact.n))
				write.put(out, payload)
			} else {
				sec, nsec, ts_ok := timestamp_decode(payload)
				if !ts_ok {
					w.err = write.Refused{s.node, .No_Spelling}
					return true, false
				}
				put_timestamp(out, sec, nsec)
			}
			return true, true
		}
		if !strict && tag_fact.n > 0 {
			write.put(out, tape.span_bytes(doc, tag_fact.lo, tag_fact.n))
			write.put(out, payload)
		} else {
			put_ext(out, ext_type, payload)
		}
		return true, true
	}

	// Foreign document tags: convert date-time tags (`tape.date_kind` / `"datetime"` / `"!!timestamp"` / numeric tag 0 & 1) to Timestamp `ext -1`.
	is_dt_tag := false
	is_dt_num := false
	epoch_num := false
	unknown: tape.Facts
	if dk := tape.date_kind(doc, s.node); dk != .None {
		if dk == .Datetime {
			is_dt_tag = true
		} else {
			unknown += {.Tag}
		}
	}
	for f in s.facts {
		#partial switch f.kind {
		case .Tag_Number:
			if num, fok := tape.fact_number(doc, f); fok && (num.kind == .Uint || num.kind == .Int) {
				if num.bits == 0 {
					is_dt_num = true
					continue
				}
				if num.bits == 1 {
					epoch_num = true
					continue
				}
			}
			unknown += {.Tag_Number}
		case .Tag:
			if f.n == 0 {
				continue
			}
			name := string(tape.span_bytes(doc, f.lo, f.n))
			if name == "datetime" || name == "!!timestamp" {
				is_dt_tag = true
			} else {
				unknown += {.Tag}
			}
		}
	}
	if epoch_num && t.kind == .Number {
		if n, nok := tape.node_number(doc, s.node); nok {
			if sec, nsec, eok := epoch_to_timestamp(n); eok {
				if is_dt_tag {
					unknown += {.Tag}
				}
				lost^ += unknown
				put_timestamp(out, sec, nsec)
				return true, true
			}
		}
		unknown += {.Tag_Number}
	}
	if (is_dt_tag || is_dt_num) && (t.kind == .String || t.kind == .Plain) {
		if text, tok := write.text_of(w, s.node); tok {
			if sec, nsec, ts_ok := spell.date_time_utc(text); ts_ok {
				if epoch_num {
					unknown += {.Tag_Number}
				}
				lost^ += unknown
				put_timestamp(out, sec, nsec)
				return true, true
			}
		} else {
			return true, false
		}
		if is_dt_tag {
			unknown += {.Tag}
		}
		if is_dt_num {
			unknown += {.Tag_Number}
		}
	} else {
		if is_dt_tag {
			unknown += {.Tag}
		}
		if is_dt_num || epoch_num {
			unknown += {.Tag_Number}
		}
	}
	lost^ += unknown
	return false, true
}

@(private)
put_cell_key :: proc(out: ^write.Out, w: ^write.Tree) -> bool {
	s, ok := write.text_of_token(w, w.cell)
	if !ok {
		return false
	}
	if u64(len(s)) > u64(max(u32)) {
		at := write.tree_parent(w)
		w.err = write.Refused{at, .No_Spelling}
		return false
	}
	put_str_head(out, u32(len(s)))
	write.put(out, transmute([]u8)s)
	return true
}

@(private)
put_key :: proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, strict, is_msgpack: bool) -> bool {
	t := w.nodes[at]
	#partial switch t.kind {
	case .Number:
		if is_msgpack && !strict {
			write.put(out, tape.span_bytes(w.doc, t.lo, t.n))
			return true
		}
		n, ok := tape.node_number(w.doc, at)
		if !ok {
			if w.err == nil {
				w.err = write.Refused{at, .No_Spelling}
			}
			return false
		}
		#partial switch n.kind {
		case .Int:
			put_i64(out, i64(n.bits))
			return true
		case .Uint:
			put_u64(out, n.bits)
			return true
		case:
			w.err = write.Refused{at, .No_Spelling}
			return false
		}
	case .Bytes, .String, .Plain:
		return put_scalar(out, w, at, strict, is_msgpack)
	case:
		w.err = write.Refused{at, .No_Spelling}
		return false
	}
}

@(private)
put_scalar :: proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, strict, is_msgpack: bool) -> bool {
	t := w.nodes[at]
	#partial switch t.kind {
	case .Null:
		write.put_byte(out, 0xc0)
	case .False:
		write.put_byte(out, 0xc2)
	case .True:
		write.put_byte(out, 0xc3)
	case .Number:
		return put_number(out, w, at, t, strict, is_msgpack)
	case .Bytes:
		// Read raw binary payload directly so `.Bytes` map keys (whose `decode` emits base64) preserve raw bytes;
		// foreign chunked binary values (`SPELLING_DECODE`) decode through `write.text_of`.
		raw: []u8
		if t.role == .Value && !is_msgpack && t.spelling & tape.SPELLING_DECODE != 0 {
			s, ok := write.text_of(w, at)
			if !ok {
				return false
			}
			raw = transmute([]u8)s
		} else {
			raw = tape.span_bytes(w.doc, t.lo, t.n)
		}
		if u64(len(raw)) > u64(max(u32)) {
			w.err = write.Refused{at, .No_Spelling}
			return false
		}
		put_bin_head(out, u32(len(raw)))
		write.put(out, raw)
	case .String, .Plain:
		s, ok := write.text_of(w, at)
		if !ok {
			return false
		}
		if u64(len(s)) > u64(max(u32)) {
			w.err = write.Refused{at, .No_Spelling}
			return false
		}
		put_str_head(out, u32(len(s)))
		write.put(out, transmute([]u8)s)
	case:
		w.err = write.Refused{at, .No_Spelling}
		return false
	}
	return true
}

@(private)
put_number :: proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, t: tape.Node, strict, is_msgpack: bool) -> bool {
	if is_msgpack && !strict {
		write.put(out, tape.span_bytes(w.doc, t.lo, t.n))
		return true
	}
	n, ok := tape.node_number(w.doc, at)
	if !ok {
		if w.err == nil {
			w.err = write.Refused{at, .No_Spelling}
		}
		return false
	}
	#partial switch n.kind {
	case .Int:
		put_i64(out, i64(n.bits))
		return true
	case .Uint:
		put_u64(out, n.bits)
		return true
	case .Float:
		put_float_bits(out, n.bits)
		return true
	case .Wide:
		if w.err == nil {
			w.err = write.Refused{at, .No_Spelling}
		}
		return false
	}
	if w.err == nil {
		w.err = write.Refused{at, .No_Spelling}
	}
	return false
}

// Encodes `i64` in canonical shortest MessagePack encoding into `p` (at least 9 bytes) and returns bytes written.
@(private)
encode_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> int #no_bounds_check {
	if v >= 0 {
		return encode_u64(p, u64(v))
	}
	if v >= -32 {
		p[0] = u8(i8(v))
		return 1
	}
	switch {
	case v >= -128:
		p[0], p[1] = 0xd0, u8(i8(v))
		return 2
	case v >= -32768:
		p[0] = 0xd1
		endian.unchecked_put_u16be(p[1:3], u16(i16(v)))
		return 3
	case v >= -2_147_483_648:
		p[0] = 0xd2
		endian.unchecked_put_u32be(p[1:5], u32(i32(v)))
		return 5
	case:
		p[0] = 0xd3
		endian.unchecked_put_u64be(p[1:9], u64(v))
		return 9
	}
}

// Encodes `u64` in canonical shortest MessagePack encoding into `p` (at least 9 bytes) and returns bytes written.
@(private)
encode_u64 :: #force_inline proc "contextless" (p: [^]u8, v: u64) -> int #no_bounds_check {
	switch {
	case v <= 0x7f:
		p[0] = u8(v)
		return 1
	case v <= 0xff:
		p[0], p[1] = 0xcc, u8(v)
		return 2
	case v <= 0xffff:
		p[0] = 0xcd
		endian.unchecked_put_u16be(p[1:3], u16(v))
		return 3
	case v <= 0xffff_ffff:
		p[0] = 0xce
		endian.unchecked_put_u32be(p[1:5], u32(v))
		return 5
	case:
		p[0] = 0xcf
		endian.unchecked_put_u64be(p[1:9], v)
		return 9
	}
}

// Encodes IEEE binary64 bits in canonical shortest float32 (`0xca`) or float64 (`0xcb`) into `p` (at least 9 bytes).
@(private)
encode_float_bits :: #force_inline proc "contextless" (p: [^]u8, bits: u64) -> int #no_bounds_check {
	s := f32(transmute(f64)bits)
	if transmute(u64)f64(s) == bits {
		p[0] = 0xca
		endian.unchecked_put_u32be(p[1:5], transmute(u32)s)
		return 5
	}
	if intrinsics.expect((bits >> 52) & 0x7ff == 0x7ff && bits & 0x1fff_ffff == 0, false) {
		p[0] = 0xca
		sign := u32(bits >> 32) & 0x8000_0000
		sbits := sign | 0x7f80_0000 | u32((bits & 0xf_ffff_ffff_ffff) >> 29)
		endian.unchecked_put_u32be(p[1:5], sbits)
		return 5
	}
	p[0] = 0xcb
	endian.unchecked_put_u64be(p[1:9], bits)
	return 9
}

@(private)
encode_str_head :: #force_inline proc "contextless" (p: [^]u8, n: u32) -> int #no_bounds_check {
	switch {
	case n <= 31:
		p[0] = 0xa0 | u8(n)
		return 1
	case n <= 0xff:
		p[0], p[1] = 0xd9, u8(n)
		return 2
	case n <= 0xffff:
		p[0] = 0xda
		endian.unchecked_put_u16be(p[1:3], u16(n))
		return 3
	case:
		p[0] = 0xdb
		endian.unchecked_put_u32be(p[1:5], n)
		return 5
	}
}

@(private)
encode_bin_head :: #force_inline proc "contextless" (p: [^]u8, n: u32) -> int #no_bounds_check {
	switch {
	case n <= 0xff:
		p[0], p[1] = 0xc4, u8(n)
		return 2
	case n <= 0xffff:
		p[0] = 0xc5
		endian.unchecked_put_u16be(p[1:3], u16(n))
		return 3
	case:
		p[0] = 0xc6
		endian.unchecked_put_u32be(p[1:5], n)
		return 5
	}
}

@(private)
encode_container_head :: #force_inline proc "contextless" (p: [^]u8, object: bool, count: u32) -> int #no_bounds_check {
	switch {
	case count <= 15:
		p[0] = (0x80 if object else 0x90) | u8(count)
		return 1
	case count <= 0xffff:
		p[0] = 0xde if object else 0xdc
		endian.unchecked_put_u16be(p[1:3], u16(count))
		return 3
	case:
		p[0] = 0xdf if object else 0xdd
		endian.unchecked_put_u32be(p[1:5], count)
		return 5
	}
}

@(private)
encode_ext_head :: #force_inline proc "contextless" (p: [^]u8, ext_type: i8, n: u32) -> int #no_bounds_check {
	switch n {
	case 1:
		p[0], p[1] = 0xd4, u8(ext_type)
		return 2
	case 2:
		p[0], p[1] = 0xd5, u8(ext_type)
		return 2
	case 4:
		p[0], p[1] = 0xd6, u8(ext_type)
		return 2
	case 8:
		p[0], p[1] = 0xd7, u8(ext_type)
		return 2
	case 16:
		p[0], p[1] = 0xd8, u8(ext_type)
		return 2
	case:
		switch {
		case n <= 0xff:
			p[0], p[1], p[2] = 0xc7, u8(n), u8(ext_type)
			return 3
		case n <= 0xffff:
			p[0] = 0xc8
			endian.unchecked_put_u16be(p[1:3], u16(n))
			p[3] = u8(ext_type)
			return 4
		case:
			p[0] = 0xc9
			endian.unchecked_put_u32be(p[1:5], n)
			p[5] = u8(ext_type)
			return 6
		}
	}
}

@(private)
encode_timestamp :: #force_inline proc "contextless" (p: [^]u8, sec: i64, nsec: u32) -> (total, head_len: int) #no_bounds_check {
	if nsec == 0 && sec >= 0 && sec <= 0xFFFF_FFFF {
		p[0], p[1] = 0xd6, 0xff
		endian.unchecked_put_u32be(p[2:6], u32(sec))
		return 6, 2
	}
	if sec >= 0 && sec <= 0x3_FFFF_FFFF {
		p[0], p[1] = 0xd7, 0xff
		endian.unchecked_put_u64be(p[2:10], (u64(nsec) << 34) | u64(sec))
		return 10, 2
	}
	p[0], p[1], p[2] = 0xc7, 12, 0xff
	endian.unchecked_put_u32be(p[3:7], nsec)
	endian.unchecked_put_u64be(p[7:15], u64(sec))
	return 15, 3
}

@(private)
put_i64 :: #force_inline proc(out: ^write.Out, v: i64) { if p := write.room(out, 9); p != nil { out.cursor += encode_i64(p, v) } }

@(private)
put_u64 :: #force_inline proc(out: ^write.Out, v: u64) { if p := write.room(out, 9); p != nil { out.cursor += encode_u64(p, v) } }

@(private)
put_float_bits :: #force_inline proc(out: ^write.Out, bits: u64) { if p := write.room(out, 9); p != nil { out.cursor += encode_float_bits(p, bits) } }

@(private)
put_str_head :: #force_inline proc(out: ^write.Out, n: u32) { if p := write.room(out, 5); p != nil { out.cursor += encode_str_head(p, n) } }

@(private)
put_bin_head :: #force_inline proc(out: ^write.Out, n: u32) { if p := write.room(out, 5); p != nil { out.cursor += encode_bin_head(p, n) } }

@(private)
put_container_head :: #force_inline proc(out: ^write.Out, object: bool, count: u32) { if p := write.room(out, 5); p != nil { out.cursor += encode_container_head(p, object, count) } }

@(private)
put_ext_head :: #force_inline proc(out: ^write.Out, ext_type: i8, n: u32) { if p := write.room(out, 6); p != nil { out.cursor += encode_ext_head(p, ext_type, n) } }

@(private)
put_ext :: proc(out: ^write.Out, ext_type: i8, payload: []u8) {
	put_ext_head(out, ext_type, u32(len(payload)))
	write.put(out, payload)
}

@(private)
put_timestamp :: #force_inline proc(out: ^write.Out, sec: i64, nsec: u32) {
	if p := write.room(out, 15); p != nil {
		total, _ := encode_timestamp(p, sec, nsec)
		out.cursor += total
	}
}

@(private)
epoch_to_timestamp :: proc "contextless" (n: spell.Number) -> (sec: i64, nsec: u32, ok: bool) {
	#partial switch n.kind {
	case .Int:
		return i64(n.bits), 0, true
	case .Uint:
		if n.bits <= u64(max(i64)) {
			return i64(n.bits), 0, true
		}
		return 0, 0, false
	case .Float:
		f := transmute(f64)n.bits
		if math.is_nan(f) || math.is_inf(f) || f < f64(min(i64)) || f >= f64(max(i64)) {
			return 0, 0, false
		}
		whole := math.floor(f)
		frac := f - whole
		ns := i64(math.round(frac * 1e9))
		s := i64(whole)
		if ns >= 1_000_000_000 {
			s += 1
			ns -= 1_000_000_000
		} else if ns < 0 {
			s -= 1
			ns += 1_000_000_000
		}
		return s, u32(ns), true
	}
	return 0, 0, false
}
