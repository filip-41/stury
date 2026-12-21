package query

import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Overlay mutations: fact reads/writes, handle value serialization, and direct container edits.

@(private, cold, require_results)
overlay_fact_read :: #force_no_inline proc(h: ^Heap, v: Value, kind: tape.Fact_Kind, attr: string, is_attr: bool) -> (res: Value, status: Status) {
	ob, eh, n, ok := resolve_overlay(v)
	if !ok { return NULL, .Ok }
	bn := edit.node_base_container(n)

	if is_attr {
		if fo, fok := edit.find_fact_override(ob.ov, eh, .Attribute, attr); fok {
			if fo.deleted || len(fo.values) == 0 { return NULL, .Ok }
			return text_value(h, fo.values[0])
		}
		if bn != tape.NO_NODE { return read_attributes(h, ob.doc_block, bn, attr, true) }
		return NULL, .Ok
	}
	if kind == .Attribute {
		base_attrs := read_attributes(h, ob.doc_block, bn, "", false) or_return if bn != tape.NO_NODE else NULL
		has_override := false
		for f in n.facts {
			if f.kind == .Attribute { has_override = true; break }
		}
		if !has_override { return base_attrs, .Ok }
		out := base_attrs
		if out.kind != .Object {
			release(h, out)
			out = make_object(h, 4) or_return
		}
		defer if status != .Ok { release(h, out) }
		for f in n.facts {
			if f.kind != .Attribute { continue }
			if f.deleted || len(f.values) == 0 {
				object_delete(h, &out, f.attr) or_return
			} else {
				put_key_str(h, &out, f.attr, text_value(h, f.values[0]) or_return) or_return
			}
		}
		if length_of(h, out) == 0 {
			release(h, out)
			return NULL, .Ok
		}
		return out, .Ok
	}
	if kind == .Tag_Number {
		if fo, fok := edit.find_fact_override(ob.ov, eh, .Tag_Number); fok {
			if fo.deleted { return NULL, .Ok }
			return int_value(fo.number), .Ok
		}
		if bn != tape.NO_NODE { return read_base_node_fact(h, ob.doc_block, bn, .Tag_Number) }
		return NULL, .Ok
	}
	if kind == .Tag {
		if fo, fok := edit.find_fact_override(ob.ov, eh, .Tag_Number); fok && !fo.deleted {
			return int_value(fo.number), .Ok
		}
	}
	if fo, fok := edit.find_fact_override(ob.ov, eh, kind); fok {
		if fo.deleted {
			if kind == .Template_Syntax && edit.node_kind(ob.ov, eh) == .String {
				return FALSE, .Ok
			}
			return NULL, .Ok
		}
		#partial switch kind {
		case .Comment, .Comment_Inline, .Comment_Foot:
			if len(fo.values) == 0 { return NULL, .Ok }
			arr := make_array(h, len(fo.values)) or_return
			defer if status != .Ok { release(h, arr) }
			for line in fo.values {
				append_owned(h, &arr, text_value(h, line) or_return) or_return
			}
			return arr, .Ok
		case .Style:
			if fo.style == .None { return NULL, .Ok }
			return text_value(h, tape.STYLE_NAMES[fo.style])
		case .Tag, .Anchor, .Alias, .Formula, .Link:
			if len(fo.values) > 0 { return text_value(h, fo.values[0]) }
			return NULL, .Ok
		case .Template_Syntax:
			if edit.node_kind(ob.ov, eh) != .String { return NULL, .Ok }
			return TRUE if len(fo.values) > 0 && fo.values[0] == "true" else FALSE, .Ok
		}
	}
	if bn != tape.NO_NODE { return read_base_node_fact(h, ob.doc_block, bn, kind, attr, is_attr) }
	if kind == .Style {
		if st := edit.inherited_style(ob.ov, n); st != .None {
			return text_value(h, tape.STYLE_NAMES[st])
		}
	}
	if kind == .Template_Syntax && n.state == .Replaced && n.val.kind == .String {
		if n.base != tape.NO_NODE && ob.ov.base != nil {
			if ob.ov.base.partial != nil && !ob.ov.base.partial.facts {
				h.tainted = true
				return NULL, .Ok
			}
			if tape.template_syntax(ob.ov.base, n.base) {
				return TRUE, .Ok
			}
		}
		return FALSE, .Ok
	}
	return NULL, .Ok
}

// The tag number `nv` holds, false for a number that is no integer in `i64`.
@(private = "file")
tag_number_of :: proc(nv: Value) -> (number: i64, ok: bool) {
	if i, iok := as_i64(nv); iok { return i, true }
	if nu, is_uint, dec, is_big := node_big_int(nv); is_big {
		if is_uint { return i64(nu), nu <= u64(max(i64)) }
		n, nok := strconv.parse_i64_of_base(dec, 10)
		return n, nok && len(dec) > 0
	}
	return 0, false
}

// Writes or deletes a fact directly on handle `eh` inside `ov` (borrowing `nv`).
@(cold)
write_fact_to_handle :: proc(h: ^Heap, ov: ^edit.Overlay, eh: edit.Handle, kind: tape.Fact_Kind, attr: string, is_attr: bool, nv: Value) -> Status {
	if ov == nil || eh == edit.NO_HANDLE {
		return raise_text(h, "invalid overlay handle for fact write")
	}
	nt := type_of(nv)
	edit_err: edit.Error
	switch {
	case nt == .Null || nt == .Absent:
		edit_err = edit.del_fact(ov, eh, kind, attr if is_attr else "")
		if edit_err == nil && kind == .Tag && !is_attr {
			edit_err = edit.del_fact(ov, eh, .Tag_Number)
		}
	case is_attr:
		if len(attr) == 0 { return raise_text(h, "attribute name cannot be empty") }
		vals := [1]string{text_of(nv)}
		edit_err = edit.set_fact(ov, eh, .Attribute, vals[:], attr)
	case kind == .Comment || kind == .Comment_Inline || kind == .Comment_Foot:
		if nt == .String {
			vals := [1]string{text_of(nv)}
			edit_err = edit.set_fact(ov, eh, kind, vals[:], padded = true)
		} else if nt == .Array {
			alloc, n := heap_allocator(h), length_of(h, nv)
			lines := make([dynamic]string, 0, n, alloc)
			owned_vals := make([dynamic]Value, 0, n, alloc)
			defer {
				for lv in owned_vals { release(h, lv) }
				delete(owned_vals)
				delete(lines)
			}
			c := cursor_open(h, nv) or_return
			defer cursor_close(&c)
			for {
				_, elem, more := cursor_next(h, &c) or_return
				if !more { break }
				if _, aerr := append(&owned_vals, elem); aerr != nil { release(h, elem); return fail_memory(h) }
				if _, aerr := append(&lines, text_of(elem)); aerr != nil { return fail_memory(h) }
			}
			if len(lines) == 0 {
				edit_err = edit.del_fact(ov, eh, kind)
			} else {
				edit_err = edit.set_fact(ov, eh, kind, lines[:], padded = true)
			}
		}
	case (kind == .Tag && nt == .Number) || kind == .Tag_Number:
		number, nok := tag_number_of(nv)
		if !nok { return raise_text(h, "a tag number is an integer from -9223372036854775808 to 9223372036854775807") }
		edit_err = edit.set_tag_number(ov, eh, number)
		if edit_err == nil { edit_err = edit.del_fact(ov, eh, .Tag) }
	case kind == .Tag:
		vals := [1]string{text_of(nv)}
		edit_err = edit.set_fact(ov, eh, .Tag, vals[:])
		if edit_err == nil { edit_err = edit.del_fact(ov, eh, .Tag_Number) }
	case kind == .Template_Syntax:
		vals := [1]string{"true" if nt == .True else "false"}
		edit_err = edit.set_fact(ov, eh, kind, vals[:])
	case kind == .Style:
		style, sok := style_named(text_of(nv))
		if !sok {
			sb := strings.builder_make(heap_allocator(h))
			defer strings.builder_destroy(&sb)
			strings.write_string(&sb, "unknown style, the styles are ")
			first := true
			for name, st in tape.STYLE_NAMES {
				if st == .None { continue }
				if !first { strings.write_string(&sb, ", ") }
				strings.write_string(&sb, name)
				first = false
			}
			return raise_text(h, strings.to_string(sb))
		}
		edit_err = edit.set_style(ov, eh, style)
	case:
		vals := [1]string{text_of(nv)}
		edit_err = edit.set_fact(ov, eh, kind, vals[:])
	}
	if edit_err != nil {
		return overlay_fail_edit(h, edit_err)
	}
	return .Ok
}

@(cold)
overlay_write_fact :: #force_no_inline proc(h: ^Heap, v: Value, kind: tape.Fact_Kind, attr: string, is_attr: bool, nv: Value, overlay_depth := 0) -> (res: Value, status: Status) {
	defer release(h, nv)
	cur_v := v
	defer if status != .Ok { release(h, cur_v) }
	cloned, cs := ensure_unique_overlay(h, cur_v, overlay_depth)
	if cs != .Ok {
		cur_v = NULL
		return NULL, cs
	}
	cur_v = cloned
	ob, eh, _, ok := resolve_overlay(cur_v)
	if !ok { return NULL, raise_text(h, "invalid overlay handle for fact write") }
	write_fact_to_handle(h, ob.ov, eh, kind, attr, is_attr, nv) or_return
	ensure_overlay_decoded_scalar(h, ob, eh) or_return
	return cur_v, .Ok
}

// Writes `root_v` onto `target` inside `ov`. When `copy_all_facts` is true, copies both base document
// facts and explicit overlay overrides from `root_v` (and clears stale overrides on `target` when
// assigning a distinct same-base node); when false, copies only explicit overlay fact overrides.
@(require_results)
write_value_to_handle :: proc(
	h: ^Heap,
	ov: ^edit.Overlay,
	target: edit.Handle,
	root_v: Value,
	copy_all_facts := true,
) -> edit.Error {
	if done, err := try_set_leaf_or_ref(h, ov, target, root_v, copy_all_facts); done || err != nil {
		return err
	}
	return write_container_to_handle(h, ov, target, root_v, copy_all_facts)
}

@(private)
overlay_same_base_ref :: proc "contextless" (ov: ^edit.Overlay, v: Value) -> (base: tape.Node_Index, src_n: ^edit.Edit_Node, ok: bool) {
	if v.kind == .Overlay {
		if ob, _, n, valid := resolve_overlay(v); valid && ob.ov.base == ov.base {
			if n.state == .Ancestor && n.base != tape.NO_NODE {
				is_scalar := int(n.base) < len(ob.ov.base.nodes) && ob.ov.base.nodes[n.base].kind < .Array
				if is_scalar || !edit.base_subtree_has_edits(ob.ov, n.base) {
					return n.base, n, true
				}
			}
			if n.state == .Replaced && n.val.kind == .Base_Ref {
				return n.val.base_ref, n, true
			}
		}
		return tape.NO_NODE, nil, false
	}
	if d, at, from_doc := value_doc_origin(v, allow_synthetic = true); from_doc && d != nil && &d.doc == ov.base {
		return at, nil, true
	}
	return tape.NO_NODE, nil, false
}

@(private)
is_leaf_or_provenance :: proc "contextless" (ov: ^edit.Overlay, v: Value, copy_all_facts := true) -> bool {
	if copy_all_facts {
		if _, src_n, ok := overlay_same_base_ref(ov, v); ok && (src_n == nil || len(src_n.facts) == 0) {
			return true
		}
	}
	t := type_of(v)
	return t != .Array && t != .Object
}

@(private)
copy_overlay_node_facts :: proc(ov: ^edit.Overlay, dst: edit.Handle, src_n: ^edit.Edit_Node) -> edit.Error {
	for f in src_n.facts {
		if f.deleted {
			edit.del_fact(ov, dst, f.kind, f.attr) or_return
		} else {
			#partial switch f.kind {
			case .Tag_Number:
				edit.set_tag_number(ov, dst, f.number) or_return
			case .Style:
				edit.set_style(ov, dst, f.style) or_return
			case:
				edit.set_fact(ov, dst, f.kind, f.values, f.attr, f.padded) or_return
			}
		}
	}
	return nil
}

@(private = "file")
copy_value_facts :: proc(ov: ^edit.Overlay, dst: edit.Handle, v: Value, copy_all_facts: bool) -> edit.Error {
	if v.kind == .Overlay {
		if ob, eh, sn, sok := resolve_overlay(v); sok {
			if copy_all_facts {
				if bn := edit.node_base_container(sn); bn != tape.NO_NODE && ob.doc_block != nil {
					edit.copy_doc_facts(ov, dst, &ob.doc_block.doc, bn, skip_existing = false) or_return
				}
			}
			if len(sn.facts) > 0 && (ob.ov != ov || eh != dst) {
				copy_overlay_node_facts(ov, dst, sn) or_return
			}
		}
		return nil
	}
	if copy_all_facts {
		if d, at, from_doc := value_doc_origin(v, allow_synthetic = true); from_doc && d != nil {
			return edit.copy_doc_facts(ov, dst, &d.doc, at, skip_existing = false)
		}
	}
	return nil
}

@(private = "file")
is_neg_zero :: #force_inline proc(v: Value) -> bool {
	return v.kind != .Int && v.kind != .Big && transmute(u64)as_f64(v) == 0x8000_0000_0000_0000
}

@(private = "file")
doc_node_is_float :: #force_inline proc(doc: ^tape.Document, at: tape.Node_Index) -> bool {
	n, nok := tape.node_number(doc, at)
	if !nok || n.kind != .Float { return false }
	if form, fok := tape.number_form(doc, at); fok && is_plain_int_form(form) {
		return false
	}
	return true
}

@(private = "file")
node_is_float :: #force_inline proc(v: Value) -> bool {
	return v.kind == .Node && doc_node_is_float(&(^Doc_Block)(v.p).doc, tape.Node_Index(v.n))
}

@(private = "file")
overlay_base_is_float :: #force_inline proc(v: Value) -> bool {
	if ob, _, sn, sok := resolve_overlay(v); sok && ob.doc_block != nil {
		if bn := edit.node_base_container(sn); bn != tape.NO_NODE {
			return doc_node_is_float(&ob.doc_block.doc, bn)
		}
	}
	return false
}

@(private)
try_set_leaf_or_ref :: proc(h: ^Heap, ov: ^edit.Overlay, target: edit.Handle, v: Value, copy_all_facts := true) -> (done: bool, err: edit.Error) {
	if copy_all_facts {
		if base, src_n, ok := overlay_same_base_ref(ov, v); ok {
			tn, tok := edit.get_node(ov, target)
			if tok && (src_n == nil || src_n != tn) && len(tn.facts) > 0 {
				edit.clear_facts(ov, target)
			}
			if tok && tn.state == .Ancestor && tn.base == base {
				if src_n != nil && src_n != tn { copy_overlay_node_facts(ov, target, src_n) or_return }
				return true, nil
			}
			edit.set(ov, target, edit.val_base_ref(base)) or_return
			if src_n != nil && len(src_n.facts) > 0 {
				copy_overlay_node_facts(ov, target, src_n) or_return
			}
			return true, nil
		}
	}
	switch type_of(v) {
	case .Absent, .Null: edit.set(ov, target, edit.val_null()) or_return
	case .False:         edit.set(ov, target, edit.val_bool(false)) or_return
	case .True:          edit.set(ov, target, edit.val_bool(true)) or_return
	case .Number:
		preserve_float := ov.base != nil && ov.base.format != nil && .Preserve_Float in ov.base.format.caps
		if preserve_float && v.kind == .Overlay {
			if _, _, sn, sok := resolve_overlay(v); sok && sn.state == .Replaced {
				#partial switch sn.val.kind {
				case .Int:         edit.set(ov, target, edit.val_int(sn.val.i)) or_return
				case .Uint:        edit.set(ov, target, edit.Edit_Value{kind = .Uint, u = sn.val.u}) or_return
				case .Float:       edit.set(ov, target, edit.val_float(sn.val.f)) or_return
				case .Number_Text: edit.set(ov, target, edit.val_number_text(sn.val.text)) or_return
				case:              edit.set(ov, target, edit.val_float(as_f64(v))) or_return
				}
				copy_value_facts(ov, target, v, copy_all_facts) or_return
				return true, nil
			}
		}
		if is_neg_zero(v) {
			edit.set(ov, target, edit.val_float(as_f64(v))) or_return
		} else {
			i: i64
			iok: bool
			if preserve_float {
				i, iok = as_exact_i64(v)
			} else {
				i, iok = as_i64(v)
			}
			if iok {
				edit.set(ov, target, edit.val_int(i)) or_return
			} else if v.kind == .Big || ((!preserve_float || (v.kind != .Double && !overlay_base_is_float(v) && !node_is_float(v))) && is_integer(v)) {
				buf := make([dynamic]u8, 0, 32, heap_allocator(h))
				defer delete(buf)
				if write_json(h, &buf, v) != .Ok { return true, status_to_edit_err(h) }
				edit.set(ov, target, edit.val_number_text(string(buf[:]))) or_return
			} else {
				edit.set(ov, target, edit.val_float(as_f64(v))) or_return
			}
		}
	case .String:        edit.set(ov, target, edit.val_string(text_of(v))) or_return
	case .Bytes:         edit.set(ov, target, edit.val_bytes(bytes_of(v))) or_return
	case .Array, .Object: return false, nil
	}
	copy_value_facts(ov, target, v, copy_all_facts) or_return
	return true, nil
}

@(private)
write_container_to_handle :: proc(h: ^Heap, ov: ^edit.Overlay, target: edit.Handle, root_v: Value, copy_all_facts := true) -> edit.Error {
	alloc := heap_allocator(h)
	Frame :: struct {
		v:               Value,
		c:               Cursor,
		is_obj, has_key: bool,
		elems:           [dynamic]edit.Handle,
		entries:         [dynamic]edit.Object_Entry,
		key:             string,
	}
	drop_frame :: proc(h: ^Heap, alloc: runtime.Allocator, f: ^Frame) {
		cursor_close(&f.c)
		release(h, f.v)
		delete(f.elems)
		for e in f.entries { delete(e.key, alloc) }
		delete(f.entries)
		if f.has_key { delete(f.key, alloc) }
	}
	push_frame :: proc(h: ^Heap, alloc: runtime.Allocator, stack: ^[dynamic]Frame, v: Value, key: string, has_key: bool) -> edit.Error {
		c, s := cursor_open(h, v)
		if s != .Ok {
			release(h, v)
			if has_key { delete(key, alloc) }
			return status_to_edit_err(h)
		}
		f := Frame{v = v, c = c, is_obj = type_of(v) == .Object, elems = make([dynamic]edit.Handle, alloc), entries = make([dynamic]edit.Object_Entry, alloc), key = key, has_key = has_key}
		if _, aerr := append(stack, f); aerr != nil {
			drop_frame(h, alloc, &f)
			return aerr
		}
		return nil
	}
	attach_child :: proc(alloc: runtime.Allocator, f: ^Frame, key: string, has_key: bool, ch: edit.Handle) -> edit.Error {
		if f.is_obj {
			if _, aerr := append(&f.entries, edit.Object_Entry{key = key, value = ch}); aerr != nil {
				delete(key, alloc)
				return aerr
			}
			return nil
		}
		if has_key { delete(key, alloc) }
		if _, aerr := append(&f.elems, ch); aerr != nil { return aerr }
		return nil
	}
	stack := make([dynamic]Frame, 0, 16, alloc)
	defer {
		for &f in stack { drop_frame(h, alloc, &f) }
		delete(stack)
	}
	push_frame(h, alloc, &stack, retain(root_v), "", false) or_return

	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		k, x, more, ns := cursor_next(h, &f.c)
		if ns != .Ok { return status_to_edit_err(h) }
		if !more {
			is_root := len(stack) == 1
			val := edit.val_object(f.entries[:]) if f.is_obj else edit.val_array(f.elems[:])
			nh := target
			if is_root { edit.set(ov, target, val) or_return } else { nh = edit.new_node(ov, val) or_return }
			copy_value_facts(ov, nh, f.v, copy_all_facts) or_return
			pk, has_pk := f.key, f.has_key
			f.has_key = false
			drop_frame(h, alloc, f)
			pop(&stack)
			if is_root { return nil }
			attach_child(alloc, &stack[len(stack) - 1], pk, has_pk, nh) or_return
			continue
		}
		ks: string
		if f.is_obj {
			ks_buf, kerr := make([]u8, len(text_of(k)), alloc)
			if kerr != nil { release(h, k); release(h, x); return kerr }
			copy(ks_buf, text_of(k))
			ks = string(ks_buf)
			release(h, k)
		}
		ch, ch_err := edit.new_node(ov, edit.val_null())
		if ch_err != nil {
			if f.is_obj { delete(ks, alloc) }
			release(h, x)
			return ch_err
		}
		done, lerr := try_set_leaf_or_ref(h, ov, ch, x, copy_all_facts)
		if lerr != nil {
			edit.discard_node(ov, ch)
			if f.is_obj { delete(ks, alloc) }
			release(h, x)
			return lerr
		}
		if done {
			release(h, x)
			attach_child(alloc, f, ks, f.is_obj, ch) or_return
			continue
		}
		edit.discard_node(ov, ch)
		push_frame(h, alloc, &stack, x, ks, f.is_obj) or_return
	}
	return nil
}

@(private = "file")
write_handle_via_tmp :: proc(h: ^Heap, ov: ^edit.Overlay, target: edit.Handle, x: Value) -> edit.Error {
	tmp_h := edit.new_node(ov, edit.val_null()) or_return
	if werr := write_value_to_handle(h, ov, tmp_h, x); werr != nil { edit.discard_node(ov, tmp_h); return werr }
	if merr := edit.move_node_payload(ov, target, tmp_h); merr != nil { edit.discard_node(ov, tmp_h); return merr }
	return nil
}

@(private)
collapse_grouped_xml_member :: proc(h: ^Heap, ov: ^edit.Overlay, parent_h: edit.Handle, key: string, first_base_idx: int, has_base: bool, target_h: edit.Handle, xv: Value) -> edit.Error {
	if !has_base && target_h != edit.NO_HANDLE { return write_handle_via_tmp(h, ov, target_h, xv) }
	tmp_h := edit.new_node(ov, edit.val_null()) or_return
	ok := false
	defer if !ok { edit.discard_node(ov, tmp_h) }
	write_value_to_handle(h, ov, tmp_h, xv) or_return
	edit.del_all_members(ov, parent_h, key) or_return
	ih := edit.insert_member(ov, parent_h, first_base_idx, key, edit.val_null()) or_return
	edit.move_node_payload(ov, ih, tmp_h) or_return
	ok = true
	return nil
}

@(private, cold, require_results)
overlay_set_at :: proc(h: ^Heap, t: Value, key: string, idx: int, is_member: bool, x: Value) -> (res: Value, status: Status) {
	defer release(h, x)
	defer if status != .Ok { release(h, t) }
	ob, eh, tn, ok := resolve_overlay(t)
	if !ok { return NULL, raise_text(h, "invalid overlay handle") }
	cur_h: edit.Handle
	cur_b := tape.NO_NODE
	found: bool
	if is_member {
		cur_h, cur_b, found = edit.lookup_member(ob.ov, eh, key)
		if bn := edit.node_base_container(tn); bn != tape.NO_NODE && groups_names(ob.doc_block, u32(bn)) {
			alloc := heap_allocator(h)
			members, owned_keys, merr := edit.effective_members(ob.ov, eh, alloc)
			if merr != nil {
				return NULL, overlay_fail_edit(h, merr)
			}
			defer edit.destroy_effective_members(members, owned_keys, alloc)
			sibs := make([dynamic]Grouped_Slot, 0, 4, alloc)
			defer delete(sibs)
			has_base, first_base_idx, rep_arr_h := false, -1, edit.NO_HANDLE
			for m in members {
				if m.key != key { continue }
				if _, aerr := append(&sibs, Grouped_Slot{handle = m.handle, base_val = m.base_val}); aerr != nil {
					return NULL, fail_memory(h)
				}
				if m.base_val != tape.NO_NODE && !m.is_inserted && !has_base { has_base, first_base_idx = true, m.base_idx }
				if rep_arr_h == edit.NO_HANDLE {
					if _, is_arr := replaced_array_elems(ob.ov, m.handle); is_arr { rep_arr_h = m.handle }
				}
			}
			if rep_arr_h != edit.NO_HANDLE || len(sibs) > 1 {
				if rerr := reconcile_grouped_slots(h, ob.ov, eh, key, x, sibs[:], has_base, first_base_idx, rep_arr_h, alloc); rerr != nil {
					return NULL, overlay_fail_edit(h, rerr)
				}
				return t, .Ok
			}
		}
	} else {
		cur_h, cur_b, found = edit.lookup_element(ob.ov, eh, idx)
	}
	if x.kind == .Overlay && (^Overlay_Block)(x.p).ov == ob.ov && found && cur_h != edit.NO_HANDLE && cur_h.idx == x.n {
		return t, .Ok
	}
	if found {
		sh := cur_h
		if sh == edit.NO_HANDLE && cur_b != tape.NO_NODE {
			step := tape.Step(tape.Name(key)) if is_member else tape.Step(tape.Index(idx))
			herr: edit.Error
			sh, herr = edit.child_handle_for_edit(ob.ov, eh, step, cur_h, cur_b)
			if herr != nil { return NULL, overlay_fail_edit(h, herr) }
		}
		if sh != edit.NO_HANDLE {
			if rerr := reconcile_node(h, ob.ov, sh, cur_b, x); rerr != nil { return NULL, overlay_fail_edit(h, rerr) }
			return t, .Ok
		}
	}
	tmp_h, terr := edit.new_node(ob.ov, edit.val_null())
	if terr != nil { return NULL, overlay_fail_edit(h, terr) }
	if werr := write_value_to_handle(h, ob.ov, tmp_h, x); werr != nil { edit.discard_node(ob.ov, tmp_h); return NULL, overlay_fail_edit(h, werr) }
	ch: edit.Handle
	serr: edit.Error
	if is_member {
		ch, serr = edit.set_member(ob.ov, eh, key, edit.val_null())
	} else {
		ch, serr = edit.set_element(ob.ov, eh, idx, edit.val_null())
	}
	if serr != nil { edit.discard_node(ob.ov, tmp_h); return NULL, overlay_fail_edit(h, serr) }
	if merr := edit.move_node_payload(ob.ov, ch, tmp_h); merr != nil { edit.discard_node(ob.ov, tmp_h); return NULL, overlay_fail_edit(h, merr) }
	return t, .Ok
}

@(private, cold, require_results)
overlay_del_members :: #force_no_inline proc(h: ^Heap, t: Value, keys: []Value) -> (res: Value, status: Status) {
	defer if status != .Ok { release(h, t) }
	ob, eh, _, ok := resolve_overlay(t)
	if !ok { return NULL, raise_text(h, "invalid overlay handle") }
	for k in keys {
		if derr := edit.del_member(ob.ov, eh, text_of(k)); derr != nil { return NULL, overlay_fail_edit(h, derr) }
	}
	return t, .Ok
}

@(private, cold, require_results)
overlay_del_elements :: #force_no_inline proc(h: ^Heap, t: Value, gone: []bool) -> (res: Value, status: Status) {
	defer if status != .Ok { release(h, t) }
	ob, eh, _, ok := resolve_overlay(t)
	if !ok { return NULL, raise_text(h, "invalid overlay handle") }
	for i := len(gone) - 1; i >= 0; i -= 1 {
		if gone[i] {
			if derr := edit.del_element(ob.ov, eh, i); derr != nil { return NULL, overlay_fail_edit(h, derr) }
		}
	}
	return t, .Ok
}
