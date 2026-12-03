package query

import "base:runtime"
import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Overlay values (`Kind.Overlay`): block lifecycle, COW cloning, handle resolution, and read accessors.

Overlay_Block :: struct {
	using block: Block,
	ov:          ^edit.Overlay,
	doc_block:   ^Doc_Block,
	owned:       bool,
}

@(private = "file", require_results)
alloc_overlay_block :: proc(h: ^Heap, ov: ^edit.Overlay, db: ^Doc_Block, owned: bool) -> (ob: ^Overlay_Block, status: Status) {
	ob_raw := alloc_block(h, size_of(Overlay_Block)) or_return
	db.rc += 1
	ob = (^Overlay_Block)(ob_raw)
	ob.ov, ob.doc_block, ob.owned = ov, db, owned
	return ob, .Ok
}

@(private = "file", require_results)
overlay_value :: proc(h: ^Heap, ov: ^edit.Overlay, db: ^Doc_Block, owned: bool) -> (res: Value, status: Status) {
	root_h, rerr := edit.ensure_root(ov)
	if rerr != nil {
		return NULL, overlay_fail_edit(h, rerr)
	}
	ob, s := alloc_overlay_block(h, ov, db, owned)
	if s != .Ok {
		return NULL, s
	}
	res = Value{p = ob, n = root_h.idx, kind = .Overlay, held = true}
	if es := ensure_overlay_decoded_scalar(h, ob, root_h); es != .Ok {
		ob.owned = false
		release(h, res)
		return NULL, es
	}
	return res, .Ok
}

@(private = "file")
base_needs_decode :: #force_inline proc "contextless" (doc: ^tape.Document, base: tape.Node_Index) -> (bt: tape.Node, needed: bool) {
	if base == tape.NO_NODE || int(base) >= len(doc.nodes) {
		return {}, false
	}
	bt = doc.nodes[base]
	return bt, (bt.kind == .String || bt.kind == .Plain || bt.kind == .Bytes) && bt.spelling & tape.SPELLING_DECODE != 0
}

@(private)
ensure_overlay_decoded_scalar :: proc(h: ^Heap, ob: ^Overlay_Block, eh: edit.Handle) -> Status {
	if ob == nil || ob.ov == nil || ob.ov.base == nil || eh == edit.NO_HANDLE {
		return .Ok
	}
	n, ok := edit.get_node(ob.ov, eh)
	if !ok || n.state != .Ancestor || n.val.kind != .None {
		return .Ok
	}
	if _, needed := base_needs_decode(ob.ov.base, n.base); needed {
		alloc := heap_allocator(h)
		tk, derr := edit.decode_node_text_tmp(ob.ov.base, n.base, alloc)
		if derr != nil {
			return overlay_fail_edit(h, derr)
		}
		defer edit.free_tmp_text(tk, alloc)
		if cerr := edit.cache_ancestor_text(ob.ov, eh, tk.text); cerr != nil {
			return overlay_fail_edit(h, cerr)
		}
	}
	return .Ok
}

@(private, cold, require_results)
cow_clone_overlay :: #force_no_inline proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	defer release(h, v)
	ob, eh, _, ok := resolve_overlay(v)
	if !ok {
		return NULL, fail_fact_msg(h, "invalid overlay handle for COW")
	}
	alloc := heap_allocator(h)
	handles := [1]edit.Handle{eh}
	cloned_ov, cerr := edit.clone_overlay(ob.ov, handles[:], alloc)
	if cerr != nil {
		return NULL, overlay_fail_edit(h, cerr)
	}
	ov_ptr, aerr := new(edit.Overlay, alloc)
	if aerr != nil {
		edit.destroy(&cloned_ov)
		return NULL, fail_memory(h)
	}
	ov_ptr^ = cloned_ov
	new_ob, s := alloc_overlay_block(h, ov_ptr, ob.doc_block, owned = true)
	if s != .Ok {
		edit.destroy(ov_ptr)
		free(ov_ptr, alloc)
		return NULL, s
	}
	return Value{p = new_ob, n = handles[0].idx, kind = .Overlay, held = true}, .Ok
}

@(private, require_results)
ensure_unique_overlay :: proc(h: ^Heap, v: Value, extra_refs := 0) -> (Value, Status) {
	if overlay_is_unique(v, extra_refs) {
		return v, .Ok
	}
	return cow_clone_overlay(h, v)
}

@(require_results)
overlay_from_doc :: proc(h: ^Heap, doc: tape.Document, doc_owned: bool) -> (val: Value, ov: ^edit.Overlay, status: Status) {
	alloc := heap_allocator(h)
	db := (^Doc_Block)(alloc_block(h, size_of(Doc_Block)) or_return)
	// The block takes the document only once the overlay exists, so a failure leaves it to the caller.
	init_doc_block(h, db, doc, false)
	ov_ptr, aerr := new(edit.Overlay, alloc)
	if aerr != nil {
		free_one(h, .Node, db)
		return NULL, nil, fail_memory(h)
	}
	if ierr := edit.init(ov_ptr, &db.doc, alloc, &db.index); ierr != nil {
		free(ov_ptr, alloc)
		free_one(h, .Node, db)
		return NULL, nil, overlay_fail_edit(h, ierr)
	}
	v, vs := overlay_value(h, ov_ptr, db, owned = true)
	if vs != .Ok {
		edit.destroy(ov_ptr)
		free(ov_ptr, alloc)
		free_one(h, .Node, db)
		return NULL, nil, vs
	}
	// The block `alloc_block` made holds the one reference its overlay block took over.
	db.rc -= 1
	db.owned = doc_owned
	return v, ov_ptr, .Ok
}

// Wraps a document-origin value `v` (taking ownership) in a fresh Overlay over `d.doc` pointing at `at`.
@(private, cold, require_results)
overlay_from_doc_origin :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, v: Value) -> (res: Value, status: Status) {
	defer release(h, v)
	alloc := heap_allocator(h)
	ov_ptr, aerr := new(edit.Overlay, alloc)
	if aerr != nil {
		return NULL, fail_memory(h)
	}
	if ierr := edit.init(ov_ptr, &d.doc, alloc, &d.index); ierr != nil {
		free(ov_ptr, alloc)
		return NULL, overlay_fail_edit(h, ierr)
	}
	eh, herr := edit.handle_for_base(ov_ptr, at)
	if herr != nil {
		edit.destroy(ov_ptr)
		free(ov_ptr, alloc)
		return NULL, overlay_fail_edit(h, herr)
	}
	ob, s := alloc_overlay_block(h, ov_ptr, d, owned = true)
	if s != .Ok {
		edit.destroy(ov_ptr)
		free(ov_ptr, alloc)
		return NULL, s
	}
	res = Value{p = ob, n = eh.idx, kind = .Overlay, held = true}
	if es := ensure_overlay_decoded_scalar(h, ob, eh); es != .Ok {
		release(h, res)
		return NULL, es
	}
	return res, .Ok
}

// Wraps a non-overlay value (taking ownership) in a fresh Overlay so fact writes work on both
// document-origin values (preserving base document provenance and facts) and constructed values.
@(require_results)
overlay_wrap_value :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if v.kind == .Overlay {
		return v, .Ok
	}
	if d, at, from_doc := value_doc_origin(v, true); from_doc && d != nil {
		return overlay_from_doc_origin(h, d, at, v)
	}
	alloc := heap_allocator(h)
	nodes, nerr := make([]tape.Node, 1, alloc)
	if nerr != nil {
		release(h, v)
		return NULL, fail_memory(h)
	}
	src, serr := make([]u8, 4, alloc)
	if serr != nil {
		delete(nodes, alloc)
		release(h, v)
		return NULL, fail_memory(h)
	}
	copy(src, "null")
	nodes[0] = tape.Node{kind = .Null, role = .Value, lo = 0, n = 4}
	doc := tape.Document {
		src        = src,
		nodes      = nodes,
		flags      = {.Owns_Src},
		root_close = 4,
		allocator  = alloc,
	}
	ov_val, ov, st := overlay_from_doc(h, doc, doc_owned = true)
	if st != .Ok {
		tape.destroy_document(&doc)
		release(h, v)
		return NULL, st
	}
	if rerr := reconcile_overlay(h, ov, v); rerr != nil {
		release(h, ov_val)
		release(h, v)
		return NULL, overlay_fail_edit(h, rerr)
	}
	release(h, v)
	return ov_val, .Ok
}

@(private, cold)
overlay_fail_edit :: proc(h: ^Heap, err: edit.Error) -> Status {
	switch e in err {
	case runtime.Allocator_Error: return fail_memory(h)
	case edit.Refusal:            return fail_fact_msg(h, e.detail if len(e.detail) > 0 else "overlay edit refused")
	case tape.Fault:              return fail_fact_msg(h, "invalid syntax in edited value")
	case tape.Exceeded:           return fail_fact_msg(h, "edit exceeded format limits")
	case tape.Bad_Option:         return fail_fact_msg(h, "invalid edit option")
	}
	return fail_fact_msg(h, "overlay edit failed")
}

@(private)
resolve_overlay :: #force_inline proc "contextless" (v: Value) -> (ob: ^Overlay_Block, eh: edit.Handle, n: ^edit.Edit_Node, ok: bool) {
	if v.kind != .Overlay || v.p == nil {
		return nil, edit.NO_HANDLE, nil, false
	}
	ob = (^Overlay_Block)(v.p)
	n, ok = edit.get_node_by_idx(ob.ov, v.n)
	return ob, (n.handle if ok else edit.NO_HANDLE), n, ok
}

// Returns the backing `edit.Overlay` if `v` is a valid overlay value.
value_overlay :: proc "contextless" (v: Value) -> (ov: ^edit.Overlay, ok: bool) {
	ob, _, _, valid := resolve_overlay(v)
	return (ob.ov if valid else nil), valid
}

// Returns a retained `.Node` view over the base document root of overlay value `v`.
overlay_base_root :: proc "contextless" (v: Value) -> (res: Value, ok: bool) {
	ob, _, _, valid := resolve_overlay(v)
	if !valid || ob.doc_block == nil {
		return ABSENT, false
	}
	return retain(Value{p = ob.doc_block, n = u32(tape.ROOT), kind = .Node, held = true}), true
}

overlay_handle :: proc "contextless" (v: Value) -> (ov: ^edit.Overlay, h: edit.Handle, ok: bool) {
	ob, eh, _, valid := resolve_overlay(v)
	return (ob.ov if valid else nil), eh, valid
}

overlay_css_origin :: proc(h: ^Heap, v: Value) -> (mat: Value, d: ^Doc_Block, at: tape.Node_Index, need_release: bool, status: Status) {
	ob, eh, n, valid := resolve_overlay(v)
	if !valid || ob.doc_block == nil {
		return ABSENT, nil, tape.NO_NODE, false, .Ok
	}
	if !ob.ov.dirty {
		bn := edit.node_base_container(n)
		return ABSENT, (ob.doc_block if bn != tape.NO_NODE else nil), bn, false, .Ok
	}
	root_h, rerr := edit.ensure_root(ob.ov)
	if rerr != nil {
		return ABSENT, nil, tape.NO_NODE, false, overlay_fail_edit(h, rerr)
	}
	mat_node := tape.NO_NODE
	mat_doc, merr := edit.materialize_subtree(ob.ov, root_h, tape.ROOT, {
		flags = {.Attributes, .Include_Root_Comments, .Flatten_Arrays},
		target_format = ob.doc_block.doc.format, track_handle = eh, tracked_node = &mat_node,
	}, heap_allocator(h))
	if merr != nil {
		return ABSENT, nil, tape.NO_NODE, false, overlay_fail_edit(h, merr)
	}
	dv, ds := document_value(h, mat_doc, owned = true)
	if ds != .Ok {
		tape.destroy_document(&mat_doc)
		return ABSENT, nil, tape.NO_NODE, false, ds
	}
	if dv.kind != .Node {
		release(h, dv)
		return ABSENT, nil, tape.NO_NODE, false, .Ok
	}
	if mat_node == tape.NO_NODE && eh == root_h {
		mat_node = tape.ROOT
	}
	return dv, (^Doc_Block)(dv.p), mat_node, true, .Ok
}

@(private)
overlay_is_unique :: #force_inline proc "contextless" (v: Value, depth := 0) -> bool {
	return v.kind == .Overlay && v.held && v.p != nil && (^Overlay_Block)(v.p).rc <= u32(1 + depth)
}

@(private)
overlay_child_ref :: #force_inline proc "contextless" (ob: ^Overlay_Block, eh: edit.Handle) -> Value {
	ob.rc += 1
	return Value{p = ob, n = eh.idx, kind = .Overlay, held = true}
}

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
		case .None, .Null:              return NULL
		case .False:                    return FALSE
		case .True:                     return TRUE
		case .Int:                      return int_value(n.val.i)
		case .Uint:                     return int_value(i64(n.val.u)) if n.val.u <= u64(max(i64)) else double_value(f64(n.val.u))
		case .Float:                    return double_value(n.val.f)
		case .String, .Number_Text, .Raw: return text_borrowed(n.val.text)
		case .Bytes:                    return bytes_borrowed(n.val.raw)
		case .Base_Ref:                 return Value{p = ob.doc_block, n = u32(n.val.base_ref), kind = .Node} if n.val.base_ref != tape.NO_NODE else NULL
		case .Array, .Object:           return v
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
		cnt, p, _ := tape.length(reader(ob.doc_block), n.base, heap_allocator(h))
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
	c, p := tape.named(reader(ob.doc_block), at, key)
	if p != .Found {
		note_presence(h, p)
		return ABSENT, .Ok
	}
	out := ABSENT
	for {
		_, node, q := tape.next_child(reader(ob.doc_block), &c, .Group)
		if q != .Found {
			note_presence(h, q)
			return out, .Ok
		}
		ch := (ob.ov.by_base[node] or_else edit.NO_HANDLE) if use_by_base else edit.NO_HANDLE
		if use_by_base {
			if elems, is_arr := replaced_array_elems(ob.ov, ch); is_arr {
				return append_overlay_array_elems(h, ob, ch, elems, out)
			}
		}
		x, s := overlay_wrap_child(h, ob, ch, node, parent_h)
		if s != .Ok {
			release(h, out)
			return ABSENT, s
		}
		out = append_grouped(h, out, x) or_return
	}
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

@(private, require_results)
overlay_wrap_child :: proc(h: ^Heap, ob: ^Overlay_Block, ch: edit.Handle, cb: tape.Node_Index, parent_h: edit.Handle) -> (res: Value, status: Status) {
	if ch != edit.NO_HANDLE {
		cn, ok := edit.get_node(ob.ov, ch)
		if !ok { return ABSENT, .Ok }
		if edit.node_kind(ob.ov, ch) >= .Array { return overlay_child_ref(ob, ch), .Ok }
		if cn.state == .Replaced {
			if cn.val.kind == .Base_Ref && cn.val.base_ref != tape.NO_NODE {
				if len(cn.facts) == 0 && cn.base == cn.val.base_ref {
					return node_value_pinned(h, ob.doc_block, cn.val.base_ref)
				}
				if bt, needed := base_needs_decode(&ob.doc_block.doc, cn.val.base_ref); needed {
					alloc := heap_allocator(h)
					tk, derr := edit.decode_node_text_tmp(ob.ov.base, cn.val.base_ref, alloc)
					if derr != nil { return NULL, overlay_fail_edit(h, derr) }
					defer edit.free_tmp_text(tk, alloc)
					br := cn.val.base_ref
					val := edit.val_bytes(transmute([]u8)tk.text) if bt.kind == .Bytes else edit.val_string(tk.text)
					if serr := edit.set(ob.ov, ch, val); serr != nil { return NULL, overlay_fail_edit(h, serr) }
					if cn2, ok2 := edit.get_node(ob.ov, ch); ok2 { cn2.base_ref = br }
				}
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
	ob, ph, pn, ok := resolve_overlay(parent_v)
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
		herr: edit.Error
		if edit.is_live_base_node(pn) {
			target_h, herr = edit.handle_for_base(ob.ov, cb, ph)
		} else if is_str {
			target_h, herr = edit.set_member(ob.ov, ph, text_of(step), edit.val_base_ref(cb))
		} else {
			target_h, herr = edit.set_element(ob.ov, ph, idx, edit.val_base_ref(cb))
		}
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
overlay_has_member :: #force_no_inline proc(_: ^Heap, v: Value, key: string) -> bool {
	ob, eh, _, ok := resolve_overlay(v)
	if !ok { return false }
	_, _, found := edit.lookup_member(ob.ov, eh, key)
	return found
}

@(private)
put_key_str :: proc(h: ^Heap, out: ^Value, key: string, val: Value) -> Status {
	kv, ks := text_value(h, key)
	if ks != .Ok {
		release(h, val)
		return ks
	}
	return object_put(h, out, kv, val)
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
	replaced_keys := make([dynamic]string, 0, 2, alloc)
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
				append(&replaced_keys, m.key)
				put_key_str(h, &out, m.key, append_overlay_array_elems(h, ob, m.handle, elems, ABSENT) or_return) or_return
				continue
			}
		}
		cv := overlay_wrap_child(h, ob, m.handle, m.base_val, eh) or_return
		if grouped {
			if prev, ps := member(h, out, m.key); ps == .Ok && prev.kind != .Absent {
				cv = append_grouped(h, prev, cv) or_return
			}
		}
		put_key_str(h, &out, m.key, cv) or_return
	}
	return out, .Ok
}
