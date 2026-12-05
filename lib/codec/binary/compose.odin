package binary

import "base:runtime"
import "core:container/handle_map"
import "core:slice"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Binary-family composer (CBOR, MessagePack, and compatible binary wire formats).
//
// Preserves untouched sub-item byte spans verbatim when target compatibility allows it, delegates modified
// or upgraded subtrees to format callbacks, supports container/leaf tags, sorts modified maps when
// `.Sorted_Maps` is set, validates reorder permutations, handles `.Base_Ref` containers, and uses an
// explicit heap stack (zero native recursion).

Compose_Flag :: enum u8 {
	Same_Family,      // `ov.base.format` belongs to the target binary format family
	Strict,           // shortest heads, definite containers
	Sorted_Maps,      // sort modified maps by encoded key
	Length_First,     // shorter encoded key first, then lexicographic
	No_Prefix_Tags,   // tags alter leaf encoding (fact-edited leaves delegate to `spell_value`)
	Spell_Containers, // replaced `.Array`/`.Object` delegate to `spell_value`
}

Compose_Flags :: bit_set[Compose_Flag; u8]

Compose_Spec :: struct {
	target:         ^tape.Format,
	flags:          Compose_Flags,
	// Optional: returns original container head byte length at `src[at]` for head-shrink detection.
	// When nil, `head_changed` is conservatively treated as true.
	head_len:       proc "contextless" (src: []u8, at: u64) -> u64,
	// Optional: reports whether the container at `src[at]` uses indefinite-length framing (nil if unsupported).
	is_indefinite:  proc "contextless" (src: []u8, at: u64) -> bool,
	// Optional: writes an indefinite-length container open marker (required when `is_indefinite != nil`).
	put_indefinite: proc(data: rawptr, is_obj: bool, out: ^[dynamic]u8) -> edit.Error,
	// Optional: writes an indefinite-length container close/break marker (required when `is_indefinite != nil`).
	put_break:      proc(data: rawptr, out: ^[dynamic]u8) -> edit.Error,
	// Encodes a definite container head `(is_obj, count)` into `out`.
	put_head:       proc(data: rawptr, is_obj: bool, count: u64, out: ^[dynamic]u8) -> edit.Error,
	// Encodes a UTF-8 map key string into `out`.
	put_key:        proc(data: rawptr, key: string, node: tape.Node_Index, out: ^[dynamic]u8) -> edit.Error,
	// Optional: encodes an untouched non-verbatim base map key (preserving non-string keys).
	put_base_key:   proc(data: rawptr, doc: ^tape.Document, base_key: tape.Node_Index, dropped: ^tape.Facts, out: ^[dynamic]u8) -> edit.Error,
	// Optional: validates and emits tags on a node, recording any dropped non-tag facts.
	emit_tags:      proc(data: rawptr, doc: ^tape.Document, n: ^edit.Edit_Node, base_c: tape.Node_Index, tags_lo, item_lo: u64, dropped: ^tape.Facts, out: ^[dynamic]u8) -> edit.Error,
	// Encodes an `edit.Edit_Node` `h` (or untouched `base_node` when `h == edit.NO_HANDLE`) into `out`.
	spell_value:    proc(data: rawptr, ov: ^edit.Overlay, h: edit.Handle, base_node: tape.Node_Index, verbatim_ok: bool, dropped: ^tape.Facts, out: ^[dynamic]u8) -> edit.Error,
	// Validates final binary output.
	validate:       proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error,
	data:           rawptr,
}

@(require_results)
item_span :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (tags_lo, item_lo, item_hi: u64) {
	item_lo, item_hi, _ = edit.node_byte_span(doc, at)
	tags_lo = item_lo
	for f in tape.facts_of(doc, at) {
		if f.kind == .Tag_Number && f.lo < tags_lo {
			tags_lo = f.lo
		}
	}
	return tags_lo, item_lo, item_hi
}

@(require_results)
commit :: proc(
	ov: ^edit.Overlay,
	spec: ^Compose_Spec,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (
	res: edit.Commit_Result,
	err: edit.Error,
) {
	if spec == nil {
		return {}, edit.refuse(.Bad_Handle, "binary.commit requires a spec")
	}
	// Cross-spec upgrade to a strict spec, cross-family edit, or `.Held` streaming doc cannot verbatim-copy base bytes.
	target_fmt := opts.target if opts.target != nil else spec.target
	can_src := ov != nil && ov.base != nil && .Same_Family in spec.flags && .Held not_in ov.base.flags
	same_format := can_src && (target_fmt == ov.base.format || .Strict not_in spec.flags)
	fast, target, fast_res, gerr := edit.commit_guard(ov, spec.target, opts, same_format, spec.validate, spec.data, allocator)
	if gerr != nil {
		return {}, gerr
	}
	if fast {
		return fast_res, nil
	}

	doc := ov.base
	can_read_src := .Same_Family in spec.flags && .Held not_in doc.flags
	cx := Compose_Cx{
		ov           = ov,
		doc          = doc,
		src          = doc.src,
		spec         = spec,
		opts         = opts,
		can_read_src = can_read_src,
		verbatim_ok  = can_read_src && (.Strict not_in spec.flags || doc.format == target),
		allocator    = allocator,
	}
	// Fast leaf-only splice path: replacing scalar leaves inside compatible containers never changes item counts
	// or map key order (when unsorted), so we splice only the edited leaf spans without walking untouched items.
	if !ov.has_structural && cx.verbatim_ok && .Sorted_Maps not_in spec.flags && spec.head_len != nil {
		used, saw_raw, leaf_res, lerr := try_leaf_splice(&cx, allocator)
		if lerr != nil {
			return {}, lerr
		}
		if used {
			if spec.validate != nil && (saw_raw || opts.budget != {}) {
				if verr := spec.validate(spec.data, leaf_res.bytes, allocator); verr != nil {
					edit.destroy_commit_result(&leaf_res)
					return {}, edit.convert_tape_error(verr)
				}
			}
			return leaf_res, nil
		}
	}
	if ov.unlinked_parents {
		edit.ensure_linked(ov) or_return
	}

	out := make([dynamic]u8, 0, len(doc.src), allocator) or_return
	defer delete(out)
	recs := make([dynamic]edit.Splice_Record, 0, 8, allocator) or_return
	defer delete(recs)

	emit_iterative(&cx, &out, &recs) or_return

	need_validate := !cx.verbatim_ok || cx.saw_raw || cx.may_add_dups || cx.may_add_depth || opts.budget != {}
	if spec.validate != nil && need_validate {
		if verr := spec.validate(spec.data, out[:], allocator); verr != nil {
			return {}, edit.convert_tape_error(verr)
		}
	}
	return edit.Commit_Result{
		bytes     = docbuf.take_slice(&out),
		dropped   = cx.dropped,
		splices   = docbuf.take_slice(&recs),
		allocator = allocator,
	}, nil
}

@(private = "file")
Compose_Cx :: struct {
	ov:            ^edit.Overlay,
	doc:           ^tape.Document,
	src:           []u8,
	spec:          ^Compose_Spec,
	opts:          edit.Options,
	can_read_src:  bool,
	verbatim_ok:   bool,
	saw_raw:       bool,
	may_add_dups:  bool,
	may_add_depth: bool,
	dropped:       tape.Facts,
	allocator:     runtime.Allocator,
}

@(private = "file")
Leaf_Span :: struct {
	tags_lo, item_hi: u64,
	rep_lo, rep_hi:   int,
	base_node:        tape.Node_Index,
}

// Fast leaf-only splice path: collects replaced scalar leaves, verifies non-strict ancestor heads will not shrink,
// spells only the edited leaves, and applies them in one pass via `edit.apply_splices`.
@(private = "file", require_results)
try_leaf_splice :: proc(cx: ^Compose_Cx, allocator: runtime.Allocator) -> (used, saw_raw: bool, res: edit.Commit_Result, err: edit.Error) {
	ov, doc, spec := cx.ov, cx.doc, cx.spec
	strict := .Strict in spec.flags
	if !strict && ov.unlinked_parents {
		return false, false, {}, nil
	}
	spans := make([dynamic]Leaf_Span, 0, 16, allocator) or_return
	defer delete(spans)
	rep_buf := make([dynamic]u8, 0, 128, allocator) or_return
	defer delete(rep_buf)
	tmp_head: [dynamic]u8
	if !strict {
		tmp_head = make([dynamic]u8, 0, 16, allocator) or_return
	}
	defer delete(tmp_head)

	dropped: tape.Facts
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in edit.dynamic_iter_next(&it) {
		if !n.has_edits {
			continue
		}
		if len(n.facts) > 0 || n.base_ref != tape.NO_NODE || n.state == .Container_Delta {
			return false, false, {}, nil
		}
		if n.state == .Ancestor {
			if n.base == tape.NO_NODE {
				return false, false, {}, nil
			}
			bnode := doc.nodes[n.base]
			if bnode.kind < .Array {
				return false, false, {}, nil
			}
			if !strict {
				_, base_item_lo, _ := item_span(doc, n.base)
				was_indef := spec.is_indefinite != nil && spec.is_indefinite(cx.src, base_item_lo)
				if was_indef {
					if spec.put_indefinite == nil {
						return false, false, {}, nil
					}
				} else {
					cnt := u64(max(0, tape.child_count(doc, n.base, bnode)))
					clear(&tmp_head)
					spec.put_head(spec.data, bnode.kind == .Object, cnt, &tmp_head) or_return
					if u64(len(tmp_head)) != spec.head_len(cx.src, base_item_lo) {
						return false, false, {}, nil
					}
				}
			}
			continue
		}
		if n.base == tape.NO_NODE {
			continue
		}
		if n.base == tape.ROOT {
			return false, false, {}, nil
		}
		bnode := doc.nodes[n.base]
		if bnode.kind >= .Array || bnode.role != .Value {
			return false, false, {}, nil
		}
		if n.val.kind == .Array || n.val.kind == .Object || n.val.kind == .Base_Ref {
			return false, false, {}, nil
		}
		if n.val.kind == .Raw {
			saw_raw = true
		}
		tags_lo, _, item_hi := item_span(doc, n.base)
		rep_lo := len(rep_buf)
		spec.spell_value(spec.data, ov, n.handle, tape.NO_NODE, cx.verbatim_ok, &dropped, &rep_buf) or_return
		rep_hi := len(rep_buf)
		append(&spans, Leaf_Span{
			tags_lo   = tags_lo,
			item_hi   = item_hi,
			rep_lo    = rep_lo,
			rep_hi    = rep_hi,
			base_node = n.base,
		}) or_return
	}

	inline_splices: [32]edit.Splice = ---
	heap_splices: []edit.Splice
	defer if heap_splices != nil {
		delete(heap_splices, allocator)
	}
	splices: []edit.Splice
	if len(spans) <= len(inline_splices) {
		splices = inline_splices[:len(spans)]
	} else {
		heap_splices = edit.alloc_exact_uninit(edit.Splice, len(spans), allocator) or_return
		splices = heap_splices
	}
	for sp, i in spans {
		splices[i] = edit.Splice{
			lo        = sp.tags_lo,
			hi        = sp.item_hi,
			text      = rep_buf[sp.rep_lo:sp.rep_hi],
			seq       = i,
			base_node = sp.base_node,
			flags     = {.Subtree_Only},
		}
	}

	out_bytes, recs, rew := edit.apply_splices(cx.src, splices, allocator) or_return
	if rew != nil {
		delete(rew, allocator)
	}
	return true, saw_raw, edit.Commit_Result{
		bytes     = out_bytes,
		dropped   = dropped,
		splices   = recs,
		allocator = allocator,
	}, nil
}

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
	deleted_flags := make([]bool, bc, cx.allocator) or_return
	defer delete(deleted_flags, cx.allocator)
	if is_obj {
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
		f.flags += {.Sorting}
		sbuf := make([dynamic]u8, 0, 128, cx.allocator) or_return
		sent, seerr := make([dynamic]Sorted_Pair, 0, count, cx.allocator)
		if seerr != nil {
			delete(sbuf)
			return seerr
		}
		f.sort_buf = sbuf
		f.sort_entries = sent
	}
	f.prev_sort_frame = sort_frame^
	// Note: appending to `stack` may reallocate it, invalidating any existing `^Compose_Frame` pointers;
	// callers must return to the main loop to re-fetch the active frame and buffer.
	if _, perr := append(stack, f); perr != nil {
		delete(f.sort_buf)
		delete(f.sort_entries)
		return perr
	}
	if sorting {
		sort_frame^ = len(stack^) - 1
	}
	return nil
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
		if cx.verbatim_ok {
			tags_lo, _, item_hi := item_span(cx.doc, base_node)
			append(dst, ..cx.src[tags_lo:item_hi]) or_return
			return nil
		}
		return cx.spec.spell_value(cx.spec.data, cx.ov, edit.NO_HANDLE, base_node, cx.verbatim_ok, &cx.dropped, dst)
	}
	n, ok := edit.get_node(cx.ov, h)
	if !ok {
		return edit.refuse(.Bad_Handle, "invalid overlay handle")
	}
	if !n.has_edits && n.base != tape.NO_NODE && n.base_ref == tape.NO_NODE {
		if cx.verbatim_ok {
			tags_lo, _, item_hi := item_span(cx.doc, n.base)
			append(dst, ..cx.src[tags_lo:item_hi]) or_return
			return nil
		}
		return cx.spec.spell_value(cx.spec.data, cx.ov, h, n.base, cx.verbatim_ok, &cx.dropped, dst)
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
	// Any structural edit, tag edit on container, sorting, head size change, or cross-spec upgrade forces `full_rewalk`.
	if n.state == .Container_Delta || n.base_ref != tape.NO_NODE || sorting || len(n.facts) > 0 || head_changed || !cx.verbatim_ok {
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
	_, err := append(recs, edit.Splice_Record{
		src_lo = src_lo, src_hi = src_hi, dst_lo = dst_lo,
		dst_hi = dst_lo if full_rewalk else u64(len(dst)),
		base_node = base, full_rewalk = full_rewalk, subtree_only = !full_rewalk,
	})
	return err
}

// Iterative binary serializer over `cx.ov`: copies untouched compatible subtrees verbatim and delegates
// edited/upgraded subtrees to `cx.spec` callbacks without native recursion.
@(private = "file")
emit_iterative :: proc(cx: ^Compose_Cx, out: ^[dynamic]u8, recs: ^[dynamic]edit.Splice_Record) -> edit.Error {
	stack := make([dynamic]Compose_Frame, 0, 32, cx.allocator) or_return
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
			append(&fr.sort_entries, Sorted_Pair{lo = fr.cur_lo, mid = fr.cur_mid, hi = len(fr.sort_buf)}) or_return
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
	slice.sort_by_with_data(entries, proc(a, b: Sorted_Pair, user_data: rawptr) -> bool {
		keys := (^Keys)(user_data)
		ka, kb := keys.buf[a.lo:a.mid], keys.buf[b.lo:b.mid]
		if keys.length_first && len(ka) != len(kb) {
			return len(ka) < len(kb)
		}
		return string(ka) < string(kb)
	}, &keys)
}
