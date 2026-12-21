package markup

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Direct-to-output markup element and content speller (explicit stack, no child buffers).

@(private = "file")
Spell_Op :: enum u8 {
	Content,
	Element,
	Element_One,
	Close_Element,
	Raw_Text_Run,
}

@(private = "file")
Spell_Flag :: enum u8 {
	Check_Name,
	Disallow_Array,
	Void,
	Void_Foot_Err,
	Has_Foot,
	Has_Foot_Override,
	Has_Base_Foot,
}

@(private = "file")
Spell_Flags :: bit_set[Spell_Flag; u8]

@(private)
Xmlns_Binding :: struct {
	name, val: string,
}

@(private = "file")
Spell_Frame :: struct {
	op:            Spell_Op,
	flags:         Spell_Flags,
	name:          string,
	val_h:         edit.Handle,
	base_node:     tape.Node_Index,
	vn:            ^edit.Edit_Node,
	bv:            tape.Node_Index,
	content_start:     int,
	dest_parent:       tape.Node_Index,
	dest_include_self: bool,
	dest_ns_ready:     bool,
	dest_ns:           []Xmlns_Binding,
}

@(private = "file")
decode_fact_attr :: proc(cx: ^Markup_Cx, bf: tape.Fact) -> (name, val: string, err: edit.Error) {
	kt, vt := tape.attribute(cx.doc, bf)
	an_tmp := edit.decode_token_text_tmp(cx.doc, kt, cx.allocator) or_return
	av_tmp := edit.decode_token_text_tmp(cx.doc, vt, cx.allocator) or_return
	return an_tmp.text, av_tmp.text, nil
}

@(private)
find_xmlns_binding :: proc "contextless" (list: []Xmlns_Binding, name: string) -> (int, bool) {
	for b, i in list {
		if b.name == name { return i, true }
	}
	return 0, false
}

@(private = "file")
node_has_fact_attr :: proc "contextless" (vn: ^edit.Edit_Node, name: string) -> (present, deleted: bool) {
	if vn == nil { return false, false }
	for f in vn.facts {
		if f.kind == .Attribute && f.attr == name {
			return true, f.deleted || len(f.values) == 0
		}
	}
	return false, false
}

@(private = "file")
add_scope_xmlns :: proc(cx: ^Markup_Cx, anc: tape.Node_Index, on: ^edit.Edit_Node, out: ^[dynamic]Xmlns_Binding) -> edit.Error {
	if on != nil {
		for nf in on.facts {
			if nf.kind == .Attribute && !nf.deleted && len(nf.values) > 0 {
				if _, is_ns := tape.xmlns_prefix(nf.attr); is_ns {
					if _, exists := find_xmlns_binding(out^[:], nf.attr); !exists {
						append(out, Xmlns_Binding{name = nf.attr, val = nf.values[0]}) or_return
					}
				}
			}
		}
	}
	for bf in tape.facts_of(cx.doc, anc) {
		if bf.kind != .Attribute { continue }
		an, av := decode_fact_attr(cx, bf) or_return
		if _, is_ns := tape.xmlns_prefix(an); !is_ns { continue }
		if pres, del := node_has_fact_attr(on, an); pres && del { continue }
		if _, exists := find_xmlns_binding(out^[:], an); !exists {
			append(out, Xmlns_Binding{name = an, val = av}) or_return
		}
	}
	return nil
}

@(private = "file")
collect_doc_xmlns_scopes :: proc(
	cx: ^Markup_Cx,
	node: tape.Node_Index,
	include_self: bool,
	ov_ancs: []tape.Node_Index,
	out: ^[dynamic]Xmlns_Binding,
) -> edit.Error {
	oi := 0
	flush_ov_above :: proc(cx: ^Markup_Cx, min_node: tape.Node_Index, ov_ancs: []tape.Node_Index, oi: ^int, out: ^[dynamic]Xmlns_Binding) -> edit.Error {
		for oi^ < len(ov_ancs) && ov_ancs[oi^] > min_node {
			anc := ov_ancs[oi^]
			oi^ += 1
			_, on, _ := edit.find_edited_child(cx.ov, anc)
			add_scope_xmlns(cx, anc, on, out) or_return
		}
		return nil
	}
	merge_ancestor_scope :: proc(cx: ^Markup_Cx, anc: tape.Node_Index, ov_ancs: []tape.Node_Index, oi: ^int, out: ^[dynamic]Xmlns_Binding) -> edit.Error {
		flush_ov_above(cx, anc, ov_ancs, oi, out) or_return
		on: ^edit.Edit_Node
		if oi^ < len(ov_ancs) && ov_ancs[oi^] == anc {
			_, on, _ = edit.find_edited_child(cx.ov, anc)
			oi^ += 1
		}
		return add_scope_xmlns(cx, anc, on, out)
	}

	ancs: [dynamic]tape.Node_Index
	ancs.allocator = cx.allocator
	defer delete(ancs)
	collect_xmlns_ancestors(cx.doc, node, include_self, &ancs) or_return
	for anc in ancs {
		merge_ancestor_scope(cx, anc, ov_ancs, &oi, out) or_return
	}
	return flush_ov_above(cx, 0, ov_ancs, &oi, out)
}

// Appends ancestor node indices of `node` that may carry `xmlns:*` bindings into `out` (nearest first).
collect_xmlns_ancestors :: proc(doc: ^tape.Document, node: tape.Node_Index, include_self: bool, out: ^[dynamic]tape.Node_Index) -> runtime.Allocator_Error {
	if doc.ext != nil {
		if m, ok := &doc.ext.format.(tape.Markup_Ext); ok && len(m.scopes) > 0 {
			for sc := tape.markup_scope_at(m, node, include_self); sc != tape.NO_SCOPE; sc = m.scopes[sc].parent {
				s := m.scopes[sc]
				if (s.node == node || s.end > node) && s.node != tape.ROOT {
					append(out, s.node) or_return
				}
			}
			return nil
		}
	}
	if .Attribute in doc.present {
		// Fallback when `Markup_Ext.scopes` is absent: scan `doc.facts` backwards by node.
		i := len(doc.facts)
		for lo := 0; lo < i; {
			mid := lo + (i - lo) >> 1
			if (doc.facts[mid].node <= node if include_self else doc.facts[mid].node < node) {
				lo = mid + 1
			} else {
				i = mid
			}
		}
		for i > 0 {
			fn := doc.facts[i - 1].node
			first := i - 1
			for first > 0 && doc.facts[first - 1].node == fn { first -= 1 }
			if fn != tape.ROOT && (fn == node || node < tape.node_after(doc, fn)) {
				append(out, fn) or_return
			}
			i = first
		}
	}
	return nil
}

@(private)
active_xmlns_bindings :: proc(cx: ^Markup_Cx, node: tape.Node_Index, include_self := true) -> (out: []Xmlns_Binding, err: edit.Error) {
	if node == tape.NO_NODE || node == tape.ROOT || uint(node) >= uint(len(cx.doc.nodes)) {
		return nil, nil
	}
	ov_ancs := make([dynamic]tape.Node_Index, 0, 4, cx.allocator) or_return
	defer delete(ov_ancs)
	if cx.ov != nil && .Attribute in cx.ov.present {
		for bn, h in cx.ov.by_base {
			if bn == tape.ROOT || (bn > node) || (!include_self && bn == node) { continue }
			if bn != node {
				nd := cx.doc.nodes[bn]
				if nd.kind <= .Plain || u64(bn) + u64(nd.n) <= u64(node) { continue }
			}
			if en, ok := edit.get_node(cx.ov, h); ok && len(en.facts) > 0 {
				has_ns := false
				for nf in en.facts {
					if nf.kind == .Attribute {
						if _, is_ns := tape.xmlns_prefix(nf.attr); is_ns {
							has_ns = true
							break
						}
					}
				}
				if has_ns {
					append(&ov_ancs, bn) or_return
				}
			}
		}
		for i in 1 ..< len(ov_ancs) {
			key := ov_ancs[i]
			j := i - 1
			for j >= 0 && ov_ancs[j] < key {
				ov_ancs[j + 1] = ov_ancs[j]
				j -= 1
			}
			ov_ancs[j + 1] = key
		}
	}
	res := make([dynamic]Xmlns_Binding, 0, 4, cx.allocator) or_return
	collect_doc_xmlns_scopes(cx, node, include_self, ov_ancs[:], &res) or_return
	return res[:], nil
}

@(private = "file")
ensure_dest_ns :: proc(cx: ^Markup_Cx, f: ^Spell_Frame) -> edit.Error {
	if !f.dest_ns_ready && f.dest_parent != tape.NO_NODE {
		f.dest_ns = active_xmlns_bindings(cx, f.dest_parent, f.dest_include_self) or_return
		f.dest_ns_ready = true
	}
	return nil
}

@(private)
collect_inherited_xmlns :: proc(
	cx: ^Markup_Cx,
	bv: tape.Node_Index,
	vn: ^edit.Edit_Node,
	dest_ns: []Xmlns_Binding,
	out: ^[dynamic]Xmlns_Binding,
) -> edit.Error {
	clear(out)
	if bv == tape.NO_NODE || uint(bv) >= uint(len(cx.doc.nodes)) {
		return nil
	}
	// 1. Collect nearest inherited `xmlns` / `xmlns:prefix` bindings from `bv`'s ancestors.
	anc_ns := make([dynamic]Xmlns_Binding, 0, 4, cx.allocator) or_return
	defer delete(anc_ns)
	collect_doc_xmlns_scopes(cx, bv, false, nil, &anc_ns) or_return

	// 2. Collect `bv`'s own active `xmlns` / `xmlns:prefix` bindings in one pass.
	own_ns := make([dynamic]Xmlns_Binding, 0, 4, cx.allocator) or_return
	defer delete(own_ns)
	add_scope_xmlns(cx, bv, vn, &own_ns) or_return

	dest_default_ns := ""
	if didx, dok := find_xmlns_binding(dest_ns, "xmlns"); dok {
		dest_default_ns = dest_ns[didx].val
	}
	_, has_own_default := find_xmlns_binding(own_ns[:], "xmlns")

	has_anc_default := false
	for b in anc_ns {
		if b.name == "xmlns" {
			has_anc_default = true
			if has_own_default || b.val == dest_default_ns { continue }
		} else {
			if didx, dok := find_xmlns_binding(dest_ns, b.name); dok && dest_ns[didx].val == b.val {
				continue
			}
			if _, has_own := find_xmlns_binding(own_ns[:], b.name); has_own { continue }
		}
		append(out, b) or_return
	}
	if !has_anc_default && !has_own_default && dest_default_ns != "" {
		append(out, Xmlns_Binding{name = "xmlns", val = ""}) or_return
	}
	return nil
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
spell_markup_content :: #force_inline proc(cx: ^Markup_Cx, val_h: edit.Handle, base_node: tape.Node_Index, out: ^[dynamic]u8, dest_parent: tape.Node_Index = tape.NO_NODE, dest_include_self := true) -> edit.Error {
	return spell_markup_run(cx, {op = .Content, val_h = val_h, base_node = base_node, dest_parent = dest_parent, dest_include_self = dest_include_self}, out)
}

@(private)
spell_markup_element :: #force_inline proc(cx: ^Markup_Cx, name: string, val_h: edit.Handle, out: ^[dynamic]u8, dest_parent: tape.Node_Index = tape.NO_NODE, dest_include_self := true) -> edit.Error {
	return spell_markup_run(cx, {op = .Element, name = name, val_h = val_h, dest_parent = dest_parent, dest_include_self = dest_include_self}, out)
}

@(private)
spell_markup_run :: proc(cx: ^Markup_Cx, initial: Spell_Frame, out: ^[dynamic]u8) -> edit.Error {
	stack := make([dynamic]Spell_Frame, 0, 16, cx.allocator) or_return
	append(&stack, initial) or_return
	hoisted: [dynamic]Xmlns_Binding
	hoisted.allocator = cx.allocator
	defer delete(hoisted)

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
										return edit.refuse(.Text_Markup, "cannot insert element or array as #text")
									}
									if m.handle == edit.NO_HANDLE && m.base_val != tape.NO_NODE && is_text_run(cx.doc, m.base_val) {
										append(&stack, Spell_Frame{op = .Raw_Text_Run, base_node = m.base_val}) or_return
									} else {
										append(&stack, Spell_Frame{op = .Content, val_h = m.handle, base_node = m.base_val}) or_return
									}
								} else if m.handle != edit.NO_HANDLE {
									append(&stack, Spell_Frame{op = .Element, name = m.key, val_h = m.handle, dest_parent = f.dest_parent, dest_include_self = f.dest_include_self, dest_ns_ready = f.dest_ns_ready, dest_ns = f.dest_ns}) or_return
								} else {
									append(&stack, Spell_Frame{op = .Element_One, flags = {.Check_Name}, name = m.key, val_h = edit.NO_HANDLE, base_node = m.base_val, dest_parent = f.dest_parent, dest_include_self = f.dest_include_self, dest_ns_ready = f.dest_ns_ready, dest_ns = f.dest_ns}) or_return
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
					append(&stack, Spell_Frame{op = .Element_One, flags = {.Disallow_Array}, name = f.name, val_h = e.handle, base_node = e.base, dest_parent = f.dest_parent, dest_include_self = f.dest_include_self, dest_ns_ready = f.dest_ns_ready, dest_ns = f.dest_ns}) or_return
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
			is_moved_ref := cx.spec.hoist_xmlns && valid_bv && !is_text_run(cx.doc, bv) && vn != nil && is_moved_base_ref(vn, vn.base)
			clear(&hoisted)
			if is_moved_ref {
				ensure_dest_ns(cx, &f) or_return
				collect_inherited_xmlns(cx, bv, vn, f.dest_ns, &hoisted) or_return
			}
			// Untouched base element with matching tag name copies verbatim to preserve attributes, quotes, and bytes.
			if valid_bv && !is_text_run(cx.doc, bv) && !edit.base_subtree_has_edits(cx.ov, bv) {
				verbatim := vn == nil || (len(vn.facts) == 0 && ((vn.state == .Replaced && vn.val.kind == .Base_Ref) || (vn.state == .Ancestor && !vn.has_edits)))
				if verbatim {
					el := cx.spec.element(cx.doc, bv)
					if el.lo < el.name && el.name <= u64(len(cx.src)) && el.hi <= u64(len(cx.src)) && markup_name_eq(string(cx.src[el.lo + 1 : el.name]), f.name, cx.spec.case_fold) {
						if len(hoisted) == 0 {
							append(out, ..cx.src[el.lo:el.hi]) or_return
						} else {
							append(out, ..cx.src[el.lo:el.name]) or_return
							for hb in hoisted {
								append_markup_attr(cx, hb.name, hb.val, out) or_return
							}
							append(out, ..cx.src[el.name:el.hi]) or_return
						}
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
			child_ns_buf: [dynamic]Xmlns_Binding
			child_ns_buf.allocator = cx.allocator
			ensure_child_dest_ns :: proc(cx: ^Markup_Cx, f: ^Spell_Frame, child_ns_buf: ^[dynamic]Xmlns_Binding, name, val: string) -> edit.Error {
				ensure_dest_ns(cx, f) or_return
				if len(child_ns_buf^) == 0 && len(f.dest_ns) > 0 {
					append(child_ns_buf, ..f.dest_ns) or_return
				}
				if idx, ok := find_xmlns_binding(child_ns_buf^[:], name); ok {
					child_ns_buf^[idx].val = val
				} else {
					append(child_ns_buf, Xmlns_Binding{name = name, val = val}) or_return
				}
				return nil
			}
			// Preserve non-overridden base attributes from `bv` before emitting added/overridden attributes on `vn`.
			if valid_bv {
				has_el := !is_text_run(cx.doc, bv)
				bv_el := cx.spec.element(cx.doc, bv) if has_el else Element{}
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
					av_tmp: edit.Tmp_Text
					av_decoded := false
					if cx.spec.hoist_xmlns {
						if _, is_ns := tape.xmlns_prefix(an_tmp.text); is_ns {
							av_tmp = edit.decode_token_text_tmp(cx.doc, vt, cx.allocator) or_return
							av_decoded = true
							ensure_child_dest_ns(cx, &f, &child_ns_buf, an_tmp.text, av_tmp.text) or_return
						}
					}
					in_tag := has_el && bf.lo >= bv_el.lo && bf.lo < bv_el.open
					if in_tag && .Decodes not_in bf.marks && .Name_Decodes not_in bf.marks {
						append(out, ' ') or_return
						append(out, ..tape.span_bytes(cx.doc, bf.lo, bf.n)) or_return
						continue
					}
					if !av_decoded {
						av_tmp = edit.decode_token_text_tmp(cx.doc, vt, cx.allocator) or_return
					}
					append_markup_attr(cx, an_tmp.text, av_tmp.text, out) or_return
				}
			}
			if vn != nil {
				for nf in vn.facts {
					if nf.kind == .Attribute && !nf.deleted && len(nf.values) > 0 {
						attr_name := nf.attr
						if cx.spec.hoist_xmlns {
							if _, is_ns := tape.xmlns_prefix(attr_name); is_ns {
								ensure_child_dest_ns(cx, &f, &child_ns_buf, attr_name, nf.values[0]) or_return
							}
						}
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
			for hb in hoisted {
				ensure_child_dest_ns(cx, &f, &child_ns_buf, hb.name, hb.val) or_return
				append_markup_attr(cx, hb.name, hb.val, out) or_return
			}
			child_dest_ns := child_ns_buf[:] if len(child_ns_buf) > 0 else f.dest_ns
			child_ns_ready := len(child_ns_buf) > 0 || f.dest_ns_ready
			append(out, '>') or_return
			append(&stack, Spell_Frame{op = .Close_Element, flags = cflags, name = f.name, vn = vn, bv = bv, content_start = len(out)}) or_return
			append(&stack, Spell_Frame{op = .Content, val_h = f.val_h, base_node = f.base_node, dest_parent = f.dest_parent, dest_include_self = f.dest_include_self, dest_ns_ready = child_ns_ready, dest_ns = child_dest_ns}) or_return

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
