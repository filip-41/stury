package ini

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Register-hoisted `(buf, p, limit)` fast emitter for native un-held, un-sorted, un-indented,
// comment-free INI documents. Emits clean plain strings, unescaped quoted strings, numbers,
// and booleans directly via `mem_copy_non_overlapping`, with zero per-section heap allocations.

@(private = "file")
WRITE_SLOP :: ops_write.FAST_WRITE_SLOP

@(private = "file")
key_starts_with_bom :: #force_inline proc "contextless" (src: [^]u8, kn: ^tape.Node) -> bool #no_bounds_check {
	if intrinsics.expect(kn.spelling & tape.SPELLING_ASCII != 0, true) {
		return false
	}
	return spell.bom_length(src[kn.lo:][:kn.n]) > 0
}

@(private = "file", cold)
put_entry_slow :: #force_no_inline proc(
	out: ^ops_write.Out,
	oom: [^]u8,
	doc: ^tape.Document,
	nodes: [^]tape.Node,
	key, val: tape.Node_Index,
	styled: bool,
	dec_buf: ^[]u8,
	allocator: runtime.Allocator,
	buf0, p0, limit0: [^]u8,
) -> (buf, p, limit: [^]u8, err: Write_Error) #no_bounds_check {
	ops_write.fast_buf_sync(out, buf0, p0)
	kn := &nodes[key]
	vn := &nodes[val]
	ops_write.put(out, doc.src[kn.lo:][:kn.n])

	switch vn.kind {
	case .True:
		ops_write.put_str(out, " = true\n")
	case .False:
		ops_write.put_str(out, " = false\n")
	case .Number:
		raw := string(doc.src[vn.lo:][:vn.n])
		if raw == "-0" {
			raw = "0"
		}
		ops_write.put_str(out, " = ")
		ops_write.put_str(out, raw)
		ops_write.put_byte(out, '\n')
	case .String, .Plain:
		stxt: string
		if vn.spelling & tape.SPELLING_DECODE == 0 {
			stxt = string(doc.src[vn.lo:][:vn.n])
		} else {
			need := int(vn.n)
			if len(dec_buf^) < need {
				nb, aerr := make([]u8, max(need, len(dec_buf^) * 2, 256), allocator)
				if aerr != nil || len(nb) < need {
					delete(nb, allocator)
					return buf0, p0, limit0, aerr if aerr != nil else runtime.Allocator_Error.Out_Of_Memory
				}
				delete(dec_buf^, allocator)
				dec_buf^ = nb
			}
			ok: bool
			stxt, ok = text_decoded(doc.src, vn^, dec_buf^, nil)
			if !ok {
				return buf0, p0, limit0, Refused{val, .No_Spelling}
			}
		}
		st := tape.style(doc, val) if styled else tape.Style.None
		write_ini_string_styled(out, stxt, st, false)
		ops_write.put_byte(out, '\n')
	case .Null, .Bytes, .Array, .Object, .End:
		return buf0, p0, limit0, Refused{val, .No_Spelling}
	}

	buf, p, limit = ops_write.fast_buf_reload(out, oom)
	return buf, p, limit, out.err
}

@(private = "file")
copy_kv :: #force_inline proc "contextless" (p: [^]u8, src: [^]u8, kn: ^tape.Node, val: [^]u8, vlen: int) -> [^]u8 #no_bounds_check {
	klen := int(kn.n)
	intrinsics.mem_copy_non_overlapping(p, src[kn.lo:], klen)
	q := p[klen:]
	q[0], q[1], q[2] = ' ', '=', ' '
	q = q[3:]
	intrinsics.mem_copy_non_overlapping(q, val, vlen)
	q[vlen] = '\n'
	return q[vlen + 1:]
}

@(private = "file")
put_entry_fast :: #force_inline proc(
	out: ^ops_write.Out,
	oom: [^]u8,
	doc: ^tape.Document,
	nodes: [^]tape.Node,
	src: [^]u8,
	key, val: tape.Node_Index,
	styled: bool,
	dec_buf: ^[]u8,
	allocator: runtime.Allocator,
	buf0, p0, limit0: [^]u8,
) -> (buf, p, limit: [^]u8, err: Write_Error) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = ops_write.fast_buf_grow(out, oom, buf, p, WRITE_SLOP)
		if out.err != nil {
			return buf, p, limit, out.err
		}
	}
	kn := &nodes[key]
	vn := &nodes[val]
	if intrinsics.expect(kn.n <= 200, true) {
		vkind := vn.kind
		if vkind == .String {
			vsp := vn.spelling
			if intrinsics.expect((vsp & SPELLING_CLEAN_PLAIN) != 0 && vn.n <= 240, true) {
				return buf, copy_kv(p, src, kn, src[vn.lo:], int(vn.n)), limit, nil
			}
			// Preserve unescaped `'...'` / `"..."` verbatim when `.Style` is present,
			// except double-quoted strings containing literal `\t` (which `write_double_quoted` escapes).
			if styled && (vsp & (tape.SPELLING_QUOTED | tape.SPELLING_DECODE)) == tape.SPELLING_QUOTED && vn.n <= 238 {
				has_dq_tab := false
				if src[vn.lo - 1] == '"' {
					for i in 0 ..< int(vn.n) {
						if src[vn.lo + u64(i)] == '\t' {
							has_dq_tab = true
							break
						}
					}
				}
				if !has_dq_tab {
					return buf, copy_kv(p, src, kn, src[vn.lo - 1:], int(vn.n) + 2), limit, nil
				}
			}
			if vn.n == 0 && (vsp & tape.SPELLING_QUOTED) == 0 {
				klen := int(kn.n)
				intrinsics.mem_copy_non_overlapping(p, src[kn.lo:], klen)
				p = p[klen:]
				p[0], p[1], p[2] = ' ', '=', '\n'
				return buf, p[3:], limit, nil
			}
		} else if vkind == .Number {
			if intrinsics.expect(vn.n <= 240 && !(vn.n == 2 && src[vn.lo] == '-' && src[vn.lo + 1] == '0'), true) {
				return buf, copy_kv(p, src, kn, src[vn.lo:], int(vn.n)), limit, nil
			}
		} else if vkind == .True {
			klen := int(kn.n)
			intrinsics.mem_copy_non_overlapping(p, src[kn.lo:], klen)
			p = p[klen:]
			p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7] = ' ', '=', ' ', 't', 'r', 'u', 'e', '\n'
			return buf, p[8:], limit, nil
		} else if vkind == .False {
			klen := int(kn.n)
			intrinsics.mem_copy_non_overlapping(p, src[kn.lo:], klen)
			p = p[klen:]
			p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7], p[8] = ' ', '=', ' ', 'f', 'a', 'l', 's', 'e', '\n'
			return buf, p[9:], limit, nil
		}
	}
	return put_entry_slow(out, oom, doc, nodes, key, val, styled, dec_buf, allocator, buf, p, limit)
}

// Precondition: caller (`write_out`) verified `doc` is a native un-held, un-sorted, un-indented,
// comment-free `.Ini` document whose `root` is a non-partial `.Object` with only held fact kinds.
@(private)
write_ini_fast :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	root: tape.Node_Index,
	styled: bool,
	allocator: runtime.Allocator,
) -> (tape.Facts, Write_Error) #no_bounds_check {
	oom_buf: [WRITE_SLOP]u8 = ---
	oom := &oom_buf[0]
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	buf, p, limit := ops_write.fast_buf_reload(out, oom)

	dec_buf: []u8
	defer delete(dec_buf, allocator)

	root_end := tape.node_after(doc, root)
	wrote := false

	// Phase 1: Global scalar entries (in native INI, all global scalars precede `[section]` objects).
	k := root + 1
	for k < root_end {
		val := k + 1
		if nodes[val].kind == .Object {
			break
		}
		if key_starts_with_bom(src, &nodes[k]) {
			return {}, Refused{k, .No_Spelling}
		}
		err: Write_Error
		buf, p, limit, err = put_entry_fast(out, oom, doc, nodes, src, k, val, styled, &dec_buf, allocator, buf, p, limit)
		if err != nil {
			return {}, err
		}
		wrote = true
		k = val + 1
	}

	// Phase 2: `[section]` objects (section names are unique and disjoint from global keys by parse invariant).
	for k < root_end {
		sec_key := k
		sec_val := sec_key + 1
		sn := &nodes[sec_val]
		if sn.kind != .Object {
			return {}, Refused{sec_val, .No_Spelling}
		}
		if sn.spelling & tape.CONTAINER_PARTIAL != 0 {
			return {}, Refused{sec_val, .Partial}
		}
		sec_end := tape.node_after(doc, sec_val)
		k = sec_end

		skn := &nodes[sec_key]
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = ops_write.fast_buf_grow(out, oom, buf, p, WRITE_SLOP)
			if out.err != nil {
				return {}, out.err
			}
		}
		if intrinsics.expect(skn.n <= 240, true) {
			if wrote {
				p[0] = '\n'
				p = p[1:]
			}
			p[0] = '['
			p = p[1:]
			slen := int(skn.n)
			intrinsics.mem_copy_non_overlapping(p, src[skn.lo:], slen)
			p = p[slen:]
			p[0], p[1] = ']', '\n'
			p = p[2:]
		} else {
			ops_write.fast_buf_sync(out, buf, p)
			if wrote {
				ops_write.put_byte(out, '\n')
			}
			ops_write.put_byte(out, '[')
			ops_write.put(out, doc.src[skn.lo:][:skn.n])
			ops_write.put(out, transmute([]u8)string("]\n"))
			if out.err != nil {
				return {}, out.err
			}
			buf, p, limit = ops_write.fast_buf_reload(out, oom)
		}
		wrote = true

		for ek := sec_val + 1; ek < sec_end; {
			ev := ek + 1
			if nodes[ev].kind >= .Array {
				return {}, Refused{ev, .No_Spelling}
			}
			if key_starts_with_bom(src, &nodes[ek]) {
				return {}, Refused{ek, .No_Spelling}
			}
			err: Write_Error
			buf, p, limit, err = put_entry_fast(out, oom, doc, nodes, src, ek, ev, styled, &dec_buf, allocator, buf, p, limit)
			if err != nil {
				return {}, err
			}
			ek = ev + 1
		}
	}

	ops_write.fast_buf_sync(out, buf, p)
	if out.err != nil {
		return {}, out.err
	}
	return {}, nil
}
