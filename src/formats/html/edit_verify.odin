package html

import "base:runtime"
import "core:container/handle_map"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "core:strings"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Reread verification and subtree/attribute equivalence checks for HTML5 byte-preserving edits.

@(private = "file")
is_safe_ascii_scalar :: proc "contextless" (txt: string, no_markup: bool) -> bool {
	for c in transmute([]u8)txt {
		if c < 0x20 || c >= 0x80 || (no_markup && (c == '<' || c == '>' || c == '&')) { return false }
	}
	return true
}

@(private)
reread_verify :: proc(ov: ^Overlay, spec: Spec, build_opts: Options, out: []u8, allocator: runtime.Allocator, force_full: bool) -> Edit_Error {
	if !force_full && !ov.has_structural && ov.base.format == as(spec) {
		simple := true
		it := handle_map.dynamic_iterator_make(&ov.nodes)
		ebuf: [128]u8 = ---
		for n, _ in handle_map.dynamic_iterate(&it) {
			if !n.has_edits || (n.state == .Ancestor && len(n.facts) == 0) { continue }
			if len(n.facts) > 0 || n.state != .Replaced || n.base == tape.NO_NODE || n.base == tape.ROOT { simple = false; break }
			bn := ov.base.nodes[n.base]
			if bn.kind >= .Array || bn.kind == .Null || n.val.kind >= .Array || n.val.kind == .Null || n.val.kind == .Base_Ref || tape.is_text_key(ov.base.nodes[n.base - 1]) {
				simple = false; break
			}
			ename, ename_owned := key_name_temp(ov.base, n.base - 1, ebuf[:], allocator)
			bad_ctx := key_namespace(ov.base.nodes[n.base - 1]) != .Html || is_void_ci(ename) || keeps_space_name(ename) || ename == "plaintext"
			raw_ctx := n.val.kind == .Raw || is_raw_name(ename) || ename == "title" || ename == "textarea"
			if ename_owned { delete(ename, allocator) }
			buf: [64]u8 = ---
			if bad_ctx || !html_element_of(ov.base, n.base).end_tag || !is_safe_ascii_scalar(scalar_edit_val_str(&n.val, buf[:]), raw_ctx) {
				simple = false; break
			}
		}
		if simple { return nil }
	}

	built, berr := build(out, spec, build_opts, allocator)
	if berr != nil {
		if aerr, is_a := berr.(runtime.Allocator_Error); is_a { return aerr }
		return edit.refuse(.Invalid_Result, "edited output failed HTML parse")
	}
	defer tape.destroy(&built)
	if len(ov.base.nodes) == 0 || len(built.nodes) == 0 { return edit.refuse(.Invalid_Result, "edited output produced empty HTML tree") }
	if spec == .Html {
		n_elems := count_elem_children(&built, tape.ROOT)
		if n_elems != 1 || n_elems != count_elem_children(ov.base, tape.ROOT) {
			return edit.refuse(.Invalid_Result, "edited document root does not hold single html element")
		}
	}

	arena, ar_err := new(runtime.Arena, allocator)
	if ar_err != nil { return ar_err }
	defer free(arena, allocator)
	if ierr := runtime.arena_init(arena, 4096, allocator); ierr != nil { return ierr }
	defer runtime.arena_destroy(arena)
	scratch := runtime.arena_allocator(arena)
	if !verify_subtree_counts(ov, &built, tape.ROOT, tape.ROOT, build_opts, scratch) {
		return edit.refuse(.Invalid_Result, "edited HTML reads back as a different tree structure")
	}
	return nil
}

@(private = "file")
Verify_Item :: struct {
	key_name:    string,
	renamed:     bool,
	is_text:     bool,
	src_lo:      u64,
	seq:         int,
	base_k:      tape.Node_Index,
	base_v:      tape.Node_Index,
	edit_h:      edit.Handle,
	is_inserted: bool,
	is_arr_rep:  bool,
	arr_elems:   []edit.Handle,
}

@(private = "file")
Verify_Work_Kind :: enum u8 {
	Pair,
	Handle,
}

@(private = "file")
Verify_Work :: struct {
	kind: Verify_Work_Kind,
	a, b: tape.Node_Index,
	h:    edit.Handle,
}

@(private = "file")
edit_node_dirty :: #force_inline proc "contextless" (cn: ^edit.Edit_Node) -> bool {
	return cn.has_edits || cn.state != .Ancestor || len(cn.facts) > 0
}

@(private = "file")
has_edited_base_node :: #force_inline proc "contextless" (ov: ^Overlay, node: tape.Node_Index) -> bool {
	if ch, has := ov.by_base[node]; has {
		if cn, ok := edit.get_node(ov, ch); ok && edit_node_dirty(cn) { return true }
	}
	return false
}

@(private = "file")
collect_unlinked_dirty :: proc(ov: ^Overlay, sc: runtime.Allocator) -> ([]tape.Node_Index, bool) {
	if !ov.unlinked_parents || len(ov.by_base) == 0 { return nil, true }
	out, merr := make([dynamic]tape.Node_Index, 0, len(ov.by_base), sc)
	if merr != nil { return nil, false }
	for bn, h in ov.by_base {
		if cn, ok := edit.get_node(ov, h); ok && edit_node_dirty(cn) {
			if _, aerr := append(&out, bn); aerr != nil { return nil, false }
		}
	}
	base_sort.ordered(out[:])
	return out[:], true
}

@(private = "file")
has_dirty_in_range :: proc "contextless" (dirty: []tape.Node_Index, lo_node, hi_node: tape.Node_Index) -> bool #no_bounds_check {
	if len(dirty) == 0 { return false }
	lo, hi := 0, len(dirty)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if dirty[mid] < lo_node { lo = mid + 1 } else { hi = mid }
	}
	return lo < len(dirty) && dirty[lo] < hi_node
}

@(private = "file")
verify_subtree_counts :: proc(ov: ^Overlay, built: ^tape.Document, a, b: tape.Node_Index, build_opts: Options, sc: runtime.Allocator) -> bool {
	unlinked_dirty, dirty_ok := collect_unlinked_dirty(ov, sc)
	if !dirty_ok { return false }
	stack, serr := make([dynamic]Verify_Work, 0, 16, sc)
	if serr != nil { return false }
	if _, aerr := append(&stack, Verify_Work{kind = .Pair, a = a, b = b}); aerr != nil { return false }

	for len(stack) > 0 {
		work := pop(&stack)
		switch work.kind {
		case .Pair:
			base_n, built_n := ov.base.nodes[work.a], built.nodes[work.b]
			cn: ^edit.Edit_Node
			has_cn := false
			if ch, has := ov.by_base[work.a]; has { cn, has_cn = edit.get_node(ov, ch) }
			if !(has_cn && edit_node_dirty(cn)) {
				if !has_dirty_in_range(unlinked_dirty, work.a, tape.node_after(ov.base, work.a)) {
					if !same_untouched_subtree(ov.base, work.a, built, work.b, sc) { return false }
					continue
				}
			}
			attr_base := work.a
			if has_cn && cn.has_edits && cn.state == .Replaced && cn.val.kind == .Base_Ref && cn.val.base_ref != tape.NO_NODE && int(cn.val.base_ref) < len(ov.base.nodes) {
				attr_base = cn.val.base_ref
			}
			if has_cn && cn.has_edits && has_attr_fact(cn) {
				if !verify_edited_attributes(ov.base, attr_base, cn, built, work.b, sc) { return false }
			} else if !same_facts_range(ov.base, attr_base, built, work.b, 1, true) {
				return false
			}
			if has_cn && cn.has_edits && cn.state == .Replaced {
				if !verify_replaced_content(built, work.b, build_opts, sc) { return false }
				if _, aerr := append(&stack, Verify_Work{kind = .Handle, h = cn.handle, b = work.b}); aerr != nil { return false }
				continue
			}
			if has_cn && cn.has_edits && cn.state == .Container_Delta && cn.delta != nil {
				if !verify_container_delta(ov, built, work.a, work.b, cn.delta, &stack, unlinked_dirty, true, sc) { return false }
				continue
			}
			if base_n.kind != built_n.kind {
				if !(has_cn && len(cn.facts) > 0 && base_n.kind <= .Plain && base_n.kind != .Null && built_n.kind <= .Plain && built_n.kind != .Null) { return false }
			}
			if base_n.kind != .Object {
				if !same_scalar(ov.base, work.a, built, work.b, sc) { return false }
				continue
			}
			array_rep: map[string]struct{}
			ka, end_a := work.a + 1, tape.node_after(ov.base, work.a)
			kb, end_b := work.b + 1, tape.node_after(built, work.b)
			for ka < end_a {
				va := tape.node_after(ov.base, ka)
				next_ka := tape.node_after(ov.base, va)
				is_txt := tape.is_text_key(ov.base.nodes[ka])
				if !is_txt && len(array_rep) > 0 {
					kbuf: [256]u8 = ---
					kn, _ := key_name_temp(ov.base, ka, kbuf[:], sc)
					if kn in array_rep {
						ka = next_ka
						continue
					}
				}
				child_cn: ^edit.Edit_Node
				child_has := false
				if ch, h_ok := ov.by_base[va]; h_ok { child_cn, child_has = edit.get_node(ov, ch) }
				if child_has && child_cn.has_edits && child_cn.state == .Replaced && child_cn.val.kind == .Array && !is_txt {
					if array_rep.allocator.procedure == nil {
						ar_err: runtime.Allocator_Error
						array_rep, ar_err = make(map[string]struct{}, 4, sc)
						if ar_err != nil { return false }
					}
					if _, merr := map_insert(&array_rep, scalar_sc(ov.base, ka, sc), struct{}{}); merr != nil { return false }
					for eh in child_cn.elems {
						if kb >= end_b { return false }
						vb := tape.node_after(built, kb)
						if !same_key(ov.base, ka, built, kb, sc) { return false }
						if _, aerr := append(&stack, Verify_Work{kind = .Handle, h = eh, b = vb}); aerr != nil { return false }
						kb = tape.node_after(built, vb)
					}
					ka = next_ka
					continue
				}
				if kb >= end_b { return false }
				vb := tape.node_after(built, kb)
				if !same_key(ov.base, ka, built, kb, sc) { return false }
				child_dirty := (child_has && edit_node_dirty(child_cn)) || has_dirty_in_range(unlinked_dirty, va, next_ka)
				if !child_dirty {
					if !same_untouched_subtree(ov.base, va, built, vb, sc) { return false }
				} else {
					if _, aerr := append(&stack, Verify_Work{kind = .Pair, a = va, b = vb}); aerr != nil { return false }
				}
				ka = next_ka
				kb = tape.node_after(built, vb)
			}
			if kb != end_b { return false }

		case .Handle:
			if work.h == edit.NO_HANDLE { continue }
			n, ok := edit.get_node(ov, work.h)
			if !ok { continue }
			nb := work.b
			bn := built.nodes[nb]
			if n.state == .Replaced {
				#partial switch n.val.kind {
				case .Null:
					if !(bn.kind == .Null || (bn.kind == .Plain && bn.n == 0)) { return false }
				case .Raw:
					if !verify_replaced_content(built, nb, build_opts, sc) { return false }
				case .Base_Ref:
					if n.val.base_ref != tape.NO_NODE && int(n.val.base_ref) < len(ov.base.nodes) {
						if len(n.facts) > 0 && has_attr_fact(n) && !verify_edited_attributes(ov.base, n.val.base_ref, n, built, nb, sc) { return false }
						if !same_subtree(ov.base, n.val.base_ref, built, nb, false, true, sc) { return false }
					}
				case .Object:
					if bn.kind != .Object { return false }
					cb, cerr := collect_children_pairs(built, nb, sc)
					if cerr != nil { return false }
					bi := 0
					for m in n.members {
						if en, eok := edit.get_node(ov, m.value); eok && en.state == .Replaced && en.val.kind == .Array {
							for eh in en.elems {
								if bi >= len(cb) || scalar_sc(built, cb[bi].k, sc) != m.key { return false }
								if _, aerr := append(&stack, Verify_Work{kind = .Handle, h = eh, b = cb[bi].v}); aerr != nil { return false }
								bi += 1
							}
							continue
						}
						if bi >= len(cb) || scalar_sc(built, cb[bi].k, sc) != m.key { return false }
						if _, aerr := append(&stack, Verify_Work{kind = .Handle, h = m.value, b = cb[bi].v}); aerr != nil { return false }
						bi += 1
					}
					if bi != len(cb) { return false }
				case .Array:
					return false
				case:
					if bn.kind == .Object { return false }
					buf: [64]u8 = ---
					want := scalar_edit_val_str(&n.val, buf[:])
					if bn.kind == .Null { if want != "" { return false } } else if scalar_sc(built, nb, sc) != want { return false }
				}
			} else if n.state == .Container_Delta && n.delta != nil {
				base_c := edit.node_base_container(n)
				if base_c == tape.NO_NODE { return false }
				if has_attr_fact(n) {
					if !verify_edited_attributes(ov.base, base_c, n, built, nb, sc) { return false }
				} else if !same_facts_range(ov.base, base_c, built, nb, 1, true) {
					return false
				}
				if !verify_container_delta(ov, built, base_c, nb, n.delta, &stack, unlinked_dirty, n.base != tape.NO_NODE, sc) { return false }
			}
		}
	}
	return true
}

@(private = "file")
expected_html_text_item :: proc(ov: ^Overlay, it: Verify_Item, follow_by_base: bool, sc: runtime.Allocator) -> (txt: string, is_raw, ok: bool) {
	read_handle :: proc(ov: ^Overlay, h: edit.Handle, sc: runtime.Allocator) -> (string, bool, bool) {
		n, nok := edit.get_node(ov, h)
		if !nok { return "", false, false }
		if n.state == .Replaced {
			#partial switch n.val.kind {
			case .Null:     return "", false, true
			case .Raw:      return "", true, true
			case .Base_Ref:
				if n.val.base_ref == tape.NO_NODE || int(n.val.base_ref) >= len(ov.base.nodes) { return "", false, false }
				return scalar_sc(ov.base, n.val.base_ref, sc), false, true
			case .Array, .Object:
				return "", false, false
			case:
				buf: [64]u8 = ---
				s := scalar_edit_val_str(&n.val, buf[:])
				cp, cerr := strings.clone(s, sc)
				if cerr != nil { return "", false, false }
				return cp, false, true
			}
		}
		if n.base != tape.NO_NODE && int(n.base) < len(ov.base.nodes) {
			return scalar_sc(ov.base, n.base, sc), false, true
		}
		return "", false, false
	}
	if it.is_inserted {
		return read_handle(ov, it.edit_h, sc)
	}
	if follow_by_base {
		if ch, has := ov.by_base[it.base_v]; has {
			if cn, cok := edit.get_node(ov, ch); cok && cn.has_edits {
				return read_handle(ov, ch, sc)
			}
		}
	}
	return scalar_sc(ov.base, it.base_v, sc), false, true
}

@(private = "file")
verify_container_delta :: proc(ov: ^Overlay, built: ^tape.Document, a, b: tape.Node_Index, d: ^edit.Container_Delta, stack: ^[dynamic]Verify_Work, unlinked_dirty: []tape.Node_Index, follow_by_base: bool, sc: runtime.Allocator) -> bool {
	ca, err_a := collect_children_pairs(ov.base, a, sc)
	if err_a != nil { return false }
	cb: []Child_Pair
	if built.nodes[b].kind == .Object {
		err_b: runtime.Allocator_Error
		cb, err_b = collect_children_pairs(built, b, sc)
		if err_b != nil { return false }
	}
	items, err_i := make([dynamic]Verify_Item, 0, len(ca) + len(d.inserted_members), sc)
	base_items, err_bi := make([dynamic]Verify_Item, 0, len(ca), sc)
	if err_i != nil || err_bi != nil { return false }

	del_map: map[string]struct{}
	if len(d.deleted_keys) > 4 {
		dm_err: runtime.Allocator_Error
		del_map, dm_err = make(map[string]struct{}, len(d.deleted_keys), sc)
		if dm_err != nil { return false }
		for dk in d.deleted_keys { if _, merr := map_insert(&del_map, dk, struct{}{}); merr != nil { return false } }
	}
	ren_map: map[string]string
	if len(d.renamed_members) > 4 {
		rm_err: runtime.Allocator_Error
		ren_map, rm_err = make(map[string]string, len(d.renamed_members), sc)
		if rm_err != nil { return false }
		for r in d.renamed_members {
			if r.old_key not_in ren_map {
				if _, merr := map_insert(&ren_map, r.old_key, r.new_key); merr != nil { return false }
			}
		}
	}
	array_rep: map[string]struct{}

	kbuf: [256]u8 = ---
	for cp, idx in ca {
		is_txt := tape.is_text_key(ov.base.nodes[cp.k])
		kname, _ := key_name_temp(ov.base, cp.k, kbuf[:], sc)
		del := (kname in del_map) if len(del_map) > 0 else slice.contains(d.deleted_keys[:], kname)
		if !del && !is_txt && len(array_rep) > 0 { del = kname in array_rep }
		eff_name, renamed := "", false
		if !del && len(d.renamed_members) > 0 {
			if len(ren_map) > 0 {
				eff_name, renamed = ren_map[kname]
			} else {
				for r in d.renamed_members { if r.old_key == kname { eff_name, renamed = r.new_key, true; break } }
			}
		}
		it := Verify_Item{key_name = eff_name, renamed = renamed, is_text = is_txt, src_lo = ov.base.nodes[cp.v].lo, seq = idx * 2 + 1, base_k = tape.NO_NODE if del else cp.k, base_v = cp.v}
		if !del && follow_by_base {
			if ch, has := ov.by_base[cp.v]; has {
				if chn, cok := edit.get_node(ov, ch); cok && chn.has_edits && chn.state == .Replaced && chn.val.kind == .Array && !is_txt {
					kn_saved := kname
					if len(kname) > 0 && raw_data(kname) == &kbuf[0] {
						cl_err: runtime.Allocator_Error
						kn_saved, cl_err = strings.clone(kname, sc)
						if cl_err != nil { return false }
					}
					if array_rep.allocator.procedure == nil {
						ar_err: runtime.Allocator_Error
						array_rep, ar_err = make(map[string]struct{}, 4, sc)
						if ar_err != nil { return false }
					}
					if _, merr := map_insert(&array_rep, kn_saved, struct{}{}); merr != nil { return false }
					it.key_name = eff_name if renamed else kn_saved
					it.is_arr_rep, it.arr_elems = true, chn.elems[:]
				}
			}
		}
		if _, aerr := append(&base_items, it); aerr != nil { return false }
	}

	if len(d.order) > 0 {
		for raw in d.order {
			idx := int(raw)
			if idx < len(base_items) {
				if _, aerr := append(&items, base_items[idx]); aerr != nil { return false }
			} else {
				ins := d.inserted_members[idx - len(base_items)]
				if _, aerr := append(&items, Verify_Item{key_name = ins.key, is_text = ins.key == tape.TEXT_KEY, edit_h = ins.value, is_inserted = true}); aerr != nil { return false }
			}
		}
	} else {
		for it in base_items {
			if it.base_k != tape.NO_NODE {
				if _, aerr := append(&items, it); aerr != nil { return false }
			}
		}
		for ins, ins_i in d.inserted_members {
			in_r := ins.at >= 0 && ins.at < len(base_items)
			if _, aerr := append(&items, Verify_Item{
				key_name = ins.key, is_text = ins.key == tape.TEXT_KEY,
				src_lo = base_items[ins.at].src_lo if in_r else max(u64),
				seq = ins.at * 2 if in_r else (len(base_items) + ins_i) * 2,
				edit_h = ins.value, is_inserted = true,
			}); aerr != nil { return false }
		}
		base_sort.stable_by(items[:], proc(x, y: Verify_Item) -> bool { return x.src_lo < y.src_lo if x.src_lo != y.src_lo else x.seq < y.seq })
	}

	// Deleting the last child element of a mixed-content element collapses the HTML node from `.Object`
	// to a scalar text node (or `.Null` when empty); consecutive `#text` runs also coalesce.
	if built.nodes[b].kind != .Object {
		if len(items) == 0 {
			return built.nodes[b].kind == .Null || (built.nodes[b].kind < .Array && scalar_sc(built, b, sc) == "")
		}
		joined, jerr := make([dynamic]u8, 0, 64, sc)
		if jerr != nil { return false }
		has_raw := false
		for it in items {
			if !it.is_text || it.is_arr_rep { return false }
			t, raw, tok := expected_html_text_item(ov, it, follow_by_base, sc)
			if !tok { return false }
			if raw {
				has_raw = true
			} else if _, aerr := append(&joined, t); aerr != nil {
				return false
			}
		}
		if has_raw { return true }
		got := "" if built.nodes[b].kind == .Null else scalar_sc(built, b, sc)
		return string(joined[:]) == got
	}

	bi := 0
	for ii := 0; ii < len(items); {
		it := items[ii]
		if it.is_arr_rep {
			for eh in it.arr_elems {
				if bi >= len(cb) || scalar_sc(built, cb[bi].k, sc) != it.key_name { return false }
				if _, aerr := append(stack, Verify_Work{kind = .Handle, h = eh, b = cb[bi].v}); aerr != nil { return false }
				bi += 1
			}
			ii += 1
			continue
		}
		if bi >= len(cb) { return false }
		if it.is_text && ii + 1 < len(items) && items[ii + 1].is_text && !items[ii + 1].is_arr_rep {
			if !tape.is_text_key(built.nodes[cb[bi].k]) { return false }
			joined, jerr := make([dynamic]u8, 0, 64, sc)
			if jerr != nil { return false }
			has_raw := false
			for ii < len(items) && items[ii].is_text && !items[ii].is_arr_rep {
				t, raw, tok := expected_html_text_item(ov, items[ii], follow_by_base, sc)
				if !tok { return false }
				if raw {
					has_raw = true
				} else if _, aerr := append(&joined, t); aerr != nil {
					return false
				}
				ii += 1
			}
			if !has_raw && scalar_sc(built, cb[bi].v, sc) != string(joined[:]) { return false }
			bi += 1
			continue
		}
		if it.is_inserted {
			if edit.node_kind(ov, it.edit_h) == .Array {
				eff, eerr := edit.effective_elements(ov, it.edit_h, sc)
				if eerr != nil { return false }
				for el in eff {
					if bi >= len(cb) || scalar_sc(built, cb[bi].k, sc) != it.key_name { return false }
					if _, aerr := append(stack, Verify_Work{kind = .Handle, h = el.handle, b = cb[bi].v}); aerr != nil { return false }
					bi += 1
				}
				ii += 1
				continue
			}
			if scalar_sc(built, cb[bi].k, sc) != it.key_name { return false }
			if _, aerr := append(stack, Verify_Work{kind = .Handle, h = it.edit_h, b = cb[bi].v}); aerr != nil { return false }
			bi += 1
			ii += 1
			continue
		}
		if it.renamed {
			if scalar_sc(built, cb[bi].k, sc) != it.key_name { return false }
		} else if !same_key(ov.base, it.base_k, built, cb[bi].k, sc) {
			return false
		}
		if !follow_by_base {
			if !same_subtree(ov.base, it.base_v, built, cb[bi].v, false, true, sc) { return false }
		} else {
			child_dirty := has_edited_base_node(ov, it.base_v) || has_dirty_in_range(unlinked_dirty, it.base_v, tape.node_after(ov.base, it.base_v))
			if !child_dirty {
				if !same_untouched_subtree(ov.base, it.base_v, built, cb[bi].v, sc) { return false }
			} else {
				if _, aerr := append(stack, Verify_Work{kind = .Pair, a = it.base_v, b = cb[bi].v}); aerr != nil { return false }
			}
		}
		bi += 1
		ii += 1
	}
	return bi == len(cb)
}

@(private = "file")
same_subtree :: #force_inline proc(a: ^tape.Document, na: tape.Node_Index, b: ^tape.Document, nb: tape.Node_Index, check_attrs, loose_scalar: bool, sc: runtime.Allocator) -> bool {
	ok, _ := same_html_tree(a, na, b, nb, .Child_Attrs if check_attrs else .None, loose_scalar, check_attrs, sc)
	return ok
}

@(private = "file")
same_untouched_subtree :: #force_inline proc(x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, sc: runtime.Allocator) -> bool {
	ok, _ := same_html_tree(x, a, y, b, .All_Attrs, false, true, sc)
	return ok
}

@(private = "file")
verify_replaced_content :: proc(built: ^tape.Document, b: tape.Node_Index, build_opts: Options, sc: runtime.Allocator) -> bool {
	if b == tape.ROOT {
		if built.format != as(.Html) { return true }
		el := html_element_of(built, b)
		alone, err := build(built.src[el.lo:el.hi], .Html, build_opts, built.allocator)
		if err != nil { return false }
		defer tape.destroy(&alone)
		return same_subtree(built, b, &alone, tape.ROOT, true, false, sc)
	}
	el := html_element_of(built, b)
	if el.close < el.open || el.close > u64(len(built.src)) { return true }
	nbuf: [128]u8 = ---
	name, _ := key_name_temp(built, b - 1, nbuf[:], sc)
	ns := key_namespace(built.nodes[b - 1])
	base_content := built.src[el.open:el.close]
	if ns == .Html && keeps_space_name(name) {
		if strings.has_prefix(string(base_content), "\r\n") { base_content = base_content[2:] } else if len(base_content) > 0 && (base_content[0] == '\n' || base_content[0] == '\r') { base_content = base_content[1:] }
	}
	tail, tail_ok := read_on_bytes(built, b, el.close, sc)
	if !tail_ok { return false }
	bn := built.nodes[b]
	if len(tail) == 0 && bn.kind != .Object && bn.kind != .Null && el.end_tag && ns == .Html && !is_void_ci(name) && is_safe_ascii_scalar(string(base_content), true) {
		t := tag_of(transmute([]u8)name, Span{n = u32(len(name))})
		#partial switch t {
		case .Tr, .Tbody, .Thead, .Tfoot, .Colgroup, .Table, .Frameset, .Html, .Template:
		case:
			return string(base_content) == scalar_sc(built, b, sc)
		}
	}
	content := base_content
	if len(tail) > 0 {
		cerr: runtime.Allocator_Error
		content, cerr = slice.concatenate([][]u8{base_content, tail}, sc)
		if cerr != nil { return false }
	}
	frag, err := build_fragment(content, {context_name = name, context_namespace = ns}, build_opts, built.allocator)
	if err != nil { return false }
	defer tape.destroy(&frag)
	if bn.kind == .Object { return same_subtree(built, b, &frag, tape.ROOT, true, false, sc) }
	if bn.kind == .Null { return count_elem_children(&frag, tape.ROOT) == 0 && len(frag.nodes) <= 1 }
	frag_txt := ""
	if len(frag.nodes) == 3 && tape.is_text_key(frag.nodes[1]) { frag_txt = scalar_sc(&frag, 2, sc) } else if len(frag.nodes) > 1 { return false }
	got := scalar_sc(built, b, sc)
	return frag_txt == got || (frag_txt == "" && strings.trim(got, " \t\n\r\f") == "")
}

@(private = "file")
read_on_bytes :: proc(y: ^tape.Document, b: tape.Node_Index, close: u64, sc: runtime.Allocator) -> ([]u8, bool) {
	if y.ext == nil { return nil, true }
	bn := y.nodes[b]
	if bn.kind != .Object && (bn.kind != .Plain || bn.spelling & TEXT_PIECES == 0) { return nil, true }
	out: [dynamic]u8
	for k in b ..< tape.node_after(y, b) {
		if y.nodes[k].kind != .Plain || y.nodes[k].spelling & TEXT_PIECES == 0 { continue }
		if he, entry, ok := find_text_entry(&y.ext.format, y.nodes[k].lo); ok {
			for i in 0 ..< entry.count {
				p := he.pieces[entry.first + i]
				if p.lo >= close && p.lo + u64(p.n) <= u64(len(y.src)) {
					if out.allocator.procedure == nil {
						merr: runtime.Allocator_Error
						out, merr = make([dynamic]u8, 0, 16, sc)
						if merr != nil { return nil, false }
					}
					if _, aerr := append(&out, ..y.src[p.lo:][:p.n]); aerr != nil { return nil, false }
				}
			}
		}
	}
	return out[:], true
}

@(private = "file")
same_key :: proc(x: ^tape.Document, ka: tape.Node_Index, y: ^tape.Document, kb: tape.Node_Index, sc: runtime.Allocator) -> bool {
	sa, sb := x.nodes[ka], y.nodes[kb]
	if (sa.n == 0) != (sb.n == 0) || key_namespace(sa) != key_namespace(sb) { return false }
	if .Held not_in x.flags && .Held not_in y.flags {
		if sa.spelling == sb.spelling && sa.n == sb.n {
			if sa.n == 0 || string(x.src[sa.lo:][:sa.n]) == string(y.src[sb.lo:][:sb.n]) { return true }
		}
		return same_text(x.src, sa, y.src, sb)
	}
	buf_a, buf_b: [256]u8 = ---, ---
	a_str, _ := key_name_temp(x, ka, buf_a[:], sc)
	b_str, _ := key_name_temp(y, kb, buf_b[:], sc)
	return a_str == b_str
}

@(private = "file")
has_attr_fact :: proc "contextless" (cn: ^edit.Edit_Node) -> bool {
	for f in cn.facts { if f.kind == .Attribute { return true } }
	return false
}

// Key/value node-index pair of a flat `.Object` container.
@(private)
Child_Pair :: struct {
	k, v: tape.Node_Index,
}

@(private)
collect_children_pairs :: proc(doc: ^tape.Document, c: tape.Node_Index, a: runtime.Allocator) -> (pairs: []Child_Pair, err: runtime.Allocator_Error) {
	if c == tape.NO_NODE || uint(c) >= uint(len(doc.nodes)) || doc.nodes[c].kind != .Object || doc.nodes[c].n <= 1 {
		return nil, nil
	}
	out := make([dynamic]Child_Pair, 0, 8, a) or_return
	for k, end := c + 1, tape.node_after(doc, c); k < end; {
		v := tape.node_after(doc, k)
		if _, aerr := append(&out, Child_Pair{k, v}); aerr != nil {
			delete(out)
			return nil, aerr
		}
		k = tape.node_after(doc, v)
	}
	return out[:], nil
}

// Applies attribute `Fact_Override`s from an overlay edit node to an ordered attribute list (arena-allocated).
@(private = "file")
apply_attr_fact_edits :: proc(
	expected: ^[dynamic]markup.Attr_KV,
	facts: []edit.Fact_Override,
	case_fold: bool,
	sc: runtime.Allocator,
) -> runtime.Allocator_Error {
	for f in facts {
		if f.kind != .Attribute { continue }
		if f.deleted || len(f.values) == 0 {
			for i := len(expected^) - 1; i >= 0; i -= 1 {
				if (spell.ascii_eq_fold(expected^[i].name, f.attr) if case_fold else expected^[i].name == f.attr) {
					ordered_remove(expected, i)
				}
			}
			continue
		}
		idx := -1
		for it, i in expected^ {
			if (spell.ascii_eq_fold(it.name, f.attr) if case_fold else it.name == f.attr) {
				idx = i
				break
			}
		}
		if idx >= 0 {
			expected^[idx].val = f.values[0]
		} else {
			aname := f.attr
			if case_fold {
				buf := make([]u8, len(f.attr), sc) or_return
				for c, ci in transmute([]u8)f.attr {
					buf[ci] = c | 0x20 if c - 'A' < 26 else c
				}
				aname = string(buf)
			}
			append(expected, markup.Attr_KV{aname, f.values[0]}) or_return
		}
	}
	return nil
}

@(private = "file")
verify_edited_attributes :: proc(orig: ^tape.Document, a: tape.Node_Index, cn: ^edit.Edit_Node, built: ^tape.Document, b: tape.Node_Index, sc: runtime.Allocator) -> bool {
	buf, berr := make([dynamic]u8, 0, 64, sc)
	if berr != nil { return false }
	expected, eerr := markup.collect_doc_attrs(orig, a, &buf, sc)
	got, gerr := markup.collect_doc_attrs(built, b, &buf, sc)
	if eerr != nil || gerr != nil { return false }
	html_ns := a > 0 && a != tape.ROOT && orig.nodes[a - 1].role == .Key && key_namespace(orig.nodes[a - 1]) == .Html
	if apply_attr_fact_edits(&expected, cn.facts[:], html_ns, sc) != nil { return false }
	if len(expected) != len(got) { return false }
	for i in 0 ..< len(expected) { if expected[i] != got[i] { return false } }
	return true
}
