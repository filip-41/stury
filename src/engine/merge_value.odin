package engine

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Clones any subtree (plus semantic facts/styles/attributes, and optional comments) from `src_doc`
// into an existing `edit.Overlay` handle (`target_h`) using an explicit stack bounded by `max_depth`.

@(private = "file")
decode_token_owned :: proc(doc: ^tape.Document, t: tape.Token, alloc: runtime.Allocator) -> (s: string, err: runtime.Allocator_Error) {
	scratch: [256]u8 = ---
	text, owned, st := tape.decode_text(doc, t, scratch[:], alloc)
	if st == .Out_Of_Memory {
		return "", .Out_Of_Memory
	}
	if len(owned) > 0 {
		return string(owned), nil
	}
	if len(text) == 0 {
		return "", nil
	}
	out := make([]u8, len(text), alloc) or_return
	copy(out, text)
	return string(out), nil
}

@(private = "file")
decode_bytes_owned :: proc(doc: ^tape.Document, t: tape.Token, alloc: runtime.Allocator) -> (b: []u8, err: runtime.Allocator_Error) {
	scratch: [256]u8 = ---
	text, owned, st := tape.decode_text(doc, t, scratch[:], alloc)
	if st == .Out_Of_Memory {
		return nil, .Out_Of_Memory
	}
	if len(owned) > 0 {
		return owned, nil
	}
	if len(text) == 0 {
		return nil, nil
	}
	out := make([]u8, len(text), alloc) or_return
	copy(out, text)
	return out, nil
}

@(private)
doc_number_edit_value :: proc(doc: ^tape.Document, at: tape.Node_Index, alloc: runtime.Allocator) -> (val: edit.Edit_Value, owned_text: string, err: runtime.Allocator_Error) {
	t := doc.nodes[at]
	if doc.format != nil && doc.format.number != nil {
		num := doc.format.number(doc.src, t)
		switch num.kind {
		case .Int:
			return edit.val_int(i64(num.bits)), "", nil
		case .Uint:
			return edit.Edit_Value{kind = .Uint, u = num.bits}, "", nil
		case .Float:
			if .Binary not_in doc.format.caps {
				if raw := tape.span_bytes(doc, t.lo, t.n); len(raw) > 0 {
					cp := make([]u8, len(raw), alloc) or_return
					copy(cp, raw)
					return edit.val_number_text(string(cp)), string(cp), nil
				}
			}
			return edit.val_float(transmute(f64)num.bits), "", nil
		case .Wide:
			if doc.format == nil || .Binary not_in doc.format.caps {
				if raw := tape.span_bytes(doc, t.lo, t.n); len(raw) > 0 {
					cp := make([]u8, len(raw), alloc) or_return
					copy(cp, raw)
					return edit.val_number_text(string(cp)), string(cp), nil
				}
			}
			// Never pass raw binary wire bytes to val_number_text.
			return edit.val_int(0), "", nil
		}
	}
	if doc.format == nil || .Binary not_in doc.format.caps {
		if raw := tape.span_bytes(doc, t.lo, t.n); len(raw) > 0 {
			cp := make([]u8, len(raw), alloc) or_return
			copy(cp, raw)
			return edit.val_number_text(string(cp)), string(cp), nil
		}
	}
	return edit.val_int(0), "", nil
}

@(private)
copy_node_facts_to_overlay :: proc(
	ov: ^edit.Overlay,
	src_doc: ^tape.Document,
	src_node: tape.Node_Index,
	target: edit.Handle,
	copy_comments: bool,
	alloc: runtime.Allocator,
) -> edit.Error {
	if src_doc == nil || uint(src_node) >= uint(len(src_doc.nodes)) {
		return nil
	}
	if copy_comments {
		if st := tape.style(src_doc, src_node); st != .None {
			edit.set_style(ov, target, st) or_return
		}
	}
	if tape.template_syntax(src_doc, src_node) {
		val := [1]string{"true"}
		edit.set_fact(ov, target, .Template_Syntax, val[:], padded = false) or_return
	}
	facts := tape.facts_of(src_doc, src_node)
	if len(facts) == 0 {
		return nil
	}
	for fk in ([?]tape.Fact_Kind{.Comment, .Comment_Inline, .Comment_Foot, .Directive, .Instruction, .Instruction_Foot, .Doctype, .Tag, .Tag_Number, .Attribute}) {
		is_comment := fk == .Comment || fk == .Comment_Inline || fk == .Comment_Foot
		if is_comment && !copy_comments {
			continue
		}
		if fk == .Attribute {
			for f in facts {
				if f.kind != .Attribute { continue }
				name_tok, val_tok := tape.attribute(src_doc, f)
				attr_name := decode_token_owned(src_doc, name_tok, alloc) or_return
				defer delete(attr_name, alloc)
				attr_val := decode_token_owned(src_doc, val_tok, alloc) or_return
				defer delete(attr_val, alloc)
				vals := [1]string{attr_val}
				edit.set_fact(ov, target, .Attribute, vals[:], attr = attr_name, padded = false) or_return
			}
			continue
		}
		if fk == .Tag_Number {
			for f in facts {
				if f.kind != .Tag_Number { continue }
				if fn, ok := tape.fact_number(src_doc, f); ok {
					switch fn.kind {
					case .Int:  edit.set_tag_number(ov, target, i64(fn.bits)) or_return
					case .Uint: edit.set_tag_number(ov, target, i64(fn.bits)) or_return
					case .Float, .Wide:
					}
				}
			}
			continue
		}
		lines: [dynamic]string
		lines.allocator = alloc
		defer {
			for s in lines { delete(s, alloc) }
			delete(lines)
		}
		for f in facts {
			if f.kind != fk { continue }
			raw := tape.span_bytes(src_doc, f.lo, f.n)
			s := make([]u8, len(raw), alloc) or_return
			copy(s, raw)
			if _, aerr := append(&lines, string(s)); aerr != nil {
				delete(s, alloc)
				return aerr
			}
		}
		if len(lines) > 0 {
			edit.set_fact(ov, target, fk, lines[:], padded = is_comment) or_return
		}
	}
	return nil
}

@(private = "file")
edit_value_for_node :: proc(src_doc: ^tape.Document, at: tape.Node_Index, alloc: runtime.Allocator) -> (val: edit.Edit_Value, owned_str: string, owned_bytes: []u8, is_container: bool, err: runtime.Allocator_Error) {
	t := src_doc.nodes[at]
	#partial switch t.kind {
	case .Null:
		return edit.val_null(), "", nil, false, nil
	case .False:
		return edit.val_bool(false), "", nil, false, nil
	case .True:
		return edit.val_bool(true), "", nil, false, nil
	case .Number:
		nv, own := doc_number_edit_value(src_doc, at, alloc) or_return
		return nv, own, nil, false, nil
	case .String, .Plain:
		s := decode_token_owned(src_doc, t, alloc) or_return
		return edit.val_string(s), s, nil, false, nil
	case .Bytes:
		b := decode_bytes_owned(src_doc, t, alloc) or_return
		return edit.val_bytes(b), "", b, false, nil
	case .Array:
		return edit.val_array(nil), "", nil, true, nil
	case .Object:
		return edit.val_object(nil), "", nil, true, nil
	case:
		return edit.val_null(), "", nil, false, nil
	}
}

// Writes the value of `src_doc[node]` onto `target_h` (always copying semantic facts; comments only when `copy_comments`).
@(private, require_results)
overlay_assign_from_doc :: proc(
	ov: ^edit.Overlay,
	target_h: edit.Handle,
	src_doc: ^tape.Document,
	node: tape.Node_Index,
	copy_comments: bool,
	cur_depth, max_depth: int,
	alloc: runtime.Allocator,
) -> edit.Error {
	if src_doc == nil || uint(node) >= uint(len(src_doc.nodes)) {
		return edit.refuse(.Bad_Handle, "source node out of range")
	}
	v, os, ob, is_c := edit_value_for_node(src_doc, node, alloc) or_return
	defer {
		if len(os) > 0 { delete(os, alloc) }
		if len(ob) > 0 { delete(ob, alloc) }
	}
	edit.set(ov, target_h, v) or_return
	copy_node_facts_to_overlay(ov, src_doc, node, target_h, copy_comments, alloc) or_return
	if !is_c {
		return nil
	}
	return populate_container_from_doc(ov, target_h, src_doc, node, copy_comments, cur_depth, max_depth, alloc)
}

@(private = "file", require_results)
populate_container_from_doc :: proc(
	ov: ^edit.Overlay,
	root_h: edit.Handle,
	src_doc: ^tape.Document,
	root_node: tape.Node_Index,
	copy_comments: bool,
	start_depth, max_depth: int,
	alloc: runtime.Allocator,
) -> edit.Error {
	if start_depth >= max_depth {
		return tape.Exceeded{kind = .Depth}
	}
	Frame :: struct {
		dst:    edit.Handle,
		is_obj: bool,
		ch:     tape.Children,
		has_ch: bool,
		depth:  int,
	}
	idx: tape.Doc_Index
	idx.allocator = alloc
	defer tape.destroy_index(&idx)
	r := tape.Reader{doc = src_doc, index = &idx}

	stack := make([dynamic]Frame, 0, 16, alloc) or_return
	defer {
		for &fr in stack {
			if fr.has_ch {
				tape.destroy_children(&fr.ch)
			}
		}
		delete(stack)
	}

	rch, rp, rcerr := tape.children(r, root_node, alloc)
	if rcerr != nil {
		return rcerr
	}
	if rp != .Found {
		return nil
	}
	if _, aerr := append(&stack, Frame{
		dst    = root_h,
		is_obj = src_doc.nodes[root_node].kind == .Object,
		ch     = rch,
		has_ch = true,
		depth  = start_depth + 1,
	}); aerr != nil {
		tape.destroy_children(&rch)
		return aerr
	}

	for len(stack) > 0 {
		fr := &stack[len(stack) - 1]
		kn, vn, np := tape.next_child(r, &fr.ch)
		if np != .Found {
			if fr.has_ch {
				tape.destroy_children(&fr.ch)
				fr.has_ch = false
			}
			pop(&stack)
			continue
		}
		cv, cos, cob, is_c := edit_value_for_node(src_doc, vn, alloc) or_return
		ch_h: edit.Handle
		if fr.is_obj {
			key_tok := src_doc.nodes[kn] if kn != tape.NO_NODE else tape.cell_key(r, fr.ch)
			ks, kerr := decode_token_owned(src_doc, key_tok, alloc)
			if kerr != nil {
				if len(cos) > 0 { delete(cos, alloc) }
				if len(cob) > 0 { delete(cob, alloc) }
				return kerr
			}
			ch_err: edit.Error
			ch_h, ch_err = edit.insert_member(ov, fr.dst, -1, ks, cv)
			if len(ks) > 0 { delete(ks, alloc) }
			if len(cos) > 0 { delete(cos, alloc) }
			if len(cob) > 0 { delete(cob, alloc) }
			if ch_err != nil { return ch_err }
		} else {
			ch_err: edit.Error
			ch_h, ch_err = edit.insert_element(ov, fr.dst, -1, cv)
			if len(cos) > 0 { delete(cos, alloc) }
			if len(cob) > 0 { delete(cob, alloc) }
			if ch_err != nil { return ch_err }
		}
		copy_node_facts_to_overlay(ov, src_doc, vn, ch_h, copy_comments, alloc) or_return
		if is_c {
			if fr.depth >= max_depth {
				return tape.Exceeded{kind = .Depth}
			}
			cch, cp, ccerr := tape.children(r, vn, alloc)
			if ccerr != nil {
				return ccerr
			}
			if cp == .Found {
				if _, aerr := append(&stack, Frame{
					dst    = ch_h,
					is_obj = src_doc.nodes[vn].kind == .Object,
					ch     = cch,
					has_ch = true,
					depth  = fr.depth + 1,
				}); aerr != nil {
					tape.destroy_children(&cch)
					return aerr
				}
			}
		}
	}
	return nil
}

@(private, require_results)
overlay_set_member_from_doc :: proc(
	ov: ^edit.Overlay,
	obj_h: edit.Handle,
	key: string,
	src_doc: ^tape.Document,
	node: tape.Node_Index,
	copy_comments: bool,
	cur_depth, max_depth: int,
	alloc: runtime.Allocator,
) -> edit.Error {
	cv, cos, cob, is_c := edit_value_for_node(src_doc, node, alloc) or_return
	defer {
		if len(cos) > 0 { delete(cos, alloc) }
		if len(cob) > 0 { delete(cob, alloc) }
	}
	ch_h := edit.set_member(ov, obj_h, key, cv) or_return
	copy_node_facts_to_overlay(ov, src_doc, node, ch_h, copy_comments, alloc) or_return
	if !is_c {
		return nil
	}
	return populate_container_from_doc(ov, ch_h, src_doc, node, copy_comments, cur_depth, max_depth, alloc)
}

@(private, require_results)
overlay_insert_member_from_doc :: proc(
	ov: ^edit.Overlay,
	obj_h: edit.Handle,
	at: int,
	key: string,
	src_doc: ^tape.Document,
	node: tape.Node_Index,
	copy_comments: bool,
	cur_depth, max_depth: int,
	alloc: runtime.Allocator,
) -> edit.Error {
	cv, cos, cob, is_c := edit_value_for_node(src_doc, node, alloc) or_return
	defer {
		if len(cos) > 0 { delete(cos, alloc) }
		if len(cob) > 0 { delete(cob, alloc) }
	}
	ch_h := edit.insert_member(ov, obj_h, at, key, cv) or_return
	copy_node_facts_to_overlay(ov, src_doc, node, ch_h, copy_comments, alloc) or_return
	if !is_c {
		return nil
	}
	return populate_container_from_doc(ov, ch_h, src_doc, node, copy_comments, cur_depth, max_depth, alloc)
}

@(private, require_results)
overlay_set_element_from_doc :: proc(
	ov: ^edit.Overlay,
	arr_h: edit.Handle,
	index: int,
	src_doc: ^tape.Document,
	node: tape.Node_Index,
	copy_comments: bool,
	cur_depth, max_depth: int,
	alloc: runtime.Allocator,
) -> edit.Error {
	cv, cos, cob, is_c := edit_value_for_node(src_doc, node, alloc) or_return
	defer {
		if len(cos) > 0 { delete(cos, alloc) }
		if len(cob) > 0 { delete(cob, alloc) }
	}
	ch_h := edit.set_element(ov, arr_h, index, cv) or_return
	copy_node_facts_to_overlay(ov, src_doc, node, ch_h, copy_comments, alloc) or_return
	if !is_c {
		return nil
	}
	return populate_container_from_doc(ov, ch_h, src_doc, node, copy_comments, cur_depth, max_depth, alloc)
}

@(private, require_results)
overlay_insert_element_from_doc :: proc(
	ov: ^edit.Overlay,
	arr_h: edit.Handle,
	at: int,
	src_doc: ^tape.Document,
	node: tape.Node_Index,
	copy_comments: bool,
	cur_depth, max_depth: int,
	alloc: runtime.Allocator,
) -> edit.Error {
	cv, cos, cob, is_c := edit_value_for_node(src_doc, node, alloc) or_return
	defer {
		if len(cos) > 0 { delete(cos, alloc) }
		if len(cob) > 0 { delete(cob, alloc) }
	}
	ch_h := edit.insert_element(ov, arr_h, at, cv) or_return
	copy_node_facts_to_overlay(ov, src_doc, node, ch_h, copy_comments, alloc) or_return
	if !is_c {
		return nil
	}
	return populate_container_from_doc(ov, ch_h, src_doc, node, copy_comments, cur_depth, max_depth, alloc)
}
