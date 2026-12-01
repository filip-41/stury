package html

import "base:runtime"
import "core:container/handle_map"
import "core:slice"
import "core:strings"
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
		for n in edit.dynamic_iter_next(&it) {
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
	if spec == .Html && (count_elem_children(&built, tape.ROOT) != 1 || count_elem_children(&built, tape.ROOT) != count_elem_children(ov.base, tape.ROOT)) {
		return edit.refuse(.Invalid_Result, "edited document root does not hold single html element")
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
	edit_h:      Handle,
	is_inserted: bool,
	is_arr_rep:  bool,
	arr_elems:   []Handle,
}

@(private)
ensure_html_parents :: proc(ov: ^Overlay) -> (err: runtime.Allocator_Error) {
	if ov.parents != nil { return nil }
	n := len(ov.base.nodes)
	p := make([]tape.Node_Index, n, ov.allocator) or_return
	defer if err != nil { delete(p, ov.allocator) }
	slice.fill(p, tape.NO_NODE)
	Frame :: struct { node, end: tape.Node_Index }
	st := make([dynamic]Frame, 0, 32, ov.allocator) or_return
	defer delete(st)
	if n > 0 && ov.base.nodes[0].kind > .Plain { append(&st, Frame{0, tape.Node_Index(ov.base.nodes[0].n)}) or_return }
	for i := tape.Node_Index(1); int(i) < n; {
		for len(st) > 0 && st[len(st) - 1].end <= i { _ = pop(&st) }
		parent := st[len(st) - 1].node if len(st) > 0 else tape.ROOT
		p[i] = parent
		nd := ov.base.nodes[i]
		if nd.role == .Key {
			if val := i + 1; int(val) < n {
				p[val] = parent
				if ov.base.nodes[val].kind > .Plain { append(&st, Frame{val, val + tape.Node_Index(ov.base.nodes[val].n)}) or_return }
			}
			i += 2
			continue
		}
		if nd.kind > .Plain { append(&st, Frame{i, i + tape.Node_Index(nd.n)}) or_return }
		i += 1
	}
	ov.parents = p
	return nil
}

@(private = "file")
Verify_Pair :: struct { a, b: tape.Node_Index, follow_ov: bool }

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
	if len(out) > 1 { slice.sort(out[:]) }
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
	stack, serr := make([dynamic]Verify_Pair, 0, 16, sc)
	if serr != nil { return false }
	if _, aerr := append(&stack, Verify_Pair{a, b, true}); aerr != nil { return false }
	for len(stack) > 0 {
		pair := pop(&stack)
		base_n, built_n := ov.base.nodes[pair.a], built.nodes[pair.b]
		cn: ^edit.Edit_Node
		has_cn := false
		if pair.follow_ov {
			if ch, has := ov.by_base[pair.a]; has { cn, has_cn = edit.get_node(ov, ch) }
		}
		if !(has_cn && edit_node_dirty(cn)) {
			if !pair.follow_ov || !has_dirty_in_range(unlinked_dirty, pair.a, tape.node_after(ov.base, pair.a)) {
				if !same_untouched_subtree(ov.base, pair.a, built, pair.b, sc) { return false }
				continue
			}
		}
		if has_cn && cn.has_edits && has_attr_fact(cn) {
			if !verify_edited_attributes(ov.base, pair.a, cn, built, pair.b, sc) { return false }
		} else if !same_attributes(ov.base, pair.a, built, pair.b) {
			return false
		}
		if has_cn && cn.has_edits && cn.state == .Replaced {
			if !verify_replaced_content(built, pair.b, build_opts, sc) || !verify_edit_handle(ov, cn.handle, built, pair.b, build_opts, sc) { return false }
			continue
		}
		if has_cn && cn.has_edits && cn.state == .Container_Delta && cn.delta != nil {
			if built_n.kind != .Object || !verify_container_delta(ov, built, pair.a, pair.b, cn.delta, &stack, build_opts, true, sc) { return false }
			continue
		}
		if base_n.kind != built_n.kind {
			if !(has_cn && len(cn.facts) > 0 && base_n.kind <= .Plain && base_n.kind != .Null && built_n.kind <= .Plain && built_n.kind != .Null) { return false }
		}
		if base_n.kind != .Object {
			if !same_scalar(ov.base, pair.a, built, pair.b, sc) { return false }
			continue
		}
		array_rep: [dynamic]string
		ka, end_a := pair.a + 1, tape.node_after(ov.base, pair.a)
		kb, end_b := pair.b + 1, tape.node_after(built, pair.b)
		for ka < end_a {
			va := tape.node_after(ov.base, ka)
			next_ka := tape.node_after(ov.base, va)
			is_txt := tape.is_text_key(ov.base.nodes[ka])
			if !is_txt && len(array_rep) > 0 {
				kbuf: [256]u8 = ---
				kn, _ := key_name_temp(ov.base, ka, kbuf[:], sc)
				if slice.contains(array_rep[:], kn) {
					ka = next_ka
					continue
				}
			}
			child_cn: ^edit.Edit_Node
			child_has := false
			if pair.follow_ov {
				if ch, h_ok := ov.by_base[va]; h_ok { child_cn, child_has = edit.get_node(ov, ch) }
			}
			if child_has && child_cn.has_edits && child_cn.state == .Replaced && child_cn.val.kind == .Array && !is_txt {
				if array_rep.allocator.procedure == nil {
					ar_err: runtime.Allocator_Error
					array_rep, ar_err = make([dynamic]string, 0, 2, sc)
					if ar_err != nil { return false }
				}
				if _, aerr := append(&array_rep, scalar_sc(ov.base, ka, sc)); aerr != nil { return false }
				for eh in child_cn.elems {
					if kb >= end_b { return false }
					vb := tape.node_after(built, kb)
					if !same_key(ov.base, ka, built, kb, sc) || !verify_edit_handle(ov, eh, built, vb, build_opts, sc) { return false }
					kb = tape.node_after(built, vb)
				}
				ka = next_ka
				continue
			}
			if kb >= end_b { return false }
			vb := tape.node_after(built, kb)
			if !same_key(ov.base, ka, built, kb, sc) { return false }
			child_dirty := (child_has && edit_node_dirty(child_cn)) || (pair.follow_ov && has_dirty_in_range(unlinked_dirty, va, next_ka))
			if !child_dirty {
				if !same_untouched_subtree(ov.base, va, built, vb, sc) { return false }
			} else {
				if _, aerr := append(&stack, Verify_Pair{va, vb, pair.follow_ov}); aerr != nil { return false }
			}
			ka = next_ka
			kb = tape.node_after(built, vb)
		}
		if kb != end_b { return false }
	}
	return true
}

@(private = "file")
verify_container_delta :: proc(ov: ^Overlay, built: ^tape.Document, a, b: tape.Node_Index, d: ^edit.Container_Delta, stack: ^[dynamic]Verify_Pair, build_opts: Options, follow_by_base: bool, sc: runtime.Allocator) -> bool {
	ca, err_a := collect_children_pairs(ov.base, a, sc)
	cb, err_b := collect_children_pairs(built, b, sc)
	if err_a != nil || err_b != nil { return false }
	items, err_i := make([dynamic]Verify_Item, 0, len(ca) + len(d.inserted_members), sc)
	base_items, err_bi := make([dynamic]Verify_Item, 0, len(ca), sc)
	array_rep, err_ar := make([dynamic]string, 0, 2, sc)
	if err_i != nil || err_bi != nil || err_ar != nil { return false }

	kbuf: [256]u8 = ---
	for cp, idx in ca {
		is_txt := tape.is_text_key(ov.base.nodes[cp.k])
		kname, _ := key_name_temp(ov.base, cp.k, kbuf[:], sc)
		del := slice.contains(d.deleted_keys[:], kname) || (!is_txt && slice.contains(array_rep[:], kname))
		eff_name, renamed := "", false
		if !del {
			for r in d.renamed_members { if r.old_key == kname { eff_name, renamed = r.new_key, true; break } }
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
					if _, aerr := append(&array_rep, kn_saved); aerr != nil { return false }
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
		slice.stable_sort_by(items[:], proc(x, y: Verify_Item) -> bool { return x.src_lo < y.src_lo if x.src_lo != y.src_lo else x.seq < y.seq })
	}

	bi := 0
	for it in items {
		if it.is_arr_rep {
			for eh in it.arr_elems {
				if bi >= len(cb) || scalar_sc(built, cb[bi].k, sc) != it.key_name || !verify_edit_handle(ov, eh, built, cb[bi].v, build_opts, sc) { return false }
				bi += 1
			}
			continue
		}
		if bi >= len(cb) { return false }
		if it.is_inserted {
			if scalar_sc(built, cb[bi].k, sc) != it.key_name || !verify_edit_handle(ov, it.edit_h, built, cb[bi].v, build_opts, sc) { return false }
			bi += 1
			continue
		}
		if it.renamed {
			if scalar_sc(built, cb[bi].k, sc) != it.key_name { return false }
		} else if !same_key(ov.base, it.base_k, built, cb[bi].k, sc) {
			return false
		}
		if follow_by_base && !ov.unlinked_parents && !has_edited_base_node(ov, it.base_v) {
			if !same_untouched_subtree(ov.base, it.base_v, built, cb[bi].v, sc) { return false }
		} else {
			if _, aerr := append(stack, Verify_Pair{it.base_v, cb[bi].v, follow_by_base}); aerr != nil { return false }
		}
		bi += 1
	}
	return bi == len(cb)
}

@(private = "file")
verify_edit_handle :: proc(ov: ^Overlay, root_h: Handle, built: ^tape.Document, root_b: tape.Node_Index, build_opts: Options, sc: runtime.Allocator) -> bool {
	Handle_Check :: struct { is_pair: bool, h: Handle, a, b: tape.Node_Index }
	stack, serr := make([dynamic]Handle_Check, 0, 16, sc)
	delta_pairs, derr := make([dynamic]Verify_Pair, 0, 8, sc)
	if serr != nil || derr != nil { return false }
	if _, aerr := append(&stack, Handle_Check{h = root_h, b = root_b}); aerr != nil { return false }

	for len(stack) > 0 {
		item := pop(&stack)
		if item.is_pair {
			if !verify_subtree_counts(ov, built, item.a, item.b, build_opts, sc) { return false }
			continue
		}
		if item.h == edit.NO_HANDLE { continue }
		n, ok := edit.get_node(ov, item.h)
		if !ok { continue }
		b := item.b
		bn := built.nodes[b]
		if n.state == .Replaced {
			#partial switch n.val.kind {
			case .Null:
				if !(bn.kind == .Null || (bn.kind == .Plain && bn.n == 0)) { return false }
			case .Raw:
				if !verify_replaced_content(built, b, build_opts, sc) { return false }
			case .Base_Ref:
				if n.val.base_ref != tape.NO_NODE && int(n.val.base_ref) < len(ov.base.nodes) {
					if len(n.facts) > 0 && has_attr_fact(n) && !verify_edited_attributes(ov.base, n.val.base_ref, n, built, b, sc) { return false }
					if !same_subtree(ov.base, n.val.base_ref, built, b, false, true, sc) { return false }
				}
			case .Object:
				if bn.kind != .Object { return false }
				cb, cerr := collect_children_pairs(built, b, sc)
				if cerr != nil { return false }
				bi := 0
				for m in n.members {
					if en, eok := edit.get_node(ov, m.value); eok && en.state == .Replaced && en.val.kind == .Array {
						for eh in en.elems {
							if bi >= len(cb) || scalar_sc(built, cb[bi].k, sc) != m.key { return false }
							if _, aerr := append(&stack, Handle_Check{h = eh, b = cb[bi].v}); aerr != nil { return false }
							bi += 1
						}
						continue
					}
					if bi >= len(cb) || scalar_sc(built, cb[bi].k, sc) != m.key { return false }
					if _, aerr := append(&stack, Handle_Check{h = m.value, b = cb[bi].v}); aerr != nil { return false }
					bi += 1
				}
				if bi != len(cb) { return false }
			case .Array:
			case:
				if bn.kind == .Object { return false }
				buf: [64]u8 = ---
				want := scalar_edit_val_str(&n.val, buf[:])
				if bn.kind == .Null { if want != "" { return false } } else if scalar_sc(built, b, sc) != want { return false }
			}
		} else if n.state == .Container_Delta && n.delta != nil {
			base_c := edit.node_base_container(n)
			if base_c == tape.NO_NODE || bn.kind != .Object { return false }
			if has_attr_fact(n) {
				if !verify_edited_attributes(ov.base, base_c, n, built, b, sc) { return false }
			} else if !same_attributes(ov.base, base_c, built, b) {
				return false
			}
			clear(&delta_pairs)
			if !verify_container_delta(ov, built, base_c, b, n.delta, &delta_pairs, build_opts, n.base != tape.NO_NODE, sc) { return false }
			for dp in delta_pairs {
				if dp.follow_ov {
					if _, aerr := append(&stack, Handle_Check{is_pair = true, a = dp.a, b = dp.b}); aerr != nil { return false }
				} else if !same_subtree(ov.base, dp.a, built, dp.b, false, true, sc) {
					return false
				}
			}
		}
	}
	return true
}

// Unified iterative subtree comparison (used by both `Base_Ref` and `verify_replaced_content`).
@(private = "file")
same_subtree :: proc(a: ^tape.Document, na: tape.Node_Index, b: ^tape.Document, nb: tape.Node_Index, check_attrs, loose_scalar: bool, sc: runtime.Allocator) -> bool {
	stack, serr := make([dynamic]Verify_Pair, 0, 16, sc)
	if serr != nil { return false }
	if _, err := append(&stack, Verify_Pair{na, nb, false}); err != nil { return false }
	for len(stack) > 0 {
		pair := pop(&stack)
		nda, ndb := a.nodes[pair.a], b.nodes[pair.b]
		if nda.kind != ndb.kind {
			if !(loose_scalar && nda.kind <= .Plain && nda.kind != .Null && ndb.kind <= .Plain && ndb.kind != .Null) { return false }
		}
		if nda.kind != .Object {
			if scalar_sc(a, pair.a, sc) != scalar_sc(b, pair.b, sc) { return false }
			continue
		}
		ca, err_a := collect_children_pairs(a, pair.a, sc)
		cb, err_b := collect_children_pairs(b, pair.b, sc)
		if err_a != nil || err_b != nil || len(ca) != len(cb) { return false }
		for i := len(ca) - 1; i >= 0; i -= 1 {
			if check_attrs {
				if !same_key(a, ca[i].k, b, cb[i].k, sc) || !same_attributes(a, ca[i].v, b, cb[i].v) { return false }
			} else if scalar_sc(a, ca[i].k, sc) != scalar_sc(b, cb[i].k, sc) {
				return false
			}
			if _, err := append(&stack, Verify_Pair{ca[i].v, cb[i].v, false}); err != nil { return false }
		}
	}
	return true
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
scalar_temp :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, buf: []u8) -> (string, bool) {
	n := doc.nodes[at]
	if n.kind == .True { return "true", true }
	if n.kind == .False { return "false", true }
	if n.kind == .Null { return "", true }
	if n.kind == .Number && .Binary not_in doc.format.caps { return string(tape.span_bytes(doc, n.lo, n.n)), true }
	if (n.kind == .String || n.kind == .Plain) && !tape.text_decodes(n) && .Held not_in doc.flags {
		if n.role == .Key { if fx := table_key_text(doc.src, n); len(fx) > 0 { return fx, true } }
		return string(doc.src[n.lo:][:n.n]), true
	}
	return tape.node_text(doc, at, buf)
}

@(private = "file")
same_scalar :: proc(x: ^tape.Document, ia: tape.Node_Index, y: ^tape.Document, ib: tape.Node_Index, sc: runtime.Allocator) -> bool {
	na, nb := x.nodes[ia], y.nodes[ib]
	if na.kind == nb.kind {
		if na.kind == .Null || na.kind == .True || na.kind == .False { return true }
		if .Held not_in x.flags && .Held not_in y.flags {
			if (na.kind == .Number && .Binary not_in x.format.caps && .Binary not_in y.format.caps) ||
				((na.kind == .String || na.kind == .Plain) && !tape.text_decodes(na) && !tape.text_decodes(nb)) {
				return na.n == nb.n && string(x.src[na.lo:][:na.n]) == string(y.src[nb.lo:][:nb.n])
			}
		}
	}
	buf_a, buf_b: [256]u8 = ---, ---
	sa, ok_a := scalar_temp(x, ia, buf_a[:])
	sb, ok_b := scalar_temp(y, ib, buf_b[:])
	if ok_a && ok_b { return sa == sb }
	if !ok_a { sa = scalar_sc(x, ia, sc) }
	if !ok_b { sb = scalar_sc(y, ib, sc) }
	return sa == sb
}

@(private = "file")
facts_lower_bound :: proc "contextless" (facts: []tape.Fact, at: tape.Node_Index) -> int #no_bounds_check {
	lo, hi := 0, len(facts)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if facts[mid].node < at { lo = mid + 1 } else { hi = mid }
	}
	return lo
}

@(private = "file")
same_attributes_range :: proc "contextless" (x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, count: tape.Node_Index) -> bool #no_bounds_check {
	if .Attribute not_in x.present && .Attribute not_in y.present { return true }
	end_a, end_b := a + count, b + count
	fa, fb := x.facts, y.facts
	fa_has := len(fa) > 0 && fa[0].node < end_a && fa[len(fa) - 1].node >= a
	fb_has := len(fb) > 0 && fb[0].node < end_b && fb[len(fb) - 1].node >= b
	if !fa_has && !fb_has { return true }
	i := facts_lower_bound(fa, a) if fa_has else len(fa)
	j := facts_lower_bound(fb, b) if fb_has else len(fb)
	for {
		for i < len(fa) && fa[i].node < end_a && fa[i].kind != .Attribute { i += 1 }
		for j < len(fb) && fb[j].node < end_b && fb[j].kind != .Attribute { j += 1 }
		in_a := i < len(fa) && fa[i].node < end_a
		in_b := j < len(fb) && fb[j].node < end_b
		if !in_a || !in_b { return in_a == in_b }
		fx, fy := fa[i], fb[j]
		if fx.node - a != fy.node - b || fx.n != fy.n { return false }
		if string(x.src[fx.lo:][:fx.n]) != string(y.src[fy.lo:][:fy.n]) { return false }
		i, j = i + 1, j + 1
	}
}

@(private = "file")
same_attributes :: proc "contextless" (x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index) -> bool {
	return same_attributes_range(x, a, y, b, 1)
}

@(private = "file")
same_untouched_subtree :: proc(x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, sc: runtime.Allocator) -> bool {
	na0, nb0 := x.nodes[a], y.nodes[b]
	if na0.kind != nb0.kind || na0.role != nb0.role { return false }
	count := tape.Node_Index(1)
	if na0.kind >= .Array {
		if na0.n != nb0.n { return false }
		count = tape.Node_Index(na0.n)
	}
	if int(a) + int(count) > len(x.nodes) || int(b) + int(count) > len(y.nodes) { return false }
	if !same_attributes_range(x, a, y, b, count) { return false }
	if count == 1 {
		return true if na0.kind >= .Array else same_scalar(x, a, y, b, sc)
	}
	no_held := .Held not_in x.flags && .Held not_in y.flags
	x_nodes, y_nodes := x.nodes, y.nodes
	x_src, y_src := x.src, y.src
	#no_bounds_check for k := tape.Node_Index(1); k < count; k += 1 {
		ia, ib := a + k, b + k
		na, nb := x_nodes[ia], y_nodes[ib]
		if na.role != nb.role || na.kind != nb.kind { return false }
		if na.role == .Key {
			if no_held && na.spelling == nb.spelling && na.n == nb.n {
				if na.n == 0 || string(x_src[na.lo:][:na.n]) == string(y_src[nb.lo:][:nb.n]) { continue }
			}
			if !same_key(x, ia, y, ib, sc) { return false }
		} else if na.kind >= .Array {
			if na.n != nb.n { return false }
		} else {
			if no_held && (na.kind == .Plain || na.kind == .String) && !tape.text_decodes(na) && !tape.text_decodes(nb) {
				if na.n != nb.n || string(x_src[na.lo:][:na.n]) != string(y_src[nb.lo:][:nb.n]) { return false }
				continue
			}
			if !same_scalar(x, ia, y, ib, sc) { return false }
		}
	}
	return true
}

@(private = "file")
has_attr_fact :: proc "contextless" (cn: ^edit.Edit_Node) -> bool {
	for f in cn.facts { if f.kind == .Attribute { return true } }
	return false
}

@(private = "file")
verify_edited_attributes :: proc(orig: ^tape.Document, a: tape.Node_Index, cn: ^edit.Edit_Node, built: ^tape.Document, b: tape.Node_Index, sc: runtime.Allocator) -> bool {
	Attr :: struct { name, val: string }
	collect_attrs :: proc(doc: ^tape.Document, v: tape.Node_Index, sc: runtime.Allocator) -> ([dynamic]Attr, bool) {
		out, merr := make([dynamic]Attr, 0, 4, sc)
		if merr != nil { return nil, false }
		for bf in tape.facts_of(doc, v) {
			if bf.kind != .Attribute { continue }
			kt, vt := tape.attribute(doc, bf)
			if _, aerr := append(&out, Attr{scalar_tok_sc(doc, kt, sc), scalar_tok_sc(doc, vt, sc)}); aerr != nil { return nil, false }
		}
		return out, true
	}
	expected, ok_e := collect_attrs(orig, a, sc)
	got, ok_g := collect_attrs(built, b, sc)
	if !ok_e || !ok_g { return false }
	html_ns := a > 0 && a != tape.ROOT && orig.nodes[a - 1].role == .Key && key_namespace(orig.nodes[a - 1]) == .Html
	for f in cn.facts {
		if f.kind != .Attribute { continue }
		idx := -1
		for it, i in expected {
			if (strings.equal_fold(it.name, f.attr) if html_ns else it.name == f.attr) { idx = i; break }
		}
		if f.deleted || len(f.values) == 0 {
			if idx >= 0 { ordered_remove(&expected, idx) }
		} else if idx >= 0 {
			expected[idx].val = f.values[0]
		} else {
			aname := f.attr
			if html_ns {
				lerr: runtime.Allocator_Error
				aname, lerr = strings.to_lower(f.attr, sc)
				if lerr != nil { return false }
			}
			if _, aerr := append(&expected, Attr{aname, f.values[0]}); aerr != nil { return false }
		}
	}
	if len(expected) != len(got) { return false }
	for i in 0 ..< len(expected) { if expected[i] != got[i] { return false } }
	return true
}

@(private = "file")
scalar_sc :: proc(doc: ^tape.Document, at: tape.Node_Index, sc: runtime.Allocator) -> string {
	n := doc.nodes[at]
	if n.kind == .True { return "true" }
	if n.kind == .False { return "false" }
	if n.kind == .Null { return "" }
	if n.kind == .Number && .Binary not_in doc.format.caps { return string(tape.span_bytes(doc, n.lo, n.n)) }
	if (n.kind == .String || n.kind == .Plain) && !tape.text_decodes(n) && .Held not_in doc.flags {
		if n.role == .Key { if fx := table_key_text(doc.src, n); len(fx) > 0 { return fx } }
		return string(doc.src[n.lo:][:n.n])
	}
	buf, err := make([]u8, max(tape.text_room(doc, at), int(n.n), 64), sc)
	if err != nil { return "" }
	s, ok := tape.node_text(doc, at, buf)
	return s if ok else ""
}

@(private = "file")
scalar_tok_sc :: proc(doc: ^tape.Document, tok: tape.Token, sc: runtime.Allocator) -> string {
	buf, err := make([]u8, max(tape.text_room(doc, tok), int(tok.n), 16), sc)
	if err != nil { return "" }
	s, ok := tape.node_text(doc, tok, buf)
	return s if ok else ""
}

@(private)
collect_children_pairs :: proc(doc: ^tape.Document, c: tape.Node_Index, a: runtime.Allocator) -> (pairs: []Child_Pair, err: runtime.Allocator_Error) {
	if c == tape.NO_NODE || int(c) >= len(doc.nodes) || doc.nodes[c].kind != .Object { return nil, nil }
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

@(private = "file")
count_elem_children :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> (cnt: int) {
	if doc.nodes[v].kind != .Object { return 0 }
	for k, end := v + 1, tape.node_after(doc, v); k < end; {
		val := tape.node_after(doc, k)
		if !tape.is_text_key(doc.nodes[k]) { cnt += 1 }
		k = tape.node_after(doc, val)
	}
	return
}

@(private)
key_name_temp :: proc(doc: ^tape.Document, k: tape.Node_Index, buf: []u8, a: runtime.Allocator) -> (string, bool) {
	t := doc.nodes[k]
	if fx := table_key_text(doc.src, t); len(fx) > 0 { return fx, false }
	if !tape.text_decodes(t) && .Held not_in doc.flags { return string(doc.src[t.lo:][:t.n]), false }
	if res, ok := tape.node_text(doc, k, buf); ok { return res, false }
	return scalar_name_of(doc, k, a), true
}

@(private)
scalar_name_of :: proc(doc: ^tape.Document, k: tape.Node_Index, a: runtime.Allocator) -> string {
	buf, err := make([]u8, max(tape.text_room(doc, k), int(doc.nodes[k].n), 16), a)
	if err != nil { return strings.clone("div", a) }
	s, ok := tape.node_text(doc, k, buf)
	out := strings.clone(s if ok else "div", a)
	delete(buf, a)
	return out
}
