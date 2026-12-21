// Value hashing and container collection for `rules.Value`.
package rules

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

@(private = "file")
HASH_TAG_ARRAY :: u64(8)
@(private = "file")
HASH_TAG_OBJECT :: u64(9)

@(private = "file", require_results)
hash_bytes :: proc "contextless" (seed: u64, b: []u8) -> u64 {
	h := seed
	for c in b { h = spell.hash_byte(h, c) }
	return spell.hash_mix(h, u64(len(b)))
}

@(private = "file", require_results)
effective_dups :: #force_inline proc "contextless" (v: Value, dups: tape.Duplicates) -> tape.Duplicates {
	policy := tape.Duplicates.Last if dups == .Default || dups == .Refuse || dups == .All else dups
	if dups == .Default {
		if ref, is_ref := v.(Node_Ref); is_ref && ref.doc != nil && ref.doc.format != nil {
			#partial switch ref.doc.format.dups {
			case .Group, .First: policy = ref.doc.format.dups
			}
		}
	}
	return policy
}

@(private = "file", require_results)
tape_array_count :: #force_inline proc "contextless" (ref: Node_Ref) -> int {
	if ref.doc == nil || uint(ref.node) >= uint(len(ref.doc.nodes)) || ref.doc.ext != nil ||
		ref.doc.nodes[ref.node].spelling & tape.CONTAINER_PARTIAL != 0 {
		return -1
	}
	return tape.child_count(ref.doc, ref.node, ref.doc.nodes[ref.node])
}

Flat_Member :: struct {
	key:       string,
	owned_buf: []u8,
	val:       Value,
	group:     [dynamic]Value,
}

free_members :: proc(list: []Flat_Member, scratch: runtime.Allocator) {
	free_members_ex(list, true, scratch)
}

@(private)
free_members_ex :: proc(list: []Flat_Member, heap: bool, scratch: runtime.Allocator) {
	for &m in list {
		if m.owned_buf != nil { delete(m.owned_buf, scratch) }
		if cap(m.group) > 0 { delete(m.group) }
	}
	if heap { delete(list, scratch) }
}

@(private = "file", require_results)
add_group_member :: proc(existing: ^Flat_Member, next_val: Value, scratch: runtime.Allocator) -> bool {
	if len(existing.group) == 0 {
		g, merr := make([dynamic]Value, 0, 2, scratch)
		if merr != nil || cap(g) < 2 { return false }
		existing.group = g
		if push_one(&existing.group, existing.val) != nil { return false }
	}
	if push_one(&existing.group, next_val) != nil { return false }
	existing.val = existing.group[:]
	return true
}

@(private = "file", require_results)
insert_member :: proc(out: ^[dynamic]Flat_Member, seen: ^map[string]int, key: string, owned_buf: []u8, val: Value, policy: tape.Duplicates, scratch: runtime.Allocator) -> bool {
	if idx, dup := seen[key]; dup {
		if owned_buf != nil { delete(owned_buf, scratch) }
		if policy == .Group { return add_group_member(&out[idx], val, scratch) }
		if policy == .Last { out[idx].val = val }
		return true
	}
	if ptr, merr := map_insert(seen, key, len(out)); merr != nil || ptr == nil {
		if owned_buf != nil { delete(owned_buf, scratch) }
		return false
	}
	if push_one(out, Flat_Member{key = key, owned_buf = owned_buf, val = val}) != nil {
		if owned_buf != nil { delete(owned_buf, scratch) }
		return false
	}
	return true
}

// Deduplicates `raw` according to `policy` (`.First`, `.Last`, or `.Group`).
// Returns `use_raw = true` without allocating `out` when all keys are distinct.
@(require_results)
resolve_member_values :: proc(raw: []Member_Value, policy: tape.Duplicates, scratch: runtime.Allocator) -> (out: []Flat_Member, use_raw: bool, ok: bool) {
	if len(raw) <= 1 { return nil, true, true }
	eff := tape.Duplicates.Last if policy == .Default || policy == .All || policy == .Refuse else policy
	seen, serr := make(map[string]int, len(raw), scratch)
	if serr != nil { return nil, false, false }
	defer delete(seen)
	buf: [dynamic]Flat_Member
	has_out := false
	for m, i in raw {
		if _, dup := seen[m.key]; dup {
			if !has_out {
				oerr: runtime.Allocator_Error
				buf, oerr = make([dynamic]Flat_Member, 0, len(raw), scratch)
				if oerr != nil { return nil, false, false }
				has_out = true
				for prev in raw[:i] {
					if push_one(&buf, Flat_Member{key = prev.key, val = prev.value}) != nil {
						free_members(buf[:], scratch)
						return nil, false, false
					}
				}
			}
		} else if !has_out {
			if ptr, merr := map_insert(&seen, m.key, i); merr != nil || ptr == nil { return nil, false, false }
			continue
		}
		if !insert_member(&buf, &seen, m.key, nil, m.value, eff, scratch) {
			free_members(buf[:], scratch)
			return nil, false, false
		}
	}
	if !has_out { return nil, true, true }
	return buf[:], false, true
}

@(private, require_results)
collect_object :: proc(v: Value, dups: tape.Duplicates, scratch: runtime.Allocator) -> ([]Flat_Member, tape.Text_Decode_Status) {
	members, _, st := collect_object_into(v, dups, nil, scratch)
	return members, st
}

// Collects distinct members of `v` into `inline_buf` when they fit without `.Group` grouping,
// spilling to `scratch` only when exceeding `len(inline_buf)` or when `.Group` is active.
@(private, require_results)
collect_object_into :: proc(v: Value, dups: tape.Duplicates, inline_buf: []Flat_Member, scratch: runtime.Allocator) -> (members: []Flat_Member, heap: bool, status: tape.Text_Decode_Status) {
	policy := effective_dups(v, dups)
	out := make([dynamic]Flat_Member, scratch)
	#partial switch x in v {
	case []Member_Value:
		if len(x) == 0 { return nil, false, .Ok }
		if len(x) <= len(inline_buf) && policy != .Group {
			n := 0
			for m in x {
				dup := false
				for j in 0 ..< n {
					if inline_buf[j].key == m.key {
						if policy == .Last { inline_buf[j].val = m.value }
						dup = true
						break
					}
				}
				if !dup {
					inline_buf[n] = Flat_Member{key = m.key, val = m.value}
					n += 1
				}
			}
			return inline_buf[:n], false, .Ok
		}
		seen := make(map[string]int, scratch)
		defer delete(seen)
		for m in x {
			if !insert_member(&out, &seen, m.key, nil, m.value, policy, scratch) {
				free_members(out[:], scratch)
				return nil, false, .Out_Of_Memory
			}
		}
		return out[:], true, .Ok
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return nil, false, .Ok }
		r := tape.Reader{doc = x.doc}
		it, p, cerr := tape.children(r, x.node, scratch, policy)
		if cerr != nil { return nil, false, .Out_Of_Memory }
		defer tape.destroy_children(&it)
		if p != .Found { return nil, false, .Ok }
		seen: map[string]int
		if policy == .Group { seen = make(map[string]int, scratch) }
		defer if policy == .Group { delete(seen) }
		use_inline := policy != .Group && len(inline_buf) > 0
		in_n := 0
		buf: [128]u8 = ---
		for {
			k, val, cp := tape.next_child(r, &it, policy)
			if cp != .Found { break }
			kt: tape.Token
			if k == tape.NO_NODE && it.keys_n != 0 {
				kt = tape.cell_key(r, it)
			} else if k != tape.NO_NODE {
				kt = x.doc.nodes[k]
			} else {
				continue
			}
			key_s, key_buf, kstat := tape.decode_text(x.doc, kt, buf[:], scratch)
			if kstat != .Ok {
				free_members_ex(inline_buf[:in_n] if use_inline else out[:], !use_inline, scratch)
				return nil, false, kstat
			}
			if key_buf == nil && tape.aliases_buf(key_s, buf[:]) {
				cloned, aerr := clone_str_checked(key_s, scratch)
				if aerr != nil {
					free_members_ex(inline_buf[:in_n] if use_inline else out[:], !use_inline, scratch)
					return nil, false, .Out_Of_Memory
				}
				key_s, key_buf = cloned, transmute([]u8)cloned
			}
			if policy == .Group {
				if !insert_member(&out, &seen, key_s, key_buf, Node_Ref{x.doc, val}, policy, scratch) {
					free_members(out[:], scratch)
					return nil, false, .Out_Of_Memory
				}
			} else if use_inline {
				if in_n < len(inline_buf) {
					inline_buf[in_n] = Flat_Member{key = key_s, owned_buf = key_buf, val = Node_Ref{x.doc, val}}
					in_n += 1
				} else {
					need := max(16, in_n * 2)
					if reserve(&out, need) != nil || cap(out) < need {
						if key_buf != nil { delete(key_buf, scratch) }
						free_members_ex(inline_buf[:in_n], false, scratch)
						delete(out)
						return nil, false, .Out_Of_Memory
					}
					_, _ = append(&out, ..inline_buf[:in_n])
					_, _ = append(&out, Flat_Member{key = key_s, owned_buf = key_buf, val = Node_Ref{x.doc, val}})
					use_inline = false
				}
			} else if push_one(&out, Flat_Member{key = key_s, owned_buf = key_buf, val = Node_Ref{x.doc, val}}) != nil {
				if key_buf != nil { delete(key_buf, scratch) }
				free_members(out[:], scratch)
				return nil, false, .Out_Of_Memory
			}
		}
		if use_inline { return inline_buf[:in_n], false, .Ok }
		return out[:], true, .Ok
	}
	return nil, false, .Ok
}

@(private, require_results)
collect_array :: proc(v: Value, scratch: runtime.Allocator) -> (elems: []Value, owned: bool, ok: bool) {
	#partial switch x in v {
	case []Value: return x, false, true
	case Node_Ref:
		out := make([dynamic]Value, scratch)
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return out[:], true, true }
		r := tape.Reader{doc = x.doc}
		it, p, cerr := tape.children(r, x.node, scratch)
		if cerr != nil { delete(out); return nil, false, false }
		defer tape.destroy_children(&it)
		if p != .Found { return out[:], true, true }
		if cnt := tape_array_count(x); cnt > 0 {
			if reserve(&out, cnt) != nil || cap(out) < cnt { delete(out); return nil, false, false }
		}
		for {
			_, val, cp := tape.next_child(r, &it)
			if cp != .Found { break }
			if push_one(&out, Node_Ref{x.doc, val}) != nil { delete(out); return nil, false, false }
		}
		return out[:], true, true
	}
	return nil, false, true
}

@(private = "file", require_results)
hash_scalar :: proc(v: Value, k: Value_Kind, buf: []u8, scratch: runtime.Allocator) -> (u64, runtime.Allocator_Error) {
	#partial switch k {
	case .Null, .False, .True:
		return spell.hash_mix(spell.DECIMAL_HASH_SEED, u64(k)), nil
	case .Number:
		text, owned, st := number_text_ex(v, buf, scratch)
		if st == .Out_Of_Memory { return 0, .Out_Of_Memory }
		if st == .Ok {
			res := spell.hash_decimal(spell.decimal_parse(text))
			if owned { delete(text, scratch) }
			return res, nil
		}
		nf, raw_b := number_special(v)
		if len(raw_b) > 0 { return hash_bytes(spell.hash_mix(spell.DECIMAL_HASH_SEED, u64(Value_Kind.Number) | 0xFE00), raw_b), nil }
		return spell.hash_mix(spell.DECIMAL_HASH_SEED, u64(Value_Kind.Number) | (u64(nf) << 8) | 0xFF0000), nil
	case .String:
		text, owned_buf, st := string_text_ex(v, buf, scratch)
		if st != .Ok {
			if st == .Out_Of_Memory { return 0, .Out_Of_Memory }
			return spell.hash_mix(spell.DECIMAL_HASH_SEED, u64(k) | 0xFF0000), nil
		}
		res := hash_bytes(spell.hash_mix(spell.DECIMAL_HASH_SEED, u64(k)), transmute([]u8)text)
		if owned_buf != nil { delete(owned_buf, scratch) }
		return res, nil
	case .Bytes:
		data, owned_buf, st := bytes_ex(v, buf, scratch)
		if st != .Ok {
			if st == .Out_Of_Memory { return 0, .Out_Of_Memory }
			return spell.hash_mix(spell.DECIMAL_HASH_SEED, u64(k) | 0xFF0000), nil
		}
		res := hash_bytes(spell.hash_mix(spell.DECIMAL_HASH_SEED, u64(k)), data)
		if owned_buf != nil { delete(owned_buf, scratch) }
		return res, nil
	}
	return 0, nil
}

// Computes a hash consistent with `value_equal`: `value_equal(a, b) => value_hash(a) == value_hash(b)`.
// `dups == .Default` honors each `Node_Ref` document's `format.dups` (`.Group`/`.First`, else `.Last`).
@(require_results)
value_hash :: proc(v: Value, dups := tape.Duplicates.Default, scratch := context.allocator) -> (hash: u64, err: runtime.Allocator_Error) {
	k0 := value_kind(v)
	if k0 != .Array && k0 != .Object {
		buf: [128]u8 = ---
		return hash_scalar(v, k0, buf[:], scratch)
	}

	Frame_Kind :: enum u8 { Array_Slice, Array_Tape, Object_Flat, Object_Tape }
	Frame :: struct {
		u:      struct #raw_union {
			elems:   []Value,
			members: []Flat_Member,
			it:      tape.Children,
		},
		doc:    ^tape.Document,
		acc:    u64,
		key_h:  u64,
		idx:    int,
		kind:   Frame_Kind,
		policy: tape.Duplicates,
		owned:  bool,
	}

	destroy_frame :: #force_inline proc(fr: ^Frame, scratch: runtime.Allocator) {
		switch fr.kind {
		case .Array_Slice: if fr.owned { delete(fr.u.elems, scratch) }
		case .Array_Tape, .Object_Tape: tape.destroy_children(&fr.u.it)
		case .Object_Flat: free_members(fr.u.members, scratch)
		}
	}

	push_container :: proc(
		val: Value,
		k: Value_Kind,
		dups: tape.Duplicates,
		scratch: runtime.Allocator,
		ib: ^[16]Frame,
		sp: ^int,
		hs: ^[dynamic]Frame,
	) -> runtime.Allocator_Error {
		fr: Frame
		if k == .Array {
			if ref, is_ref := val.(Node_Ref); is_ref {
				if cnt := tape_array_count(ref); cnt >= 0 {
					it, p, cerr := tape.children(tape.Reader{doc = ref.doc}, ref.node, scratch)
					if cerr != nil { return .Out_Of_Memory }
					if p == .Found {
						fr = Frame{
							kind = .Array_Tape,
							doc  = ref.doc,
							u    = {it = it},
							acc  = spell.hash_mix(spell.DECIMAL_HASH_SEED, HASH_TAG_ARRAY | (u64(cnt) << 8)),
						}
					} else {
						tape.destroy_children(&it)
						fr = Frame{kind = .Array_Slice, acc = spell.hash_mix(spell.DECIMAL_HASH_SEED, HASH_TAG_ARRAY)}
					}
					if perr := stack_push(ib, sp, hs, fr); perr != nil {
						destroy_frame(&fr, scratch)
						return perr
					}
					return nil
				}
			}
			elems, owned, ok := collect_array(val, scratch)
			if !ok { return .Out_Of_Memory }
			fr = Frame{
				kind  = .Array_Slice,
				owned = owned,
				u     = {elems = elems},
				acc   = spell.hash_mix(spell.DECIMAL_HASH_SEED, HASH_TAG_ARRAY | (u64(len(elems)) << 8)),
			}
		} else {
			policy := effective_dups(val, dups)
			if ref, is_ref := val.(Node_Ref); is_ref && policy != .Group && ref.doc != nil && uint(ref.node) < uint(len(ref.doc.nodes)) && ref.doc.ext == nil {
				it, p, cerr := tape.children(tape.Reader{doc = ref.doc}, ref.node, scratch, policy)
				if cerr != nil { return .Out_Of_Memory }
				if p != .Found {
					tape.destroy_children(&it)
					fr = Frame{kind = .Object_Flat, acc = spell.hash_mix(spell.DECIMAL_HASH_SEED, HASH_TAG_OBJECT)}
					return stack_push(ib, sp, hs, fr)
				}
				n_keys := -1
				if it.once {
					n_keys = tape.child_count(ref.doc, ref.node, ref.doc.nodes[ref.node])
				} else if len(it.members) > 0 {
					n_keys = len(it.members)
				}
				if n_keys >= 0 {
					fr = Frame{
						kind   = .Object_Tape,
						doc    = ref.doc,
						policy = policy,
						u      = {it = it},
						acc    = spell.hash_mix(spell.DECIMAL_HASH_SEED, HASH_TAG_OBJECT | (u64(n_keys) << 8)),
					}
					if perr := stack_push(ib, sp, hs, fr); perr != nil {
						destroy_frame(&fr, scratch)
						return perr
					}
					return nil
				}
				tape.destroy_children(&it)
			}
			members, mst := collect_object(val, dups, scratch)
			if mst == .Out_Of_Memory { return .Out_Of_Memory }
			if mst != .Ok {
				fr = Frame{kind = .Array_Slice, acc = spell.hash_mix(spell.DECIMAL_HASH_SEED, HASH_TAG_OBJECT | 0xFF0000)}
			} else {
				fr = Frame{
					kind = .Object_Flat,
					u    = {members = members},
					acc  = spell.hash_mix(spell.DECIMAL_HASH_SEED, HASH_TAG_OBJECT | (u64(len(members)) << 8)),
				}
			}
		}
		if perr := stack_push(ib, sp, hs, fr); perr != nil {
			destroy_frame(&fr, scratch)
			return perr
		}
		return nil
	}

	inline_buf: [16]Frame = ---
	sp := 0
	overflow: [dynamic]Frame
	overflow.allocator = scratch
	defer {
		for i in 0 ..< sp { destroy_frame(&inline_buf[i], scratch) }
		for &fr in overflow { destroy_frame(&fr, scratch) }
		delete(overflow)
	}

	push_container(v, k0, dups, scratch, &inline_buf, &sp, &overflow) or_return

	step_hash_elem :: #force_inline proc(
		top: ^Frame,
		val: Value,
		kh: u64,
		$IS_OBJ: bool,
		dups: tape.Duplicates,
		buf: []u8,
		scratch: runtime.Allocator,
		inline_buf: ^[16]Frame,
		sp: ^int,
		overflow: ^[dynamic]Frame,
	) -> (pushed: bool, err: runtime.Allocator_Error) {
		k := value_kind(val)
		if k != .Array && k != .Object {
			h := hash_scalar(val, k, buf, scratch) or_return
			when IS_OBJ {
				top.acc += spell.hash_mix(kh, h)
			} else {
				top.acc = spell.hash_mix(top.acc, h)
			}
			return false, nil
		}
		when IS_OBJ { top.key_h = kh }
		push_container(val, k, dups, scratch, inline_buf, sp, overflow) or_return
		return true, nil
	}

	result, has_result := u64(0), false
	buf: [128]u8 = ---
	for sp > 0 || len(overflow) > 0 {
		top := &overflow[len(overflow) - 1] if len(overflow) > 0 else &inline_buf[sp - 1]
		pushed := false
		switch top.kind {
		case .Array_Slice:
			if has_result { top.acc = spell.hash_mix(top.acc, result); has_result = false }
			for top.idx < len(top.u.elems) {
				elem := top.u.elems[top.idx]
				top.idx += 1
				pushed = step_hash_elem(top, elem, 0, false, dups, buf[:], scratch, &inline_buf, &sp, &overflow) or_return
				if pushed { break }
			}
		case .Array_Tape:
			if has_result { top.acc = spell.hash_mix(top.acc, result); has_result = false }
			r := tape.Reader{doc = top.doc}
			for {
				_, val_idx, cp := tape.next_child(r, &top.u.it)
				if cp != .Found { break }
				pushed = step_hash_elem(top, Node_Ref{top.doc, val_idx}, 0, false, dups, buf[:], scratch, &inline_buf, &sp, &overflow) or_return
				if pushed { break }
			}
		case .Object_Flat:
			if has_result { top.acc += spell.hash_mix(top.key_h, result); has_result = false }
			for top.idx < len(top.u.members) {
				m := top.u.members[top.idx]
				top.idx += 1
				kh := hash_bytes(spell.DECIMAL_HASH_SEED, transmute([]u8)m.key)
				pushed = step_hash_elem(top, m.val, kh, true, dups, buf[:], scratch, &inline_buf, &sp, &overflow) or_return
				if pushed { break }
			}
		case .Object_Tape:
			if has_result { top.acc += spell.hash_mix(top.key_h, result); has_result = false }
			r := tape.Reader{doc = top.doc}
			for {
				k_idx, val_idx, cp := tape.next_child(r, &top.u.it, top.policy)
				if cp != .Found { break }
				key_s, key_buf, kstat := tape.decode_text(top.doc, top.doc.nodes[k_idx], buf[:], scratch)
				if kstat != .Ok {
					if kstat == .Out_Of_Memory { return 0, .Out_Of_Memory }
					return spell.hash_mix(spell.DECIMAL_HASH_SEED, HASH_TAG_OBJECT | 0xFF0000), nil
				}
				kh := hash_bytes(spell.DECIMAL_HASH_SEED, transmute([]u8)key_s)
				if key_buf != nil { delete(key_buf, scratch) }
				pushed = step_hash_elem(top, Node_Ref{top.doc, val_idx}, kh, true, dups, buf[:], scratch, &inline_buf, &sp, &overflow) or_return
				if pushed { break }
			}
		}
		if !pushed {
			result, has_result = top.acc, true
			destroy_frame(top, scratch)
			if len(overflow) > 0 { pop(&overflow) } else { sp -= 1 }
		}
	}
	return result, nil
}
