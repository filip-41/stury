// `binary` is unused when `kernel.NO_SIMD` is true, where `preorder_copy_short` falls back to scalar copy.
#+vet !unused-imports
package msgpack

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/binary"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Flat preorder MessagePack document writer for unsorted, non-tabular, non-held documents.
// Keeps `(buf, p, limit)` in registers and avoids `write.Tree` frame push/pop and `.Close` steps.

@(private = "file")
PREORDER_SLOP :: 512

#assert(PREORDER_SLOP <= write.ROOM_MAX)

// Copies `n` (`0 < n <= 64`) bytes from `src` to `dst` inline. Caller guarantees `>= max(n, 16)` writable bytes at `dst`.
@(private = "file")
preorder_copy_short :: #force_inline proc "contextless" (dst, src: [^]u8, n: int) #no_bounds_check {
	when !kernel.NO_SIMD && ODIN_ENDIAN == .Little {
		if n < 16 {
			if v, _, ok := kernel.head16(src, n); ok {
				kernel.store16(dst, v)
				return
			}
			kernel.store16(dst, binary.short_block(src, n))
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

@(private = "file")
preorder_copy :: #force_inline proc "contextless" (dst, src: [^]u8, n: int) #no_bounds_check {
	if n <= 64 {
		preorder_copy_short(dst, src, n)
	} else {
		intrinsics.mem_copy_non_overlapping(dst, src, n)
	}
}

@(private = "file")
preorder_put_span :: #force_inline proc(
	out: ^write.Out, doc: ^tape.Document, src: [^]u8, j: tape.Node_Index, n: tape.Node,
	clean, can_copy: bool, buf0, p0, limit0: [^]u8, scratch: ^[dynamic]u8,
	$IS_MSGPACK, $IS_BYTES: bool,
) -> (buf, p, limit: [^]u8, err: write.Error) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	if intrinsics.expect(clean && int(n.n) <= PREORDER_SLOP - 5, true) {
		when IS_MSGPACK {
			head := int(head_of_spelling(n.spelling))
			expected := bin_head_len(n.n) when IS_BYTES else str_head_len(n.n)
			if intrinsics.expect(head > 0 && (can_copy || head == expected) && n.lo >= u64(head), true) {
				whole := head + int(n.n)
				preorder_copy(p, src[n.lo - u64(head):], whole)
				return buf, p[whole:], limit, nil
			}
		} else {
			_ = can_copy
		}
		hl := encode_bin_head(p, n.n) when IS_BYTES else encode_str_head(p, n.n)
		if n.n > 0 {
			preorder_copy(p[hl:], src[n.lo:], int(n.n))
		}
		return buf, p[hl + int(n.n):], limit, nil
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	if cerr := preorder_put_text_cold(out, doc, j, n, clean, IS_BYTES, scratch); cerr != nil {
		return buf, p, limit, cerr
	}
	if out.err != nil {
		return buf, p, limit, out.err
	}
	nb := out.buf
	return nb, nb[out.cursor:], nb[max(out.size - PREORDER_SLOP, 0):], nil
}

@(private = "file")
json_number_inline :: #force_inline proc "contextless" (doc: ^tape.Document, src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	lo, hi := t.lo, t.lo + u64(t.n)
	int_digits, frac_digits := tape.number_digits(t.spelling)
	if t.spelling & (tape.NUMBER_KIND | ~u16(0x1FF)) == 0 {
		if num, ok := spell.number_int(src, lo, hi, int_digits); ok {
			return num
		}
		return json_number_cold(doc, t)
	}
	if intrinsics.expect(t.spelling & tape.NUMBER_KIND != 0, false) {
		return json_number_cold(doc, t)
	}
	if t.spelling & tape.NUMBER_EXP != 0 {
		return spell.number_exponent(src, lo, hi, int_digits, frac_digits)
	}
	return spell.number_fraction(src, lo, hi, int_digits, frac_digits)
}

@(private = "file", cold)
json_number_cold :: #force_no_inline proc "contextless" (doc: ^tape.Document, t: tape.Node) -> spell.Number {
	return doc.format.number(doc.src, t)
}

@(private)
write_preorder_plain :: proc(out: ^write.Out, doc: ^tape.Document, root: tape.Node_Index, strict: bool, $IS_MSGPACK, $HAS_FACTS, $JSON_NUMBERS: bool, allocator: runtime.Allocator) -> (tape.Facts, write.Error) #no_bounds_check {
	if err := write.tree_check_root(doc, root); err != nil {
		return {}, err
	}
	end := tape.node_after(doc, root)
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	scratch: [dynamic]u8
	scratch.allocator = allocator
	defer if cap(scratch) > 0 {
		delete(scratch)
	}
	dropped := (doc.present - {.Tag, .Tag_Number}) if root == tape.ROOT else tape.Facts{}
	can_copy := (!strict || doc.format == as(.Compact)) when IS_MSGPACK else false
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
			err: write.Error
			buf, p, limit, err = preorder_put_span(out, doc, src, j, n, clean, can_copy, buf, p, limit, &scratch, IS_MSGPACK, false)
			if intrinsics.expect(err != nil, false) {
				return dropped, err
			}
		case .Bytes:
			clean := true when IS_MSGPACK else (n.role == .Key || n.spelling & tape.SPELLING_DECODE == 0)
			err: write.Error
			buf, p, limit, err = preorder_put_span(out, doc, src, j, n, clean, can_copy, buf, p, limit, &scratch, IS_MSGPACK, true)
			if intrinsics.expect(err != nil, false) {
				return dropped, err
			}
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
				num := json_number_inline(doc, doc.src, n) when JSON_NUMBERS else doc.format.number(doc.src, n)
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
		case .Null, .False, .True:
			if intrinsics.expect(n.role == .Key, false) {
				out.cursor = int(intrinsics.ptr_sub(p, buf))
				return dropped, write.Refused{j, .No_Spelling}
			}
			p[0] = 0xc0 if n.kind == .Null else 0xc2 if n.kind == .False else 0xc3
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

@(private)
mp_ext_fact :: #force_inline proc(doc: ^tape.Document, j: tape.Node_Index, node_facts: []tape.Fact, dropped: ^tape.Facts) -> (tag_fact: tape.Fact, ext_type: i8, found: bool, err: write.Error) {
	for f in node_facts {
		if f.kind == .Tag_Number {
			tag_fact = f
			found = true
		} else if f.kind == .Tag {
			dropped^ += {.Tag}
		}
	}
	if !found {
		return {}, 0, false, nil
	}
	num, nok := tape.fact_number(doc, tag_fact)
	if !nok || num.kind != .Int {
		return {}, 0, true, write.Refused{j, .No_Spelling}
	}
	ext_val := i64(num.bits)
	if ext_val < -128 || ext_val > 127 {
		return {}, 0, true, write.Refused{j, .No_Spelling}
	}
	return tag_fact, i8(ext_val), true, nil
}

@(private)
put_mp_ext_out :: proc(out: ^write.Out, doc: ^tape.Document, j: tape.Node_Index, n: tape.Node, tag_fact: tape.Fact, ext_type: i8, can_copy: bool) -> write.Error {
	payload := tape.span_bytes(doc, n.lo, n.n)
	if can_copy && tag_fact.n > 0 {
		write.put(out, tape.span_bytes(doc, tag_fact.lo, tag_fact.n))
		write.put(out, payload)
		return out.err
	}
	if ext_type == -1 {
		sec, nsec, ts_ok := timestamp_decode(payload)
		if !ts_ok {
			return write.Refused{j, .No_Spelling}
		}
		put_timestamp(out, sec, nsec)
		return out.err
	}
	put_ext(out, ext_type, payload)
	return out.err
}

@(private = "file")
preorder_put_mp_facts :: #force_inline proc(
	out: ^write.Out, doc: ^tape.Document,
	buf0, p0, limit0: [^]u8,
	j: tape.Node_Index, n: tape.Node, node_facts: []tape.Fact,
	can_copy: bool, dropped: ^tape.Facts,
) -> (buf, p, limit: [^]u8, handled: bool, err: write.Error) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	tag_fact, ext_type, found, ferr := mp_ext_fact(doc, j, node_facts, dropped)
	if !found {
		return buf, p, limit, false, nil
	}
	if ferr != nil {
		out.cursor = int(intrinsics.ptr_sub(p, buf))
		return buf, p, limit, true, ferr
	}
	payload := tape.span_bytes(doc, n.lo, n.n)
	if can_copy && tag_fact.n > 0 {
		total := int(tag_fact.n) + int(n.n)
		if intrinsics.expect(total <= PREORDER_SLOP && tag_fact.lo + u64(tag_fact.n) == n.lo, true) {
			preorder_copy(p, raw_data(doc.src)[tag_fact.lo:], total)
			return buf, p[total:], limit, true, nil
		}
	} else if ext_type == -1 {
		sec, nsec, ts_ok := timestamp_decode(payload)
		if !ts_ok {
			out.cursor = int(intrinsics.ptr_sub(p, buf))
			return buf, p, limit, true, write.Refused{j, .No_Spelling}
		}
		total, _ := encode_timestamp(p, sec, nsec)
		return buf, p[total:], limit, true, nil
	} else if int(n.n) <= PREORDER_SLOP - 6 {
		hl := encode_ext_head(p, ext_type, n.n)
		if n.n > 0 {
			preorder_copy(p[hl:], raw_data(payload), int(n.n))
		}
		return buf, p[hl + int(n.n):], limit, true, nil
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	if perr := put_mp_ext_out(out, doc, j, n, tag_fact, ext_type, can_copy); perr != nil {
		return buf, p, limit, true, perr
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - PREORDER_SLOP, 0):], true, nil
}

@(private = "file", cold)
preorder_put_text_cold :: #force_no_inline proc(out: ^write.Out, doc: ^tape.Document, at: tape.Node_Index, n: tape.Node, clean, is_bytes: bool, scratch: ^[dynamic]u8) -> write.Error {
	if clean {
		if is_bytes {
			put_bin_head(out, n.n)
		} else {
			put_str_head(out, n.n)
		}
		write.put(out, doc.src[n.lo:][:n.n])
		return nil
	}
	s, st := tape.decode_text_into(doc, at, scratch)
	if st == .Out_Of_Memory {
		return .Out_Of_Memory
	}
	if st != .Ok || u64(len(s)) > u64(max(u32)) {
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
