package xml

import "base:runtime"
import "core:slice"
import "core:strconv"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Reread tree-equivalence verification for byte-preserving XML edits.
// Re-parses the committed XML and confirms the resulting tree, text values, and attributes
// match the overlay, refusing rather than emitting corrupted XML on any divergence.

@(private = "file")
Xml_Verify_Pair :: struct {
	k, v: tape.Node_Index,
}

@(private = "file")
Xml_Verify_Work :: struct {
	is_handle: bool,
	a, b:      tape.Node_Index,
	h:         edit.Handle,
}

@(private)
xml_reread_verify :: proc(ov: ^Overlay, spec: Spec, out: []u8, allocator: runtime.Allocator) -> Edit_Error {
	if ov == nil || ov.base == nil {
		return nil
	}
	bopts: Options
	need := u64(len(ov.base.nodes)) + u64(edit.overlay_node_count(ov)) + 64
	if need > tape.DEFAULT_DEPTH {
		bopts.budget.depth = u32(min(need, u64(max(u32))))
	}
	built, berr := build(out, spec, bopts, allocator)
	if berr != nil {
		if aerr, is_a := berr.(runtime.Allocator_Error); is_a {
			return aerr
		}
		return edit.refuse(.Invalid_Result, "edited output failed XML parse")
	}
	defer tape.destroy(&built)
	if len(ov.base.nodes) == 0 || len(built.nodes) == 0 {
		return edit.refuse(.Invalid_Result, "edited output produced empty XML tree")
	}

	arena, ar_err := new(runtime.Arena, allocator)
	if ar_err != nil {
		return ar_err
	}
	defer free(arena, allocator)
	if ierr := runtime.arena_init(arena, 4096, allocator); ierr != nil {
		return ierr
	}
	defer runtime.arena_destroy(arena)
	sc := runtime.arena_allocator(arena)

	if !xml_verify_tree(ov, &built, sc) {
		return edit.refuse(.Invalid_Result, "edited XML reads back as a different tree structure")
	}
	return nil
}

@(private = "file")
xml_node_dirty :: #force_inline proc "contextless" (cn: ^edit.Edit_Node) -> bool {
	return cn.has_edits || cn.state != .Ancestor || len(cn.facts) > 0
}

@(private = "file")
xml_scalar_text :: proc(doc: ^tape.Document, idx: tape.Node_Index, sc: runtime.Allocator) -> string {
	tk, err := edit.decode_node_text_tmp(doc, idx, sc)
	if err != nil {
		return ""
	}
	return tk.text
}

@(private = "file")
xml_edit_val_text :: proc(v: ^edit.Edit_Value, buf: []u8) -> string {
	#partial switch v.kind {
	case .String, .Number_Text:
		return v.text
	case .False:
		return "false"
	case .True:
		return "true"
	case .Int:
		return strconv.write_int(buf, v.i, 10)
	case .Uint:
		return strconv.write_uint(buf, v.u, 10)
	case .Float:
		return strconv.write_float(buf, v.f, 'g', -1, 64)
	case .Null:
		return ""
	}
	return ""
}

@(private = "file")
xml_collect_children :: proc(doc: ^tape.Document, obj: tape.Node_Index, sc: runtime.Allocator) -> ([]Xml_Verify_Pair, bool) {
	out, merr := make([dynamic]Xml_Verify_Pair, 0, 8, sc)
	if merr != nil {
		return nil, false
	}
	ka, end_a := obj + 1, tape.node_after(doc, obj)
	for ka < end_a {
		va := tape.node_after(doc, ka)
		if _, aerr := append(&out, Xml_Verify_Pair{k = ka, v = va}); aerr != nil {
			return nil, false
		}
		ka = tape.node_after(doc, va)
	}
	return out[:], true
}

@(private = "file")
Xml_Attr_Pair :: struct {
	name, val: string,
}

@(private = "file")
xml_doc_attrs :: proc(doc: ^tape.Document, node: tape.Node_Index, sc: runtime.Allocator) -> ([]Xml_Attr_Pair, bool) {
	out, merr := make([dynamic]Xml_Attr_Pair, 0, 4, sc)
	if merr != nil {
		return nil, false
	}
	for f in tape.facts_of(doc, node) {
		if f.kind != .Attribute {
			continue
		}
		kt, vt := tape.attribute(doc, f)
		nk, nerr := edit.decode_token_text_tmp(doc, kt, sc)
		if nerr != nil {
			return nil, false
		}
		vk, verr := edit.decode_token_text_tmp(doc, vt, sc)
		if verr != nil {
			return nil, false
		}
		if _, aerr := append(&out, Xml_Attr_Pair{name = nk.text, val = vk.text}); aerr != nil {
			return nil, false
		}
	}
	return out[:], true
}

@(private = "file")
xml_expected_attrs :: proc(base: ^tape.Document, base_node: tape.Node_Index, cn: ^edit.Edit_Node, sc: runtime.Allocator) -> ([]Xml_Attr_Pair, bool) {
	out, merr := make([dynamic]Xml_Attr_Pair, 0, 4, sc)
	if merr != nil {
		return nil, false
	}
	if base_node != tape.NO_NODE && int(base_node) < len(base.nodes) {
		base_attrs, bok := xml_doc_attrs(base, base_node, sc)
		if !bok {
			return nil, false
		}
		for a in base_attrs {
			if _, aerr := append(&out, a); aerr != nil {
				return nil, false
			}
		}
	}
	if cn != nil {
		for fo in cn.facts {
			if fo.kind != .Attribute {
				continue
			}
			found := -1
			for a, i in out {
				if a.name == fo.attr {
					found = i
					break
				}
			}
			if fo.deleted || len(fo.values) == 0 {
				if found >= 0 {
					ordered_remove(&out, found)
				}
			} else if found >= 0 {
				out[found].val = fo.values[0]
			} else {
				if _, aerr := append(&out, Xml_Attr_Pair{name = fo.attr, val = fo.values[0]}); aerr != nil {
					return nil, false
				}
			}
		}
	}
	return out[:], true
}

@(private = "file")
xml_same_attrs :: proc(exp, got: []Xml_Attr_Pair) -> bool {
	if len(exp) != len(got) {
		return false
	}
	for a in exp {
		matched := false
		for b in got {
			if a.name == b.name && a.val == b.val {
				matched = true
				break
			}
		}
		if !matched {
			return false
		}
	}
	return true
}

@(private = "file")
xml_verify_attrs :: proc(base: ^tape.Document, base_node: tape.Node_Index, cn: ^edit.Edit_Node, built: ^tape.Document, built_node: tape.Node_Index, sc: runtime.Allocator) -> bool {
	exp, eok := xml_expected_attrs(base, base_node, cn, sc)
	if !eok {
		return false
	}
	got, gok := xml_doc_attrs(built, built_node, sc)
	if !gok {
		return false
	}
	return xml_same_attrs(exp, got)
}

@(private = "file")
xml_verify_untouched :: proc(base: ^tape.Document, a: tape.Node_Index, built: ^tape.Document, b: tape.Node_Index, sc: runtime.Allocator, skip_root_attrs := false) -> bool {
	Pair :: struct {
		a, b:       tape.Node_Index,
		skip_attrs: bool,
	}
	stack, serr := make([dynamic]Pair, 0, 8, sc)
	if serr != nil {
		return false
	}
	if _, aerr := append(&stack, Pair{a = a, b = b, skip_attrs = skip_root_attrs}); aerr != nil {
		return false
	}
	for len(stack) > 0 {
		p := pop(&stack)
		na, nb := base.nodes[p.a], built.nodes[p.b]
		if !p.skip_attrs && !xml_verify_attrs(base, p.a, nil, built, p.b, sc) {
			return false
		}
		if na.kind != nb.kind {
			return false
		}
		if na.kind != .Object {
			if xml_scalar_text(base, p.a, sc) != xml_scalar_text(built, p.b, sc) {
				return false
			}
			continue
		}
		ca, aok := xml_collect_children(base, p.a, sc)
		cb, bok := xml_collect_children(built, p.b, sc)
		if !aok || !bok || len(ca) != len(cb) {
			return false
		}
		for i in 0 ..< len(ca) {
			if xml_scalar_text(base, ca[i].k, sc) != xml_scalar_text(built, cb[i].k, sc) {
				return false
			}
			if _, aerr := append(&stack, Pair{a = ca[i].v, b = cb[i].v}); aerr != nil {
				return false
			}
		}
	}
	return true
}

@(private = "file")
xml_verify_handle_object :: proc(ov: ^Overlay, h: edit.Handle, built: ^tape.Document, nb: tape.Node_Index, stack: ^[dynamic]Xml_Verify_Work, sc: runtime.Allocator) -> bool {
	ms, _, merr := edit.effective_members(ov, h, sc)
	if merr != nil {
		return false
	}
	cb, bok := xml_collect_children(built, nb, sc)
	if !bok {
		return false
	}
	// Separate non-array-replaced children (matched in relative order) from array-replaced
	// repeated element groups (which may be interleaved across siblings in XML).
	Exp_Child :: struct {
		key:       string,
		h:         edit.Handle,
		base_node: tape.Node_Index,
	}
	Arr_Group :: struct {
		elems: []edit.Handle,
		next:  int,
	}
	exp, eerr := make([dynamic]Exp_Child, 0, len(ms), sc)
	if eerr != nil {
		return false
	}
	arr_groups, agerr := make(map[string]Arr_Group, 4, sc)
	if agerr != nil {
		return false
	}
	total_exp := 0
	for m in ms {
		if m.key != tape.TEXT_KEY && m.key in arr_groups && m.base_val != tape.NO_NODE && !m.is_inserted {
			continue
		}
		if m.handle != edit.NO_HANDLE {
			if en, eok := edit.get_node(ov, m.handle); eok && en.state == .Replaced && en.val.kind == .Array && m.key != tape.TEXT_KEY {
				if _, merr2 := map_insert(&arr_groups, m.key, Arr_Group{elems = en.elems[:]}); merr2 != nil {
					return false
				}
				total_exp += len(en.elems)
				continue
			}
		}
		if _, aerr := append(&exp, Exp_Child{key = m.key, h = m.handle, base_node = m.base_val}); aerr != nil {
			return false
		}
		total_exp += 1
	}
	// An element whose only child is `#text` collapses to a scalar string node in XML tape.
	if total_exp == 1 && len(exp) == 1 && exp[0].key == tape.TEXT_KEY && built.nodes[nb].kind != .Object {
		ec := exp[0]
		if ec.h != edit.NO_HANDLE {
			if _, aerr := append(stack, Xml_Verify_Work{is_handle = true, h = ec.h, b = nb}); aerr != nil {
				return false
			}
			return true
		}
		if ec.base_node != tape.NO_NODE {
			return xml_scalar_text(ov.base, ec.base_node, sc) == xml_scalar_text(built, nb, sc)
		}
		return false
	}
	if total_exp == 0 && built.nodes[nb].kind != .Object {
		bn := built.nodes[nb]
		return bn.kind == .Null || (bn.kind == .Plain && bn.n == 0) || (bn.kind == .String && bn.n == 0)
	}
	if built.nodes[nb].kind != .Object || total_exp != len(cb) {
		return false
	}
	ei := 0
	for c in cb {
		ck := xml_scalar_text(built, c.k, sc)
		if g, is_ag := &arr_groups[ck]; is_ag {
			if g.next >= len(g.elems) {
				return false
			}
			eh := g.elems[g.next]
			g.next += 1
			if _, aerr := append(stack, Xml_Verify_Work{is_handle = true, h = eh, b = c.v}); aerr != nil {
				return false
			}
			continue
		}
		if ei >= len(exp) || exp[ei].key != ck {
			return false
		}
		ec := exp[ei]
		ei += 1
		if ec.h != edit.NO_HANDLE {
			if _, aerr := append(stack, Xml_Verify_Work{is_handle = true, h = ec.h, b = c.v}); aerr != nil {
				return false
			}
		} else if ec.base_node != tape.NO_NODE {
			if _, aerr := append(stack, Xml_Verify_Work{is_handle = false, a = ec.base_node, b = c.v}); aerr != nil {
				return false
			}
		} else {
			return false
		}
	}
	if ei != len(exp) {
		return false
	}
	for _, g in arr_groups {
		if g.next != len(g.elems) {
			return false
		}
	}
	return true
}

@(private = "file")
xml_verify_tree :: proc(ov: ^Overlay, built: ^tape.Document, sc: runtime.Allocator) -> bool {
	dirty, derr := make([dynamic]tape.Node_Index, 0, len(ov.by_base), sc)
	if derr != nil {
		return false
	}
	if ov.unlinked_parents {
		for bn, h in ov.by_base {
			if cn, ok := edit.get_node(ov, h); ok && xml_node_dirty(cn) {
				if _, aerr := append(&dirty, bn); aerr != nil {
					return false
				}
			}
		}
		if len(dirty) > 1 {
			slice.sort(dirty[:])
		}
	}

	stack, serr := make([dynamic]Xml_Verify_Work, 0, 16, sc)
	if serr != nil {
		return false
	}
	if _, aerr := append(&stack, Xml_Verify_Work{is_handle = false, a = tape.ROOT, b = tape.ROOT}); aerr != nil {
		return false
	}

	for len(stack) > 0 {
		w := pop(&stack)
		if w.is_handle {
			n, ok := edit.get_node(ov, w.h)
			if !ok {
				return false
			}
			bn := built.nodes[w.b]
			if n.state == .Replaced {
				#partial switch n.val.kind {
				case .Raw:
					// Raw XML replacement was already validated for well-formedness by `build`.
					continue
				case .Base_Ref:
					ref := n.val.base_ref
					if !xml_verify_attrs(ov.base, ref, n, built, w.b, sc) {
						return false
					}
					if ref != tape.NO_NODE && int(ref) < len(ov.base.nodes) {
						if !xml_verify_untouched(ov.base, ref, built, w.b, sc, skip_root_attrs = true) {
							return false
						}
					}
				case .Null:
					if !xml_verify_attrs(ov.base, n.base, n, built, w.b, sc) {
						return false
					}
					if !(bn.kind == .Null || (bn.kind == .Plain && bn.n == 0) || (bn.kind == .String && bn.n == 0)) {
						return false
					}
				case .Object:
					if !xml_verify_attrs(ov.base, n.base, n, built, w.b, sc) {
						return false
					}
					if !xml_verify_handle_object(ov, w.h, built, w.b, &stack, sc) {
						return false
					}
				case .String, .False, .True, .Int, .Uint, .Float, .Number_Text:
					if !xml_verify_attrs(ov.base, n.base, n, built, w.b, sc) {
						return false
					}
					if bn.kind == .Object {
						return false
					}
					buf: [64]u8 = ---
					if xml_edit_val_text(&n.val, buf[:]) != xml_scalar_text(built, w.b, sc) {
						return false
					}
				case:
					return false
				}
				continue
			}
			if !xml_verify_attrs(ov.base, n.base, n, built, w.b, sc) {
				return false
			}
			if n.state == .Container_Delta {
				if !xml_verify_handle_object(ov, w.h, built, w.b, &stack, sc) {
					return false
				}
				continue
			}
			// Ancestor handle (possibly with fact-only edits).
			if n.base == tape.NO_NODE || int(n.base) >= len(ov.base.nodes) {
				return false
			}
			base_n := ov.base.nodes[n.base]
			if base_n.kind != .Object {
				if bn.kind == .Object || xml_scalar_text(ov.base, n.base, sc) != xml_scalar_text(built, w.b, sc) {
					return false
				}
				continue
			}
			if !xml_verify_handle_object(ov, w.h, built, w.b, &stack, sc) {
				return false
			}
			continue
		}

		// Pair of base node `w.a` and built node `w.b`.
		if ch, has := ov.by_base[w.a]; has {
			if cn, ok := edit.get_node(ov, ch); ok && xml_node_dirty(cn) {
				if _, aerr := append(&stack, Xml_Verify_Work{is_handle = true, h = ch, b = w.b}); aerr != nil {
					return false
				}
				continue
			}
		}
		if len(dirty) > 0 {
			hi := tape.node_after(ov.base, w.a)
			lo, r := 0, len(dirty)
			for lo < r {
				mid := lo + (r - lo) >> 1
				if dirty[mid] < w.a {
					lo = mid + 1
				} else {
					r = mid
				}
			}
			if lo < len(dirty) && dirty[lo] < hi {
				if !xml_verify_attrs(ov.base, w.a, nil, built, w.b, sc) {
					return false
				}
				na, nb := ov.base.nodes[w.a], built.nodes[w.b]
				if na.kind != .Object || nb.kind != .Object {
					return false
				}
				// Match non-array-replaced children in relative order and interleaved array-replaced groups per tag.
				ca, aok := xml_collect_children(ov.base, w.a, sc)
				cb, bok := xml_collect_children(built, w.b, sc)
				if !aok || !bok {
					return false
				}
				Arr_Group :: struct {
					elems: []edit.Handle,
					next:  int,
				}
				arr_groups, agerr := make(map[string]Arr_Group, 4, sc)
				if agerr != nil {
					return false
				}
				seq_exp, serr2 := make([dynamic]Xml_Verify_Pair, 0, len(ca), sc)
				if serr2 != nil {
					return false
				}
				for i in 0 ..< len(ca) {
					kn_txt := xml_scalar_text(ov.base, ca[i].k, sc)
					is_txt := tape.is_text_key(ov.base.nodes[ca[i].k])
					if !is_txt && kn_txt in arr_groups {
						continue
					}
					if ch, hok := ov.by_base[ca[i].v]; hok {
						if cn, cok := edit.get_node(ov, ch); cok && cn.has_edits && cn.state == .Replaced && cn.val.kind == .Array && !is_txt {
							if _, merr := map_insert(&arr_groups, kn_txt, Arr_Group{elems = cn.elems[:]}); merr != nil {
								return false
							}
							continue
						}
					}
					if _, aerr := append(&seq_exp, ca[i]); aerr != nil {
						return false
					}
				}
				ei := 0
				for c in cb {
					ck := xml_scalar_text(built, c.k, sc)
					if g, is_ag := &arr_groups[ck]; is_ag {
						if g.next >= len(g.elems) {
							return false
						}
						eh := g.elems[g.next]
						g.next += 1
						if _, aerr := append(&stack, Xml_Verify_Work{is_handle = true, h = eh, b = c.v}); aerr != nil {
							return false
						}
						continue
					}
					if ei >= len(seq_exp) || xml_scalar_text(ov.base, seq_exp[ei].k, sc) != ck {
						return false
					}
					if _, aerr := append(&stack, Xml_Verify_Work{is_handle = false, a = seq_exp[ei].v, b = c.v}); aerr != nil {
						return false
					}
					ei += 1
				}
				if ei != len(seq_exp) {
					return false
				}
				for _, g in arr_groups {
					if g.next != len(g.elems) {
						return false
					}
				}
				continue
			}
		}
		if !xml_verify_untouched(ov.base, w.a, built, w.b, sc) {
			return false
		}
	}
	return true
}
