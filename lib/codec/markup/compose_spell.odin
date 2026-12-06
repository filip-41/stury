package markup

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Iterative direct-to-output markup element and content speller (zero native recursion,
// zero intermediate child buffers).

@(private)
Spell_Op :: enum u8 {
	Content,
	Element,
	Element_One,
	Close_Element,
	Raw_Text_Run,
}

@(private)
Spell_Flag :: enum u8 {
	Check_Name,
	Disallow_Array,
	Void,
	Void_Foot_Err,
	Has_Foot,
	Has_Foot_Override,
	Has_Base_Foot,
}

@(private)
Spell_Flags :: bit_set[Spell_Flag; u8]

@(private)
Spell_Frame :: struct {
	op:            Spell_Op,
	flags:         Spell_Flags,
	name:          string,
	val_h:         edit.Handle,
	base_node:     tape.Node_Index,
	vn:            ^edit.Edit_Node,
	bv:            tape.Node_Index,
	content_start: int,
}

@(private = "file")
try_copy_base_content :: proc(cx: ^Markup_Cx, bv: tape.Node_Index, out: ^[dynamic]u8) -> (copied: bool, err: runtime.Allocator_Error) {
	if bv == tape.NO_NODE || uint(bv) >= uint(len(cx.doc.nodes)) || edit.base_subtree_has_edits(cx.ov, bv) {
		return false, nil
	}
	if is_text_run(cx.doc, bv) {
		bn := cx.doc.nodes[bv]
		append(out, ..cx.src[bn.lo : bn.lo + u64(bn.n)]) or_return
		return true, nil
	}
	bel := cx.spec.element(cx.doc, bv)
	if bel.empty { return true, nil }
	if !has_base_fact(cx.doc, bv, .Comment_Foot) && bel.open <= bel.close && bel.close <= u64(len(cx.src)) {
		append(out, ..cx.src[bel.open:bel.close]) or_return
		return true, nil
	}
	return false, nil
}

@(private)
spell_markup_content :: #force_inline proc(cx: ^Markup_Cx, val_h: edit.Handle, base_node: tape.Node_Index, out: ^[dynamic]u8) -> edit.Error {
	return spell_markup_run(cx, {op = .Content, val_h = val_h, base_node = base_node}, out)
}

@(private)
spell_markup_element :: #force_inline proc(cx: ^Markup_Cx, name: string, val_h: edit.Handle, out: ^[dynamic]u8) -> edit.Error {
	return spell_markup_run(cx, {op = .Element, name = name, val_h = val_h}, out)
}

@(private)
spell_markup_run :: proc(cx: ^Markup_Cx, initial: Spell_Frame, out: ^[dynamic]u8) -> edit.Error {
	stack := make([dynamic]Spell_Frame, 0, 16, cx.allocator) or_return
	append(&stack, initial) or_return

	for len(stack) > 0 {
		f := pop(&stack)
		switch f.op {
		case .Raw_Text_Run:
			bn := cx.doc.nodes[f.base_node]
			append(out, ..cx.src[bn.lo : bn.lo + u64(bn.n)]) or_return

		case .Content:
			if cx.spec.is_void == nil {
				if f.val_h != edit.NO_HANDLE {
					if vn, ok := edit.get_node(cx.ov, f.val_h); ok {
						if vn.state == .Replaced && vn.val.kind == .Raw {
							cx.spec.spell_content(cx.spec.data, cx.ov, f.val_h, f.base_node, out) or_return
							continue
						}
						if vn.state == .Replaced && vn.val.kind == .Base_Ref {
							if try_copy_base_content(cx, vn.val.base_ref, out) or_return { continue }
						}
						if edit.node_kind(cx.ov, f.val_h) == .Object {
							ms, _ := edit.effective_members(cx.ov, f.val_h, cx.allocator) or_return
							#reverse for m in ms {
								if m.key == tape.TEXT_KEY {
									if mk := effective_kind(cx, m.handle, m.base_val); mk == .Array || mk == .Object {
										return edit.refuse(.Text_Markup, "cannot insert element or array as #text", f.base_node)
									}
									if m.handle == edit.NO_HANDLE && m.base_val != tape.NO_NODE && is_text_run(cx.doc, m.base_val) {
										append(&stack, Spell_Frame{op = .Raw_Text_Run, base_node = m.base_val}) or_return
									} else {
										append(&stack, Spell_Frame{op = .Content, val_h = m.handle, base_node = m.base_val}) or_return
									}
								} else if m.handle != edit.NO_HANDLE {
									append(&stack, Spell_Frame{op = .Element, name = m.key, val_h = m.handle}) or_return
								} else {
									append(&stack, Spell_Frame{op = .Element_One, flags = {.Check_Name}, name = m.key, val_h = edit.NO_HANDLE, base_node = m.base_val}) or_return
								}
							}
							continue
						}
					}
				} else if try_copy_base_content(cx, f.base_node, out) or_return {
					continue
				}
			}
			cx.spec.spell_content(cx.spec.data, cx.ov, f.val_h, f.base_node, out) or_return

		case .Element:
			if !cx.spec.is_name(transmute([]u8)f.name) {
				return edit.refuse(.Bad_Name, "invalid markup element name")
			}
			if edit.node_kind(cx.ov, f.val_h) == .Array {
				elems := edit.effective_elements(cx.ov, f.val_h, cx.allocator) or_return
				if len(elems) == 0 {
					return edit.refuse(.Empty_Markup_Array, "markup element cannot be replaced by an empty array")
				}
				#reverse for e in elems {
					append(&stack, Spell_Frame{op = .Element_One, flags = {.Disallow_Array}, name = f.name, val_h = e.handle, base_node = e.base}) or_return
				}
				continue
			}
			f.base_node = tape.NO_NODE
			fallthrough

		case .Element_One:
			if .Disallow_Array in f.flags && effective_kind(cx, f.val_h, f.base_node) == .Array {
				return edit.refuse(.Nested_Markup_Array, "markup does not support nested arrays")
			}
			if .Check_Name in f.flags && !cx.spec.is_name(transmute([]u8)f.name) {
				return edit.refuse(.Bad_Name, "invalid markup element name")
			}
			vn, _ := edit.get_node(cx.ov, f.val_h)
			bv := edit.node_base_container(vn) if vn != nil else f.base_node
			valid_bv := bv != tape.NO_NODE && uint(bv) < uint(len(cx.doc.nodes))
			// Untouched base element with matching tag name copies verbatim to preserve attributes, quotes, and bytes.
			if valid_bv && !is_text_run(cx.doc, bv) && !edit.base_subtree_has_edits(cx.ov, bv) {
				verbatim := vn == nil || (len(vn.facts) == 0 && ((vn.state == .Replaced && vn.val.kind == .Base_Ref) || (vn.state == .Ancestor && !vn.has_edits)))
				if verbatim {
					el := cx.spec.element(cx.doc, bv)
					if el.lo < el.name && el.name <= u64(len(cx.src)) && el.hi <= u64(len(cx.src)) && markup_name_eq(string(cx.src[el.lo + 1 : el.name]), f.name, cx.spec.case_fold) {
						append(out, ..cx.src[el.lo:el.hi]) or_return
						continue
					}
				}
			}

			cflags: Spell_Flags
			void_el := cx.spec.is_void != nil && cx.spec.is_void(f.name)
			if void_el { cflags += {.Void} }
			foot_present, foot_active := fact_override_state(vn, .Comment_Foot)
			if foot_present {
				cflags += {.Has_Foot_Override}
				if foot_active { cflags += {.Void_Foot_Err} if void_el else {.Has_Foot} }
			} else if valid_bv && !void_el && has_base_fact(cx.doc, bv, .Comment_Foot) {
				cflags += {.Has_Base_Foot, .Has_Foot}
			}

			spell_node_markup_comments(cx, vn, .Comment, out) or_return
			append(out, '<') or_return
			append(out, f.name) or_return
			// Preserve non-overridden base attributes from `bv` before emitting added/overridden attributes on `vn`.
			if valid_bv {
				for bf in tape.facts_of(cx.doc, bv) {
					if bf.kind != .Attribute { continue }
					kt, vt := tape.attribute(cx.doc, bf)
					an_tmp := edit.decode_token_text_tmp(cx.doc, kt, cx.allocator) or_return
					overridden := false
					if vn != nil {
						for nf in vn.facts {
							if nf.kind == .Attribute && markup_name_eq(nf.attr, an_tmp.text, cx.spec.case_fold) {
								overridden = true
								break
							}
						}
					}
					if overridden { continue }
					if .Decodes not_in bf.marks && .Name_Decodes not_in bf.marks {
						append(out, ' ') or_return
						append(out, ..tape.span_bytes(cx.doc, bf.lo, bf.n)) or_return
						continue
					}
					av_tmp := edit.decode_token_text_tmp(cx.doc, vt, cx.allocator) or_return
					append_markup_attr(cx, an_tmp.text, av_tmp.text, out) or_return
				}
			}
			if vn != nil {
				for nf in vn.facts {
					if nf.kind == .Attribute && !nf.deleted && len(nf.values) > 0 {
						attr_name := nf.attr
						if cx.spec.case_fold && valid_bv {
							for bf in tape.facts_of(cx.doc, bv) {
								if bf.kind != .Attribute { continue }
								kt, _ := tape.attribute(cx.doc, bf)
								raw_attr := string(tape.span_bytes(cx.doc, kt.lo, kt.n))
								if markup_name_eq(raw_attr, nf.attr, true) { attr_name = raw_attr; break }
							}
						}
						append_markup_attr(cx, attr_name, nf.values[0], out) or_return
					}
				}
			}
			append(out, '>') or_return
			append(&stack, Spell_Frame{op = .Close_Element, flags = cflags, name = f.name, vn = vn, bv = bv, content_start = len(out)}) or_return
			append(&stack, Spell_Frame{op = .Content, val_h = f.val_h, base_node = f.base_node}) or_return

		case .Close_Element:
			has_content := len(out) > f.content_start
			if has_content && .Void in f.flags { return edit.refuse(.Void_Content, "void element cannot hold content") }
			if .Void_Foot_Err in f.flags { return edit.refuse(.Fact_No_Place, "void element cannot hold a foot comment") }
			if !has_content && .Has_Foot not_in f.flags && (.Void in f.flags || cx.spec.self_closing) {
				if cx.spec.self_closing {
					out[f.content_start - 1] = '/'
					append(out, '>') or_return
				}
			} else {
				if .Has_Foot_Override in f.flags {
					spell_node_markup_comments(cx, f.vn, .Comment_Foot, out) or_return
				} else if .Has_Base_Foot in f.flags {
					append_base_facts(cx.doc, f.bv, .Comment_Foot, out) or_return
				}
				append_markup_close_tag(out, f.name) or_return
			}
			spell_node_markup_comments(cx, f.vn, .Comment_Inline, out) or_return
		}
	}
	return nil
}
