// Deep structural equality across programmatic `rules.Value`s and tape `Node_Ref`s.
package rules

import "base:runtime"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

@(private = "file", require_results)
equal_scalar :: proc(a, b: Value, k: Value_Kind, buf_a, buf_b: []u8, scratch: runtime.Allocator) -> (bool, runtime.Allocator_Error) {
	#partial switch k {
	case .Null, .False, .True:
		return true, nil
	case .Number:
		sa, oa, sta := number_text_ex(a, buf_a, scratch)
		if sta == .Out_Of_Memory { return false, .Out_Of_Memory }
		sb, ob, stb := number_text_ex(b, buf_b, scratch)
		if stb == .Out_Of_Memory {
			if oa { delete(sa, scratch) }
			return false, .Out_Of_Memory
		}
		eq := false
		if sta == .Ok && stb == .Ok {
			eq = spell.decimal_compare(spell.decimal_parse(sa), spell.decimal_parse(sb)) == 0
		} else if sta == .Not_Number && stb == .Not_Number {
			nfa, rawa := number_special(a)
			nfb, rawb := number_special(b)
			if nfa != .None || nfb != .None {
				eq = nfa == nfb && nfa != .Nan
			} else if len(rawa) > 0 && len(rawb) > 0 {
				eq = slice.equal(rawa, rawb)
			}
		}
		if oa { delete(sa, scratch) }
		if ob { delete(sb, scratch) }
		return eq, nil
	case .String, .Bytes:
		sa, sb: string
		oa, ob: []u8
		sta, stb: tape.Text_Decode_Status
		if k == .String {
			sa, oa, sta = string_text_ex(a, buf_a, scratch)
			if sta == .Ok { sb, ob, stb = string_text_ex(b, buf_b, scratch) }
		} else {
			ba, bb: []u8
			ba, oa, sta = bytes_ex(a, buf_a, scratch)
			if sta == .Ok { bb, ob, stb = bytes_ex(b, buf_b, scratch) }
			sa, sb = string(ba), string(bb)
		}
		eq := sta == .Ok && stb == .Ok && sa == sb
		if oa != nil { delete(oa, scratch) }
		if ob != nil { delete(ob, scratch) }
		if sta == .Out_Of_Memory || stb == .Out_Of_Memory { return false, .Out_Of_Memory }
		return eq, nil
	}
	return false, nil
}

@(private = "file")
Array_Cursor :: struct {
	elems:   []Value,
	idx:     int,
	doc:     ^tape.Document,
	it:      tape.Children,
	is_tape: bool,
}

@(private = "file", require_results)
array_cursor_open :: proc(v: Value, scratch: runtime.Allocator) -> (c: Array_Cursor, ok: bool) {
	#partial switch x in v {
	case []Value:
		return Array_Cursor{elems = x}, true
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return {}, true }
		it, p, cerr := tape.children(tape.Reader{doc = x.doc}, x.node, scratch)
		if cerr != nil { return {}, false }
		if p != .Found {
			tape.destroy_children(&it)
			return {}, true
		}
		return Array_Cursor{doc = x.doc, it = it, is_tape = true}, true
	}
	return {}, true
}

@(private = "file", require_results)
array_cursor_next :: #force_inline proc "contextless" (c: ^Array_Cursor) -> (Value, bool) {
	if !c.is_tape {
		if c.idx >= len(c.elems) { return nil, false }
		v := c.elems[c.idx]
		c.idx += 1
		return v, true
	}
	_, val, cp := tape.next_child(tape.Reader{doc = c.doc}, &c.it)
	if cp != .Found { return nil, false }
	return Node_Ref{c.doc, val}, true
}

@(private = "file")
array_cursor_close :: #force_inline proc(c: ^Array_Cursor) {
	if c.is_tape { tape.destroy_children(&c.it) }
}

// Deep structural equality across programmatic `Value`s and tape `Node_Ref`s.
// `dups == .Default` honors each `Node_Ref` document's `format.dups` (`.Group`/`.First`, else `.Last`).
@(require_results)
value_equal :: proc(a, b: Value, dups := tape.Duplicates.Default, scratch := context.allocator) -> (bool, runtime.Allocator_Error) {
	ka0, kb0 := value_kind(a), value_kind(b)
	if ka0 != kb0 { return false, nil }
	if ka0 != .Array && ka0 != .Object {
		buf_a, buf_b: [128]u8 = ---, ---
		return equal_scalar(a, b, ka0, buf_a[:], buf_b[:], scratch)
	}

	Pair :: struct { a, b: Value, ga, gb: [dynamic]Value }

	// Compares scalar member pairs inline; queues container or `.Group` pairs onto the work stack,
	// transferring virtual `.Group` backing slices out of `Flat_Member` into `Pair`.
	match_member_pair :: proc(
		ib: ^[16]Pair,
		sp: ^int,
		hs: ^[dynamic]Pair,
		x, y: ^Flat_Member,
		buf_a, buf_b: []u8,
		scratch: runtime.Allocator,
	) -> (eq: bool, err: runtime.Allocator_Error) {
		if len(x.group) == 0 && len(y.group) == 0 {
			ka, kb := value_kind(x.val), value_kind(y.val)
			if ka != kb { return false, nil }
			if ka != .Array && ka != .Object {
				return equal_scalar(x.val, y.val, ka, buf_a, buf_b, scratch)
			}
		}
		if perr := stack_push(ib, sp, hs, Pair{a = x.val, b = y.val, ga = x.group, gb = y.group}); perr != nil {
			return false, perr
		}
		x.group, y.group = nil, nil
		return true, nil
	}

	inline_buf: [16]Pair = ---
	sp := 1
	inline_buf[0] = Pair{a = a, b = b}
	overflow: [dynamic]Pair
	overflow.allocator = scratch
	cur_ga, cur_gb: [dynamic]Value
	defer {
		delete(cur_ga); delete(cur_gb)
		for i in 0 ..< sp { delete(inline_buf[i].ga); delete(inline_buf[i].gb) }
		for &rem in overflow { delete(rem.ga); delete(rem.gb) }
		delete(overflow)
	}

	buf_a, buf_b: [128]u8 = ---, ---
	inline_ma, inline_mb: [8]Flat_Member = ---, ---
	for sp > 0 || len(overflow) > 0 {
		delete(cur_ga); delete(cur_gb)
		cur_ga, cur_gb = nil, nil
		p: Pair
		if len(overflow) > 0 {
			p = pop(&overflow)
		} else {
			sp -= 1
			p = inline_buf[sp]
		}
		cur_ga, cur_gb = p.ga, p.gb
		ka, kb := value_kind(p.a), value_kind(p.b)
		if ka != kb { return false, nil }
		switch ka {
		case .Null, .False, .True, .Number, .String, .Bytes:
			eq, eerr := equal_scalar(p.a, p.b, ka, buf_a[:], buf_b[:], scratch)
			if eerr != nil { return false, eerr }
			if !eq { return false, nil }
		case .Array:
			ca, oka := array_cursor_open(p.a, scratch)
			if !oka { return false, .Out_Of_Memory }
			cb, okb := array_cursor_open(p.b, scratch)
			if !okb {
				array_cursor_close(&ca)
				return false, .Out_Of_Memory
			}
			equal := true
			arr_err: runtime.Allocator_Error
			for {
				va, ha := array_cursor_next(&ca)
				vb, hb := array_cursor_next(&cb)
				if ha != hb { equal = false; break }
				if !ha { break }
				eka, ekb := value_kind(va), value_kind(vb)
				if eka != ekb { equal = false; break }
				if eka != .Array && eka != .Object {
					eq: bool
					eq, arr_err = equal_scalar(va, vb, eka, buf_a[:], buf_b[:], scratch)
					if arr_err != nil || !eq { equal = false; break }
				} else if perr := stack_push(&inline_buf, &sp, &overflow, Pair{a = va, b = vb}); perr != nil {
					arr_err = perr
					break
				}
			}
			array_cursor_close(&ca)
			array_cursor_close(&cb)
			if arr_err != nil { return false, arr_err }
			if !equal { return false, nil }
		case .Object:
			ma, ha, sta := collect_object_into(p.a, dups, inline_ma[:], scratch)
			if sta != .Ok { return false, .Out_Of_Memory if sta == .Out_Of_Memory else nil }
			mb, hb, stb := collect_object_into(p.b, dups, inline_mb[:], scratch)
			if stb != .Ok {
				free_members_ex(ma, ha, scratch)
				return false, .Out_Of_Memory if stb == .Out_Of_Memory else nil
			}
			if len(ma) != len(mb) {
				free_members_ex(ma, ha, scratch)
				free_members_ex(mb, hb, scratch)
				return false, nil
			}
			match_ok := true
			mem_err: runtime.Allocator_Error
			if len(ma) <= 8 {
				for &x in ma {
					found := false
					for &y in mb {
						if x.key != y.key { continue }
						eq: bool
						eq, mem_err = match_member_pair(&inline_buf, &sp, &overflow, &x, &y, buf_a[:], buf_b[:], scratch)
						found = eq
						break
					}
					if mem_err != nil || !found { match_ok = false; break }
				}
			} else if by_key, merr := make(map[string]int, len(mb), scratch); merr != nil || cap(by_key) < len(mb) {
				delete(by_key)
				mem_err = .Out_Of_Memory
			} else {
				for y, idx in mb {
					if ptr, ierr := map_insert(&by_key, y.key, idx); ierr != nil || ptr == nil {
						mem_err = .Out_Of_Memory
						break
					}
				}
				if mem_err == nil {
					for &x in ma {
						idx, found := by_key[x.key]
						if !found { match_ok = false; break }
						eq: bool
						eq, mem_err = match_member_pair(&inline_buf, &sp, &overflow, &x, &mb[idx], buf_a[:], buf_b[:], scratch)
						if mem_err != nil || !eq { match_ok = false; break }
					}
				}
				delete(by_key)
			}
			free_members_ex(ma, ha, scratch)
			free_members_ex(mb, hb, scratch)
			if mem_err != nil { return false, mem_err }
			if !match_ok { return false, nil }
		}
	}
	return true, nil
}
