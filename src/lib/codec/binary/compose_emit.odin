package binary

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Container emission, reorder validation, and map-key sorting for binary commit.

// Slice bounds into `Compose_Frame.sort_buf`: `buf[lo:mid]` is the encoded key, `buf[lo:hi]` is key + value.
@(private = "file")
Sorted_Pair :: struct {
	lo, mid, hi: int,
}

@(private = "file")
Frame_Source :: enum u8 {
	Rep_Obj,
	Rep_Arr,
	Eff_Obj,
	Eff_Arr,
}

@(private = "file")
Frame_Flag :: enum u8 {
	Is_Obj,
	Indefinite,
	Sorting,
	In_Val,
}

@(private = "file")
Frame_Flags :: bit_set[Frame_Flag; u8]

@(private = "file")
Compose_Frame :: struct {
	rep_members:     []edit.Object_Entry,
	rep_elems:       []edit.Handle,
	eff_members:     []edit.Effective_Member,
	eff_elems:       []edit.Effective_Element,
	owned_keys:      []string,
	sort_buf:        [dynamic]u8,
	sort_entries:    [dynamic]Sorted_Pair,
	idx:             int,
	cur_lo:          int,
	cur_mid:         int,
	prev_sort_frame: int,
	base_c:          tape.Node_Index,
	source:          Frame_Source,
	flags:           Frame_Flags,
}

@(private = "file")
frame_len :: #force_inline proc "contextless" (fr: ^Compose_Frame) -> int {
	switch fr.source {
	case .Rep_Obj: return len(fr.rep_members)
	case .Rep_Arr: return len(fr.rep_elems)
	case .Eff_Obj: return len(fr.eff_members)
	case .Eff_Arr: return len(fr.eff_elems)
	}
	return 0
}

@(private = "file")
destroy_compose_frame :: proc(fr: ^Compose_Frame, allocator: runtime.Allocator) {
	switch fr.source {
	case .Eff_Obj:
		edit.destroy_effective_members(fr.eff_members, fr.owned_keys, allocator)
	case .Eff_Arr:
		delete(fr.eff_elems, allocator)
	case .Rep_Obj, .Rep_Arr:
	}
	delete(fr.sort_buf)
	delete(fr.sort_entries)
}

@(private = "file")
emit_tags :: proc(cx: ^Compose_Cx, n: ^edit.Edit_Node, base_c: tape.Node_Index, tags_lo, item_lo: u64, out: ^[dynamic]u8) -> edit.Error {
	if cx.spec.emit_tags != nil {
		return cx.spec.emit_tags(cx.spec.data, cx.doc, n, base_c, tags_lo, item_lo, &cx.dropped, out)
	}
	for f in n.facts {
		if !f.deleted {
			cx.dropped += {f.kind}
		}
	}
	return nil
}

@(private = "file")
validate_container_order :: proc(cx: ^Compose_Cx, d: ^edit.Container_Delta, base_c: tape.Node_Index, bnode: tape.Node, is_obj: bool) -> edit.Error {
	bc := max(0, tape.child_count(cx.doc, base_c, bnode))
	del_stack: [256]bool
	deleted_heap: []bool
	deleted_flags: []bool
	if bc <= len(del_stack) {
		deleted_flags = del_stack[:bc]
	} else {
		deleted_heap = make([]bool, bc, cx.allocator) or_return
		if len(deleted_heap) < bc {
			return .Out_Of_Memory
		}
		deleted_flags = deleted_heap
	}
	defer if deleted_heap != nil {
		delete(deleted_heap, cx.allocator)
	}
	if is_obj {
		if len(d.deleted_keys) == 0 {
			return edit.validate_order(d.order[:], deleted_flags, len(d.inserted_members), cx.allocator)
		}
		c, _, cerr := tape.children(tape.Reader{doc = cx.doc}, base_c, cx.allocator)
		if cerr != nil {
			return cerr
		}
		defer tape.destroy_children(&c)
		bi := 0
		for {
			kn, _, np := tape.next_child(tape.Reader{doc = cx.doc}, &c)
			if np != .Found || bi >= bc {
				break
			}
			tk: edit.Tmp_Text
			if kn != tape.NO_NODE {
				tk = edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
			} else if c.keys_n != 0 {
				tk = edit.decode_token_text_tmp(cx.doc, tape.cell_key(tape.Reader{doc = cx.doc}, c), cx.allocator) or_return
			}
			for dk in d.deleted_keys {
				if dk == tk.text {
					deleted_flags[bi] = true
					break
				}
			}
			edit.free_tmp_text(tk, cx.allocator)
			bi += 1
		}
		return edit.validate_order(d.order[:], deleted_flags[:bi], len(d.inserted_members), cx.allocator)
	}
	for di in d.deleted_indices {
		if u64(di) < u64(bc) {
			deleted_flags[di] = true
		}
	}
	return edit.validate_order(d.order[:], deleted_flags, len(d.inserted_elems), cx.allocator)
}

@(private = "file")
push_compose_frame :: proc(
	cx: ^Compose_Cx,
	stack: ^[dynamic]Compose_Frame,
	sort_frame: ^int,
	fr: Compose_Frame,
	count: int,
) -> runtime.Allocator_Error {
	f := fr
	sorting := .Is_Obj in f.flags && .Sorted_Maps in cx.spec.flags && count > 1
	if sorting {
		sbuf := make([dynamic]u8, 0, 128, cx.allocator) or_return
		if cap(sbuf) < 128 {
			return .Out_Of_Memory
		}
		sent, seerr := make([dynamic]Sorted_Pair, 0, count, cx.allocator)
		if seerr != nil || cap(sent) < count {
			delete(sbuf)
			return seerr if seerr != nil else .Out_Of_Memory
		}
		f.flags += {.Sorting}
		f.sort_buf = sbuf
		f.sort_entries = sent
	}
	f.prev_sort_frame = sort_frame^
	// Appending to `stack` may reallocate it, invalidating any existing `^Compose_Frame` pointers;
	// callers must return to the main loop to re-fetch the active frame and buffer.
	if n_app, perr := append(stack, f); perr != nil || n_app == 0 {
		delete(f.sort_buf)
		delete(f.sort_entries)
		return perr if perr != nil else .Out_Of_Memory
	}
	if sorting {
		sort_frame^ = len(stack^) - 1
	}
	return nil
}

@(private = "file")
emit_untouched :: proc(cx: ^Compose_Cx, dst: ^[dynamic]u8, h: edit.Handle, base_node: tape.Node_Index) -> edit.Error {
	if cx.verbatim_ok {
		tags_lo, _, item_hi := item_span(cx.doc, base_node)
		append(dst, ..cx.src[tags_lo:item_hi]) or_return
		return nil
	}
	return cx.spec.spell_value(cx.spec.data, cx.ov, h, base_node, cx.verbatim_ok, &cx.dropped, dst)
}

@(private = "file")
emit_node :: proc(
	cx: ^Compose_Cx,
	dst: ^[dynamic]u8,
	in_sorted: bool,
	recs: ^[dynamic]edit.Splice_Record,
	stack: ^[dynamic]Compose_Frame,
	sort_frame: ^int,
	h: edit.Handle,
	base_node: tape.Node_Index,
) -> edit.Error {
	// Untouched base subtree -> verbatim byte copy ONLY when target format is compatible and source is contiguous.
	if h == edit.NO_HANDLE {
		return emit_untouched(cx, dst, edit.NO_HANDLE, base_node)
	}
	n, ok := edit.get_node(cx.ov, h)
	if !ok {
		return edit.refuse(.Bad_Handle, "invalid overlay handle")
	}
	if !n.has_edits && n.base != tape.NO_NODE && n.base_ref == tape.NO_NODE {
		return emit_untouched(cx, dst, h, n.base)
	}

	rec_tags_lo, rec_item_lo, rec_item_hi: u64 = tape.NO_BYTE, tape.NO_BYTE, tape.NO_BYTE
	if n.base != tape.NO_NODE {
		rec_tags_lo, rec_item_lo, rec_item_hi = item_span(cx.doc, n.base)
	}
	dst_start := u64(len(dst))

	// Replaced or newly built node:
	if n.state == .Replaced || (n.base == tape.NO_NODE && n.base_ref == tape.NO_NODE) {
		if n.val.kind == .Raw {
			cx.saw_raw = true
		} else if n.val.kind == .Array || n.val.kind == .Object || n.val.kind == .Base_Ref {
			cx.may_add_depth = true
			if n.val.kind == .Object || .Spell_Containers in cx.spec.flags {
				cx.may_add_dups = true
			}
		}
		if .Spell_Containers not_in cx.spec.flags && (n.val.kind == .Array || n.val.kind == .Object) {
			emit_tags(cx, n, tape.NO_NODE, rec_tags_lo, rec_item_lo, dst) or_return
			is_obj := n.val.kind == .Object
			count := len(n.members) if is_obj else len(n.elems)
			cx.spec.put_head(cx.spec.data, is_obj, u64(count), dst) or_return
			fr := Compose_Frame{
				rep_members = n.members[:] if is_obj else nil,
				rep_elems   = n.elems[:] if !is_obj else nil,
				base_c      = tape.NO_NODE,
				source      = .Rep_Obj if is_obj else .Rep_Arr,
				flags       = {.Is_Obj} if is_obj else {},
			}
			push_compose_frame(cx, stack, sort_frame, fr, count) or_return
			record_splice(recs, n.base, in_sorted, rec_tags_lo, rec_item_hi, dst_start, dst, true) or_return
			return nil
		}
		cx.spec.spell_value(cx.spec.data, cx.ov, h, tape.NO_NODE, cx.verbatim_ok, &cx.dropped, dst) or_return
		record_splice(recs, n.base, in_sorted, rec_tags_lo, rec_item_hi, dst_start, dst, false) or_return
		return nil
	}

	// Base node in `.Ancestor` or `.Container_Delta` (including `.Base_Ref` containers with structural edits):
	base_c := edit.node_base_container(n)
	if base_c == tape.NO_NODE {
		return edit.refuse(.Bad_Handle, "missing base container for overlay edit")
	}
	base_tags_lo, base_item_lo, base_item_hi := item_span(cx.doc, base_c)
	bnode := cx.doc.nodes[base_c]
	if bnode.kind < .Array {
		if !cx.verbatim_ok || .No_Prefix_Tags in cx.spec.flags {
			cx.spec.spell_value(cx.spec.data, cx.ov, h, base_c, cx.verbatim_ok, &cx.dropped, dst) or_return
		} else {
			emit_tags(cx, n, base_c, base_tags_lo, base_item_lo, dst) or_return
			append(dst, ..cx.src[base_item_lo:base_item_hi]) or_return
		}
		record_splice(recs, n.base, in_sorted, rec_tags_lo, rec_item_hi, dst_start, dst, false) or_return
		return nil
	}

	// Base container with structural, tag, or descendant edits:
	emit_tags(cx, n, base_c, base_tags_lo, base_item_lo, dst) or_return
	is_obj := bnode.kind == .Object
	was_indef := cx.can_read_src && cx.spec.is_indefinite != nil && n.base != tape.NO_NODE && n.base_ref == tape.NO_NODE && cx.spec.is_indefinite(cx.src, base_item_lo)
	use_indef := was_indef && .Strict not_in cx.spec.flags && cx.spec.put_indefinite != nil

	if n.base_ref != tape.NO_NODE {
		cx.may_add_depth = true
	}
	if d := n.delta; n.state == .Container_Delta && d != nil {
		if is_obj && (len(d.inserted_members) > 0 || len(d.renamed_members) > 0) {
			cx.may_add_dups = true
		}
		if len(d.inserted_members) > 0 || len(d.inserted_elems) > 0 {
			cx.may_add_depth = true
		}
		if len(d.order) > 0 {
			validate_container_order(cx, d, base_c, bnode, is_obj) or_return
		}
	}

	fr := Compose_Frame{
		base_c = base_c,
		source = .Eff_Obj if is_obj else .Eff_Arr,
		flags  = ({.Is_Obj} if is_obj else {}) + ({.Indefinite} if use_indef else {}),
	}
	ok_push := false
	defer if !ok_push {
		destroy_compose_frame(&fr, cx.allocator)
	}
	count := 0
	if is_obj {
		fr.eff_members, fr.owned_keys = edit.effective_members(cx.ov, h, cx.allocator) or_return
		count = len(fr.eff_members)
	} else {
		fr.eff_elems = edit.effective_elements(cx.ov, h, cx.allocator) or_return
		count = len(fr.eff_elems)
	}

	head_start := len(dst)
	if use_indef {
		cx.spec.put_indefinite(cx.spec.data, is_obj, dst) or_return
	} else {
		cx.spec.put_head(cx.spec.data, is_obj, u64(count), dst) or_return
	}
	head_changed := true
	if cx.spec.head_len != nil && cx.can_read_src && n.base != tape.NO_NODE && n.base_ref == tape.NO_NODE {
		orig_head_len := cx.spec.head_len(cx.src, base_item_lo)
		head_changed = u64(len(dst) - head_start) != orig_head_len
	}
	sorting := is_obj && .Sorted_Maps in cx.spec.flags && count > 1
	// Any structural edit, tag edit on container, sorting, framing/head change, or cross-spec upgrade forces `full_rewalk`.
	if n.state == .Container_Delta || n.base_ref != tape.NO_NODE || sorting || len(n.facts) > 0 || head_changed || was_indef != use_indef || !cx.verbatim_ok {
		record_splice(recs, n.base, in_sorted, rec_tags_lo, rec_item_hi, dst_start, dst, true) or_return
	}

	push_compose_frame(cx, stack, sort_frame, fr, count) or_return
	ok_push = true
	return nil
}

@(private = "file")
record_splice :: proc(
	recs: ^[dynamic]edit.Splice_Record, base: tape.Node_Index, in_sorted: bool,
	src_lo, src_hi, dst_lo: u64, dst: ^[dynamic]u8, full_rewalk: bool,
) -> runtime.Allocator_Error {
	if base == tape.NO_NODE || in_sorted { return nil }
	// When `full_rewalk`, `dst_hi = dst_lo` is a placeholder; `splice_document` rebuilds the document.
	n_app, err := append(recs, edit.Splice_Record{
		src_lo = src_lo, src_hi = src_hi, dst_lo = dst_lo,
		dst_hi = dst_lo if full_rewalk else u64(len(dst)),
		base_node = base, full_rewalk = full_rewalk, subtree_only = !full_rewalk,
	})
	return err if err != nil else (.Out_Of_Memory if n_app == 0 else nil)
}

// Iterative binary serializer over `cx.ov`: copies untouched compatible subtrees verbatim and delegates
// edited/upgraded subtrees to `cx.spec` callbacks without native recursion.
@(private)
emit_iterative :: proc(cx: ^Compose_Cx, out: ^[dynamic]u8, recs: ^[dynamic]edit.Splice_Record) -> edit.Error {
	stack := make([dynamic]Compose_Frame, 0, 32, cx.allocator) or_return
	if cap(stack) < 32 {
		return .Out_Of_Memory
	}
	defer {
		for &fr in stack {
			destroy_compose_frame(&fr, cx.allocator)
		}
		delete(stack)
	}

	sort_frame := -1
	emit_node(cx, out, false, recs, &stack, &sort_frame, cx.ov.root, tape.ROOT) or_return

	for len(stack) > 0 {
		fr := &stack[len(stack) - 1]
		target_buf := &stack[sort_frame].sort_buf if sort_frame >= 0 else out
		in_sorted := sort_frame >= 0

		if .Sorting in fr.flags && .In_Val in fr.flags {
			if n_app, aerr := append(&fr.sort_entries, Sorted_Pair{lo = fr.cur_lo, mid = fr.cur_mid, hi = len(fr.sort_buf)}); aerr != nil || n_app == 0 {
				return aerr if aerr != nil else .Out_Of_Memory
			}
			fr.flags -= {.In_Val}
		}

		if fr.idx >= frame_len(fr) {
			prev_sf := fr.prev_sort_frame
			parent_buf := &stack[prev_sf].sort_buf if prev_sf >= 0 else out
			if .Sorting in fr.flags {
				sort_encoded_pairs(fr.sort_entries[:], fr.sort_buf[:], .Length_First in cx.spec.flags)
				for e in fr.sort_entries {
					append(parent_buf, ..fr.sort_buf[e.lo:e.hi]) or_return
				}
			}
			if .Indefinite in fr.flags && cx.spec.put_break != nil {
				cx.spec.put_break(cx.spec.data, parent_buf) or_return
			}
			destroy_compose_frame(fr, cx.allocator)
			pop(&stack)
			sort_frame = prev_sf
			continue
		}

		item_idx := fr.idx
		fr.idx += 1
		if .Sorting in fr.flags {
			fr.cur_lo = len(fr.sort_buf)
		}

		child_h := edit.NO_HANDLE
		child_base := tape.NO_NODE
		switch fr.source {
		case .Rep_Obj:
			m := fr.rep_members[item_idx]
			cx.spec.put_key(cx.spec.data, m.key, tape.NO_NODE, target_buf) or_return
			child_h = m.value
		case .Rep_Arr:
			child_h = fr.rep_elems[item_idx]
		case .Eff_Obj:
			m := fr.eff_members[item_idx]
			use_key_str := m.is_inserted || m.renamed || m.base_key == tape.NO_NODE || (!cx.verbatim_ok && cx.spec.put_base_key == nil)
			if use_key_str {
				cx.spec.put_key(cx.spec.data, m.key, m.base_key, target_buf) or_return
			} else if cx.verbatim_ok {
				ktlo, _, khi := item_span(cx.doc, m.base_key)
				append(target_buf, ..cx.src[ktlo:khi]) or_return
			} else {
				cx.spec.put_base_key(cx.spec.data, cx.doc, m.base_key, &cx.dropped, target_buf) or_return
			}
			child_h, child_base = m.handle, m.base_val
		case .Eff_Arr:
			e := fr.eff_elems[item_idx]
			if cx.verbatim_ok && !in_sorted && e.handle == edit.NO_HANDLE {
				run_lo, _, run_hi := item_span(cx.doc, e.base)
				for fr.idx < len(fr.eff_elems) {
					ne := fr.eff_elems[fr.idx]
					if ne.handle != edit.NO_HANDLE {
						break
					}
					nlo, _, nhi := item_span(cx.doc, ne.base)
					if nlo != run_hi {
						break
					}
					run_hi = nhi
					fr.idx += 1
				}
				append(target_buf, ..cx.src[run_lo:run_hi]) or_return
				continue
			}
			child_h, child_base = e.handle, e.base
		}

		if .Sorting in fr.flags {
			fr.cur_mid = len(fr.sort_buf)
			fr.flags += {.In_Val}
		}
		emit_node(cx, target_buf, in_sorted, recs, &stack, &sort_frame, child_h, child_base) or_return
	}
	return nil
}

// Orders encoded map `(key, value)` byte ranges by their keys, shortest first when `length_first`.
@(private = "file")
sort_encoded_pairs :: proc(entries: []Sorted_Pair, buf: []u8, length_first: bool) {
	Keys :: struct {
		buf:          []u8,
		length_first: bool,
	}
	keys := Keys{buf, length_first}
	base_sort.by_with_data(entries, proc(a, b: Sorted_Pair, user_data: rawptr) -> bool {
		keys := (^Keys)(user_data)
		ka, kb := keys.buf[a.lo:a.mid], keys.buf[b.lo:b.mid]
		if keys.length_first && len(ka) != len(kb) {
			return len(ka) < len(kb)
		}
		return string(ka) < string(kb)
	}, &keys)
}
