package query

import "base:runtime"
import "core:math"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Overlay read accessors: type, scalar/number views, container length/element/member, grouped markup, and materialization.

@(private, cold)
overlay_type :: #force_no_inline proc "contextless" (v: Value) -> Type {
	ob, eh, _, ok := resolve_overlay(v)
	return TAPE_NODE_TYPE[edit.node_kind(ob.ov, eh)] if ok else .Null
}

@(private = "file")
overlay_base_node :: #force_inline proc "contextless" (ob: ^Overlay_Block, n: ^edit.Edit_Node) -> (Value, bool) {
	if bn := edit.node_base_container(n); bn != tape.NO_NODE {
		return Value{p = ob.doc_block, n = u32(bn), kind = .Node}, true
	}
	return {}, false
}

@(private, cold)
overlay_unwrap_scalar :: #force_no_inline proc "contextless" (v: Value) -> Value {
	ob, _, n, ok := resolve_overlay(v)
	if !ok {
		return NULL
	}
	if n.state == .Replaced {
		switch n.val.kind {
		case .None, .Null:                return NULL
		case .False:                      return FALSE
		case .True:                       return TRUE
		case .Int:                        return int_value(n.val.i)
		case .Uint:                       return int_value(i64(n.val.u)) if n.val.u <= u64(max(i64)) else double_value(f64(n.val.u))
		case .Float:                      return double_value(n.val.f)
		case .String, .Number_Text, .Raw: return text_borrowed(n.val.text)
		case .Bytes:                      return bytes_borrowed(n.val.raw)
		case .Base_Ref:
			if n.val.base_ref == tape.NO_NODE { return NULL }
			if decoded, found := ob.decoded_refs[n.val.base_ref]; found {
				return bytes_borrowed(transmute([]u8)decoded) if ob.doc_block.doc.nodes[n.val.base_ref].kind == .Bytes else text_borrowed(decoded)
			}
			return Value{p = ob.doc_block, n = u32(n.val.base_ref), kind = .Node}
		case .Array, .Object:             return v
		}
	}
	if n.state == .Ancestor && n.val.kind == .String {
		if bv, has_base := overlay_base_node(ob, n); has_base && node_token(bv).kind == .Bytes {
			return bytes_borrowed(transmute([]u8)n.val.text)
		}
		return text_borrowed(n.val.text)
	}
	if bv, has_base := overlay_base_node(ob, n); has_base {
		return bv
	}
	return NULL
}

@(private, cold)
overlay_number_literal :: proc "contextless" (v: Value) -> ([]u8, bool) {
	ob, _, n, ok := resolve_overlay(v)
	if !ok {
		return nil, false
	}
	if n.state == .Replaced && n.val.kind == .Number_Text {
		return transmute([]u8)n.val.text, true
	}
	if bv, has_base := overlay_base_node(ob, n); has_base && (ob.doc_block.doc.format == nil || .Binary not_in ob.doc_block.doc.format.caps) {
		return node_bytes(bv), true
	}
	return nil, false
}

@(private, cold)
overlay_big_int :: proc(v: Value) -> (u: u64, is_uint: bool, dec: string, ok: bool) {
	ob, _, n, valid := resolve_overlay(v)
	if !valid {
		return
	}
	if n.state == .Replaced {
		if n.val.kind == .Uint && n.val.u > u64(max(i64)) {
			return n.val.u, true, "", true
		}
		if n.val.kind == .Number_Text && spell.is_plain_int_dec(n.val.text) {
			if sn, sok := spell.number_strict(transmute([]u8)n.val.text, 0, u64(len(n.val.text))); !sok || sn.kind != .Int {
				return 0, false, n.val.text, true
			}
		}
		return
	}
	if bv, has_base := overlay_base_node(ob, n); has_base {
		return node_big_int(bv)
	}
	return
}

@(private, cold, require_results)
overlay_number_of :: #force_no_inline proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	ob, _, n, ok := resolve_overlay(v)
	if !ok {
		return NULL, .Ok
	}
	if n.state == .Replaced {
		#partial switch n.val.kind {
		case .Int:   return int_value(n.val.i), .Ok
		case .Uint:
			if n.val.u <= u64(max(i64)) { return int_value(i64(n.val.u)), .Ok }
			return big_from_u64(h, n.val.u)
		case .Float: return double_value(n.val.f), .Ok
		case .Number_Text:
			parsed, pok := parse_number(h, n.val.text, loose = true) or_return
			return (parsed if pok else double_value(math.nan_f64())), .Ok
		}
	}
	if bv, has_base := overlay_base_node(ob, n); has_base {
		return number_of(h, bv)
	}
	return NULL, .Ok
}

@(private, cold)
overlay_as_f64 :: #force_no_inline proc(v: Value) -> f64 {
	ob, _, n, ok := resolve_overlay(v)
	if !ok { return 0 }
	if n.state == .Replaced {
		#partial switch n.val.kind {
		case .Int:   return f64(n.val.i)
		case .Uint:  return f64(n.val.u)
		case .Float: return n.val.f
		case .Number_Text:
			if f, valid := spelled_as_f64(n.val.text); valid { return f }
			return spell.wide_double(transmute([]u8)n.val.text)
		}
	}
	if bv, has_base := overlay_base_node(ob, n); has_base { return as_f64(bv) }
	return 0
}

@(private, cold)
overlay_as_exact_i64 :: #force_no_inline proc(v: Value) -> (i64, bool) {
	ob, _, n, ok := resolve_overlay(v)
	if !ok { return 0, false }
	if n.state == .Replaced {
		#partial switch n.val.kind {
		case .Int: return n.val.i, true
		case .Uint:
			if n.val.u <= u64(max(i64)) { return i64(n.val.u), true }
			return 0, false
		case .Number_Text:
			b := transmute([]u8)n.val.text
			if sn, valid := spell.number_loose(b, 0, u64(len(b))); valid && sn.kind == .Int {
				return i64(sn.bits), true
			}
			return 0, false
		}
		return 0, false
	}
	if bv, has_base := overlay_base_node(ob, n); has_base { return as_exact_i64(bv) }
	return 0, false
}

@(private, cold)
overlay_as_i64 :: #force_no_inline proc(v: Value) -> (i64, bool) {
	ob, _, n, ok := resolve_overlay(v)
	if !ok { return 0, false }
	if n.state == .Replaced {
		#partial switch n.val.kind {
		case .Int:         return n.val.i, true
		case .Uint:
			if n.val.u <= u64(max(i64)) { return i64(n.val.u), true }
			return 0, false
		case .Float:       return as_i64(double_value(n.val.f))
		case .Number_Text: return spelled_as_i64(n.val.text)
		}
	}
	if bv, has_base := overlay_base_node(ob, n); has_base { return as_i64(bv) }
	return 0, false
}

@(private, cold)
overlay_is_integer :: #force_no_inline proc(v: Value) -> bool {
	ob, _, n, ok := resolve_overlay(v)
	if !ok { return false }
	if n.state == .Replaced {
		#partial switch n.val.kind {
		case .Int, .Uint:  return true
		case .Float:       return is_integral_f64(n.val.f)
		case .Number_Text: return spelled_is_integer(n.val.text)
		}
	}
	if bv, has_base := overlay_base_node(ob, n); has_base { return is_integer(bv) }
	return false
}

@(private, cold)
overlay_length :: #force_no_inline proc(h: ^Heap, v: Value) -> int {
	ob, eh, n, ok := resolve_overlay(v)
	if !ok { return 0 }
	if n.state == .Ancestor && n.base != tape.NO_NODE {
		cnt, p, err := tape.length(reader(ob.doc_block), n.base, heap_allocator(h))
		if err != nil {
			_ = fail_memory(h)
			return tape.child_count(&ob.doc_block.doc, n.base, ob.doc_block.doc.nodes[n.base])
		}
		note_presence(h, p)
		return cnt
	}
	return edit.container_len(ob.ov, eh)
}

@(private, cold, require_results)
overlay_element :: #force_no_inline proc(h: ^Heap, v: Value, i: int) -> (res: Value, status: Status) {
	ob, eh, _, ok := resolve_overlay(v)
	if !ok { return ABSENT, .Ok }
	ch, cb, found := edit.lookup_element(ob.ov, eh, i)
	if !found { return ABSENT, .Ok }
	return overlay_wrap_child(h, ob, ch, cb, eh)
}

@(private, cold, require_results)
overlay_member :: #force_no_inline proc(h: ^Heap, v: Value, key: string) -> (res: Value, status: Status) {
	ob, eh, n, ok := resolve_overlay(v)
	if !ok { return ABSENT, .Ok }
	if bn := edit.node_base_container(n); bn != tape.NO_NODE && groups_names(ob.doc_block, u32(bn)) {
		if n.state == .Ancestor || (n.state == .Replaced && n.val.kind == .Base_Ref) {
			return overlay_group_member(h, ob, bn, eh, edit.is_live_base_node(n), key)
		}
		if n.state == .Container_Delta {
			return overlay_group_member_delta(h, ob, eh, key)
		}
	}
	ch, cb, found := edit.lookup_member(ob.ov, eh, key)
	if !found { return ABSENT, .Ok }
	return overlay_wrap_child(h, ob, ch, cb, eh)
}

@(private)
replaced_array_elems :: #force_inline proc "contextless" (ov: ^edit.Overlay, h: edit.Handle) -> ([]edit.Handle, bool) {
	if h != edit.NO_HANDLE {
		if cn, ok := edit.get_node(ov, h); ok && cn.state == .Replaced && cn.val.kind == .Array {
			return cn.elems[:], true
		}
	}
	return nil, false
}

@(private = "file", require_results)
append_overlay_array_elems :: proc(h: ^Heap, ob: ^Overlay_Block, parent_h: edit.Handle, elems: []edit.Handle, out: Value) -> (res: Value, status: Status) {
	res = out
	if res.kind == .Absent {
		res = make_array(h, len(elems)) or_return
	}
	for elem_h in elems {
		ex, es := overlay_wrap_child(h, ob, elem_h, tape.NO_NODE, parent_h)
		if es != .Ok {
			release(h, res)
			return ABSENT, es
		}
		res = append_grouped(h, res, ex) or_return
	}
	return res, .Ok
}

@(private = "file", require_results)
overlay_group_member :: proc(h: ^Heap, ob: ^Overlay_Block, at: tape.Node_Index, parent_h: edit.Handle, use_by_base: bool, key: string) -> (res: Value, status: Status) {
	Ctx :: struct {
		ob:          ^Overlay_Block,
		parent_h:    edit.Handle,
		use_by_base: bool,
	}
	return walk_group_member(h, ob.doc_block, at, key, Ctx{ob, parent_h, use_by_base}, proc(h: ^Heap, cx: Ctx, node: tape.Node_Index, out: Value) -> (Value, bool, Status) {
		ch := (cx.ob.ov.by_base[node] or_else edit.NO_HANDLE) if cx.use_by_base else edit.NO_HANDLE
		if elems, is_arr := replaced_array_elems(cx.ob.ov, ch); is_arr {
			r, rs := append_overlay_array_elems(h, cx.ob, ch, elems, out)
			return r, true, rs
		}
		x, s := overlay_wrap_child(h, cx.ob, ch, node, cx.parent_h)
		return x, false, s
	})
}

@(private = "file", require_results)
overlay_group_member_delta :: proc(h: ^Heap, ob: ^Overlay_Block, eh: edit.Handle, key: string) -> (res: Value, status: Status) {
	alloc := heap_allocator(h)
	members, owned, merr := edit.effective_members(ob.ov, eh, alloc)
	if merr != nil { return ABSENT, fail_memory(h) }
	defer edit.destroy_effective_members(members, owned, alloc)
	out, replaced_array := ABSENT, false
	for m in members {
		if m.key != key || (replaced_array && m.base_val != tape.NO_NODE && !m.is_inserted) {
			continue
		}
		if elems, is_arr := replaced_array_elems(ob.ov, m.handle); is_arr {
			replaced_array = true
			out = append_overlay_array_elems(h, ob, m.handle, elems, out) or_return
			continue
		}
		x, s := overlay_wrap_child(h, ob, m.handle, m.base_val, eh)
		if s != .Ok {
			release(h, out)
			return ABSENT, s
		}
		out = append_grouped(h, out, x) or_return
	}
	return out, .Ok
}

@(private, require_results)
append_grouped :: proc(h: ^Heap, out, x: Value) -> (Value, Status) {
	if out.kind == .Absent { return x, .Ok }
	res := out
	if res.kind != .Array {
		first := res
		s: Status
		if res, s = make_array(h, 2); s != .Ok {
			release(h, first); release(h, x)
			return ABSENT, s
		}
		if s = append_owned(h, &res, first); s != .Ok {
			release(h, res); release(h, x)
			return ABSENT, s
		}
	}
	if s := append_owned(h, &res, x); s != .Ok {
		release(h, res)
		return ABSENT, s
	}
	return res, .Ok
}

@(private = "file", require_results)
overlay_wrap_child :: proc(h: ^Heap, ob: ^Overlay_Block, ch: edit.Handle, cb: tape.Node_Index, parent_h: edit.Handle) -> (res: Value, status: Status) {
	if ch != edit.NO_HANDLE {
		cn, ok := edit.get_node(ob.ov, ch)
		if !ok { return ABSENT, .Ok }
		if edit.node_kind(ob.ov, ch) >= .Array { return overlay_child_ref(ob, ch), .Ok }
		if cn.state == .Replaced {
			if cn.val.kind == .Base_Ref && cn.val.base_ref != tape.NO_NODE {
				if len(cn.facts) == 0 {
					return node_value_pinned(h, ob.doc_block, cn.val.base_ref)
				}
				ensure_overlay_decoded_scalar(h, ob, ch) or_return
			}
			return overlay_child_ref(ob, ch), .Ok
		}
		if len(cn.facts) > 0 {
			ensure_overlay_decoded_scalar(h, ob, ch) or_return
			return overlay_child_ref(ob, ch), .Ok
		}
		if cn.base != tape.NO_NODE { return node_value_pinned(h, ob.doc_block, cn.base) }
		return overlay_child_ref(ob, ch), .Ok
	}
	if cb != tape.NO_NODE {
		if ob.doc_block.doc.nodes[cb].kind >= .Array {
			if pn, pok := edit.get_node(ob.ov, parent_h); pok && !edit.is_live_base_node(pn) {
				return node_value_pinned(h, ob.doc_block, cb)
			}
			nh, herr := edit.handle_for_base(ob.ov, cb, parent_h)
			if herr != nil { return NULL, overlay_fail_edit(h, herr) }
			return overlay_child_ref(ob, nh), .Ok
		}
		return node_value_pinned(h, ob.doc_block, cb)
	}
	return ABSENT, .Ok
}

@(private, require_results)
overlay_promote_fact_target :: proc(h: ^Heap, parent_v, step, cur: Value) -> (res: Value, status: Status) {
	ob, ph, _, ok := resolve_overlay(parent_v)
	if !ok { return cur, .Ok }
	if cur.kind == .Overlay && cur.p == parent_v.p { return cur, .Ok }
	ch, cb, found, is_str, idx := edit.NO_HANDLE, tape.NO_NODE, false, type_of(step) == .String, 0
	if is_str {
		ch, cb, found = edit.lookup_member(ob.ov, ph, text_of(step))
	} else if type_of(step) == .Number {
		if i, iok := element_index(step); iok {
			idx = i + edit.container_len(ob.ov, ph) if i < 0 else i
			ch, cb, found = edit.lookup_element(ob.ov, ph, idx)
		}
	}
	if !found { return cur, .Ok }
	target_h := ch
	if target_h == edit.NO_HANDLE && cb != tape.NO_NODE {
		step_val := tape.Step(tape.Name(text_of(step))) if is_str else tape.Step(tape.Index(idx))
		herr: edit.Error
		target_h, herr = edit.child_handle_for_edit(ob.ov, ph, step_val, ch, cb)
		if herr != nil { release(h, cur); return NULL, overlay_fail_edit(h, herr) }
	}
	if target_h == edit.NO_HANDLE { return cur, .Ok }
	if es := ensure_overlay_decoded_scalar(h, ob, target_h); es != .Ok {
		release(h, cur)
		return NULL, es
	}
	release(h, cur)
	return overlay_child_ref(ob, target_h), .Ok
}

@(private, cold)
overlay_has_member :: #force_no_inline proc(v: Value, key: string) -> bool {
	ob, eh, _, ok := resolve_overlay(v)
	if !ok { return false }
	_, _, found := edit.lookup_member(ob.ov, eh, key)
	return found
}

@(private, cold, require_results)
overlay_built :: #force_no_inline proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	ob, eh, n, ok := resolve_overlay(v)
	if !ok { return NULL, .Ok }
	alloc, k := heap_allocator(h), edit.node_kind(ob.ov, eh)
	if k == .Array {
		elems, eerr := edit.effective_elements(ob.ov, eh, alloc)
		if eerr != nil { return NULL, fail_memory(h) }
		defer delete(elems, alloc)
		out := make_array(h, len(elems)) or_return
		defer if status != .Ok { release(h, out) }
		for e in elems {
			append_owned(h, &out, overlay_wrap_child(h, ob, e.handle, e.base, eh) or_return) or_return
		}
		return out, .Ok
	}
	if k != .Object { return retain(v), .Ok }
	members, owned_keys, merr := edit.effective_members(ob.ov, eh, alloc)
	if merr != nil { return NULL, fail_memory(h) }
	defer edit.destroy_effective_members(members, owned_keys, alloc)
	bn := edit.node_base_container(n)
	grouped := bn != tape.NO_NODE && groups_names(ob.doc_block, u32(bn))
	out := make_object(h, len(members)) or_return
	defer if status != .Ok { release(h, out) }
	replaced_keys: [dynamic]string
	defer delete(replaced_keys)
	for m in members {
		if grouped && m.base_val != tape.NO_NODE && !m.is_inserted {
			skip := false
			for rk in replaced_keys {
				if rk == m.key { skip = true; break }
			}
			if skip { continue }
		}
		if grouped {
			if elems, is_arr := replaced_array_elems(ob.ov, m.handle); is_arr {
				if replaced_keys.allocator.procedure == nil {
					replaced_keys.allocator = alloc
				}
				if _, aerr := append(&replaced_keys, m.key); aerr != nil {
					return NULL, fail_memory(h)
				}
				arr_v := append_overlay_array_elems(h, ob, m.handle, elems, ABSENT) or_return
				object_append_grouped_key(h, &out, m.key, arr_v) or_return
				continue
			}
		}
		cv := overlay_wrap_child(h, ob, m.handle, m.base_val, eh) or_return
		if grouped {
			object_append_grouped_key(h, &out, m.key, cv) or_return
		} else {
			put_key_str(h, &out, m.key, cv) or_return
		}
	}
	return out, .Ok
}

// Decoded UTF-8 text of string value `v`, decoding escaped tape nodes (including `.Overlay` base references)
// into `alloc` when needed; returns `(s, owned = false, nil)` when `v` needs no decoding.
@(require_results)
decoded_text_of :: proc(v: Value, alloc: runtime.Allocator) -> (s: string, owned: bool, err: runtime.Allocator_Error) {
	doc: ^tape.Document
	node := tape.NO_NODE
	if v.kind == .Node && v.p != nil {
		doc = &((^Doc_Block)(v.p)).doc
		node = tape.Node_Index(v.n)
	} else if v.kind == .Overlay && v.p != nil {
		if ob, _, en, ok := resolve_overlay(v); ok && ob.ov != nil && ob.ov.base != nil {
			if en.state == .Replaced && en.val.kind == .Base_Ref && en.val.base_ref != tape.NO_NODE {
				doc, node = ob.ov.base, en.val.base_ref
			} else if en.state == .Ancestor && en.val.kind != .String {
				if bn := edit.node_base_container(en); bn != tape.NO_NODE {
					doc, node = ob.ov.base, bn
				}
			}
		}
	}
	if doc != nil && node != tape.NO_NODE && int(node) < len(doc.nodes) {
		t := doc.nodes[node]
		if tape.text_decodes(t) {
			buf: [256]u8
			dec, dec_owned, st := tape.decode_text(doc, t, buf[:], alloc)
			if st == .Out_Of_Memory {
				return "", false, .Out_Of_Memory
			}
			if st == .Ok {
				if dec_owned != nil || tape.aliases_buf(dec, buf[:]) {
					cl, cerr := strings.clone(dec, alloc)
					delete(dec_owned, alloc)
					if cerr != nil {
						return "", false, cerr
					}
					return cl, true, nil
				}
				return dec, false, nil
			}
		}
	}
	return text_of(v), false, nil
}
