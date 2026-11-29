package edit

import "base:runtime"
import "stury:lib/core/tape"

// Binary-family composer (CBOR, MessagePack, and compatible binary wire formats).
//
// Preserves untouched sub-item byte spans verbatim when target compatibility allows it, delegates modified
// or upgraded subtrees to format callbacks, supports container/leaf tags, sorts modified maps when
// `.Sorted_Maps` is set, validates reorder permutations, handles `.Base_Ref` containers, and uses an
// explicit heap stack (zero native recursion).

Binary_Flag :: enum u8 {
	Same_Family,      // `ov.base.format` belongs to the target binary format family
	Strict,           // shortest heads, definite containers
	Sorted_Maps,      // sort modified maps by encoded key
	Length_First,     // shorter encoded key first, then lexicographic
	No_Prefix_Tags,   // tags alter leaf encoding (fact-edited leaves delegate to `spell_value`)
	Spell_Containers, // replaced `.Array`/`.Object` delegate to `spell_value`
}

Binary_Flags :: bit_set[Binary_Flag; u8]

Binary_Spec :: struct {
	target:         ^tape.Format,
	flags:          Binary_Flags,
	// Optional: returns original container head byte length at `src[at]` for head-shrink detection.
	// When nil, `head_changed` is conservatively treated as true.
	head_len:       proc "contextless" (src: []u8, at: u64) -> u64,
	// Optional: reports whether the container at `src[at]` uses indefinite-length framing (nil if unsupported).
	is_indefinite:  proc "contextless" (src: []u8, at: u64) -> bool,
	// Optional: writes an indefinite-length container open marker (required when `is_indefinite != nil`).
	put_indefinite: proc(data: rawptr, is_obj: bool, out: ^[dynamic]u8) -> Error,
	// Optional: writes an indefinite-length container close/break marker (required when `is_indefinite != nil`).
	put_break:      proc(data: rawptr, out: ^[dynamic]u8) -> Error,
	// Encodes a definite container head `(is_obj, count)` into `out`.
	put_head:       proc(data: rawptr, is_obj: bool, count: u64, out: ^[dynamic]u8) -> Error,
	// Encodes a UTF-8 map key string into `out`.
	put_key:        proc(data: rawptr, key: string, node: tape.Node_Index, out: ^[dynamic]u8) -> Error,
	// Optional: encodes an untouched non-verbatim base map key (preserving non-string keys).
	put_base_key:   proc(data: rawptr, doc: ^tape.Document, base_key: tape.Node_Index, dropped: ^tape.Facts, out: ^[dynamic]u8) -> Error,
	// Optional: validates and emits tags on a node, recording any dropped non-tag facts.
	emit_tags:      proc(data: rawptr, doc: ^tape.Document, n: ^Edit_Node, base_c: tape.Node_Index, tags_lo, item_lo: u64, dropped: ^tape.Facts, out: ^[dynamic]u8) -> Error,
	// Encodes an `Edit_Node` `h` (or untouched `base_node` when `h == NO_HANDLE`) into `out`.
	spell_value:    proc(data: rawptr, ov: ^Overlay, h: Handle, base_node: tape.Node_Index, dropped: ^tape.Facts, out: ^[dynamic]u8) -> Error,
	// Validates final binary output.
	validate:       proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error,
	data:           rawptr,
}

@(require_results)
binary_item_span :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (tags_lo, item_lo, item_hi: u64) {
	item_lo, item_hi, _ = node_byte_span(doc, at)
	tags_lo = item_lo
	for f in tape.facts_of(doc, at) {
		if f.kind == .Tag && f.lo < tags_lo {
			tags_lo = f.lo
		}
	}
	return tags_lo, item_lo, item_hi
}

@(require_results)
commit_binary :: proc(
	ov: ^Overlay,
	spec: ^Binary_Spec,
	opts := Options{},
	allocator := context.allocator,
) -> (
	res: Commit_Result,
	err: Error,
) {
	if spec == nil {
		return {}, refuse(.Bad_Handle, "commit_binary requires a spec")
	}
	// Cross-spec upgrade to a strict spec, cross-family edit, or `.Held` streaming doc cannot verbatim-copy base bytes.
	target_fmt := opts.target if opts.target != nil else spec.target
	can_src := ov != nil && ov.base != nil && .Same_Family in spec.flags && .Held not_in ov.base.flags
	same_format := can_src && (target_fmt == ov.base.format || .Strict not_in spec.flags)
	fast, target, fast_res, gerr := commit_guard(ov, spec.target, opts, same_format, spec.validate, spec.data, allocator)
	if gerr != nil {
		return {}, gerr
	}
	if fast {
		return fast_res, nil
	}
	if ov.unlinked_parents {
		ensure_linked(ov) or_return
	}

	doc := ov.base
	can_read_src := .Same_Family in spec.flags && .Held not_in doc.flags
	cx := Binary_Cx{
		ov           = ov,
		doc          = doc,
		src          = doc.src,
		spec         = spec,
		opts         = opts,
		can_read_src = can_read_src,
		verbatim_ok  = can_read_src && (.Strict not_in spec.flags || doc.format == target),
		allocator    = allocator,
	}
	out := make([dynamic]u8, 0, len(doc.src), allocator) or_return
	defer delete(out)
	recs := make([dynamic]Splice_Record, 0, 8, allocator) or_return
	defer delete(recs)

	emit_binary_iterative(&cx, &out, &recs) or_return

	if spec.validate != nil {
		if verr := spec.validate(spec.data, out[:], allocator); verr != nil {
			return {}, convert_tape_error(verr)
		}
	}
	return Commit_Result{
		bytes     = take_slice(&out),
		dropped   = cx.dropped,
		splices   = take_slice(&recs),
		allocator = allocator,
	}, nil
}

@(private = "file")
Binary_Cx :: struct {
	ov:           ^Overlay,
	doc:          ^tape.Document,
	src:          []u8,
	spec:         ^Binary_Spec,
	opts:         Options,
	can_read_src: bool,
	verbatim_ok:  bool,
	dropped:      tape.Facts,
	allocator:    runtime.Allocator,
}

// Slice bounds into `Binary_Frame.sort_buf`: `buf[lo:mid]` is the encoded key, `buf[lo:hi]` is key + value.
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
Binary_Frame :: struct {
	rep_members:     []Object_Entry,
	rep_elems:       []Handle,
	eff_members:     []Effective_Member,
	eff_elems:       []Effective_Element,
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
frame_len :: #force_inline proc "contextless" (fr: ^Binary_Frame) -> int {
	switch fr.source {
	case .Rep_Obj: return len(fr.rep_members)
	case .Rep_Arr: return len(fr.rep_elems)
	case .Eff_Obj: return len(fr.eff_members)
	case .Eff_Arr: return len(fr.eff_elems)
	}
	return 0
}

@(private = "file")
destroy_binary_frame :: proc(fr: ^Binary_Frame, allocator: runtime.Allocator) {
	switch fr.source {
	case .Eff_Obj:
		destroy_effective_members(fr.eff_members, fr.owned_keys, allocator)
	case .Eff_Arr:
		delete(fr.eff_elems, allocator)
	case .Rep_Obj, .Rep_Arr:
	}
	delete(fr.sort_buf)
	delete(fr.sort_entries)
}

@(private = "file")
emit_binary_tags :: proc(cx: ^Binary_Cx, n: ^Edit_Node, base_c: tape.Node_Index, tags_lo, item_lo: u64, out: ^[dynamic]u8) -> Error {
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
validate_binary_order :: proc(cx: ^Binary_Cx, d: ^Container_Delta, base_c: tape.Node_Index, bnode: tape.Node, is_obj: bool) -> Error {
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
			tk: Tmp_Text
			if kn != tape.NO_NODE {
				tk = decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
			} else if c.keys_n != 0 {
				tk = decode_token_text_tmp(cx.doc, tape.cell_key(tape.Reader{doc = cx.doc}, c), cx.allocator) or_return
			}
			for dk in d.deleted_keys {
				if dk == tk.text {
					deleted_flags[bi] = true
					break
				}
			}
			free_tmp_text(tk, cx.allocator)
			bi += 1
		}
		return validate_order(d.order[:], deleted_flags[:bi], len(d.inserted_members), cx.allocator)
	}
	for di in d.deleted_indices {
		if u64(di) < u64(bc) {
			deleted_flags[di] = true
		}
	}
	return validate_order(d.order[:], deleted_flags, len(d.inserted_elems), cx.allocator)
}

@(private = "file")
push_binary_frame :: proc(
	cx: ^Binary_Cx,
	stack: ^[dynamic]Binary_Frame,
	sort_frame: ^int,
	fr: Binary_Frame,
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
	// Note: appending to `stack` may reallocate it, invalidating any existing `^Binary_Frame` pointers;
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
emit_binary_node :: proc(
	cx: ^Binary_Cx,
	dst: ^[dynamic]u8,
	in_sorted: bool,
	recs: ^[dynamic]Splice_Record,
	stack: ^[dynamic]Binary_Frame,
	sort_frame: ^int,
	h: Handle,
	base_node: tape.Node_Index,
) -> Error {
	// Untouched base subtree -> verbatim byte copy ONLY when target format is compatible and source is contiguous.
	if h == NO_HANDLE {
		if cx.verbatim_ok {
			tags_lo, _, item_hi := binary_item_span(cx.doc, base_node)
			append(dst, ..cx.src[tags_lo:item_hi]) or_return
			return nil
		}
		return cx.spec.spell_value(cx.spec.data, cx.ov, NO_HANDLE, base_node, &cx.dropped, dst)
	}
	n, ok := get_node(cx.ov, h)
	if !ok {
		return refuse(.Bad_Handle, "invalid overlay handle")
	}
	if !n.has_edits && n.base != tape.NO_NODE && n.base_ref == tape.NO_NODE {
		if cx.verbatim_ok {
			tags_lo, _, item_hi := binary_item_span(cx.doc, n.base)
			append(dst, ..cx.src[tags_lo:item_hi]) or_return
			return nil
		}
		return cx.spec.spell_value(cx.spec.data, cx.ov, h, n.base, &cx.dropped, dst)
	}

	rec_tags_lo, rec_item_lo, rec_item_hi: u64 = tape.NO_BYTE, tape.NO_BYTE, tape.NO_BYTE
	if n.base != tape.NO_NODE {
		rec_tags_lo, rec_item_lo, rec_item_hi = binary_item_span(cx.doc, n.base)
	}
	dst_start := u64(len(dst))

	// Replaced or newly built node:
	if n.state == .Replaced || (n.base == tape.NO_NODE && n.base_ref == tape.NO_NODE) {
		if .Spell_Containers not_in cx.spec.flags && (n.val.kind == .Array || n.val.kind == .Object) {
			emit_binary_tags(cx, n, tape.NO_NODE, rec_tags_lo, rec_item_lo, dst) or_return
			is_obj := n.val.kind == .Object
			count := len(n.members) if is_obj else len(n.elems)
			cx.spec.put_head(cx.spec.data, is_obj, u64(count), dst) or_return
			fr := Binary_Frame{
				rep_members = n.members[:] if is_obj else nil,
				rep_elems   = n.elems[:] if !is_obj else nil,
				base_c      = tape.NO_NODE,
				source      = .Rep_Obj if is_obj else .Rep_Arr,
				flags       = {.Is_Obj} if is_obj else {},
			}
			push_binary_frame(cx, stack, sort_frame, fr, count) or_return
			if n.base != tape.NO_NODE && !in_sorted {
				// `dst_hi = dst_start` is a placeholder: `full_rewalk = true` causes `splice_document` to rebuild.
				append(recs, Splice_Record{
					src_lo      = rec_tags_lo,
					src_hi      = rec_item_hi,
					dst_lo      = dst_start,
					dst_hi      = dst_start,
					base_node   = n.base,
					full_rewalk = true,
				}) or_return
			}
			return nil
		}
		cx.spec.spell_value(cx.spec.data, cx.ov, h, tape.NO_NODE, &cx.dropped, dst) or_return
		if n.base != tape.NO_NODE && !in_sorted {
			append(recs, Splice_Record{
				src_lo       = rec_tags_lo,
				src_hi       = rec_item_hi,
				dst_lo       = dst_start,
				dst_hi       = u64(len(dst)),
				base_node    = n.base,
				subtree_only = true,
			}) or_return
		}
		return nil
	}

	// Base node in `.Ancestor` or `.Container_Delta` (including `.Base_Ref` containers with structural edits):
	base_c := node_base_container(n)
	if base_c == tape.NO_NODE {
		return refuse(.Bad_Handle, "missing base container for overlay edit")
	}
	base_tags_lo, base_item_lo, base_item_hi := binary_item_span(cx.doc, base_c)
	bnode := cx.doc.nodes[base_c]
	if bnode.kind < .Array {
		if !cx.verbatim_ok || .No_Prefix_Tags in cx.spec.flags {
			cx.spec.spell_value(cx.spec.data, cx.ov, h, base_c, &cx.dropped, dst) or_return
		} else {
			emit_binary_tags(cx, n, base_c, base_tags_lo, base_item_lo, dst) or_return
			append(dst, ..cx.src[base_item_lo:base_item_hi]) or_return
		}
		if n.base != tape.NO_NODE && !in_sorted {
			append(recs, Splice_Record{
				src_lo       = rec_tags_lo,
				src_hi       = rec_item_hi,
				dst_lo       = dst_start,
				dst_hi       = u64(len(dst)),
				base_node    = n.base,
				subtree_only = true,
			}) or_return
		}
		return nil
	}

	// Base container with structural, tag, or descendant edits:
	emit_binary_tags(cx, n, base_c, base_tags_lo, base_item_lo, dst) or_return
	is_obj := bnode.kind == .Object
	was_indef := cx.can_read_src && cx.spec.is_indefinite != nil && n.base != tape.NO_NODE && n.base_ref == tape.NO_NODE && cx.spec.is_indefinite(cx.src, base_item_lo)
	use_indef := was_indef && .Strict not_in cx.spec.flags && cx.spec.put_indefinite != nil

	if d := n.delta; n.state == .Container_Delta && d != nil && len(d.order) > 0 {
		validate_binary_order(cx, d, base_c, bnode, is_obj) or_return
	}

	fr := Binary_Frame{
		base_c = base_c,
		source = .Eff_Obj if is_obj else .Eff_Arr,
		flags  = ({.Is_Obj} if is_obj else {}) + ({.Indefinite} if use_indef else {}),
	}
	ok_push := false
	defer if !ok_push {
		destroy_binary_frame(&fr, cx.allocator)
	}
	count := 0
	if is_obj {
		fr.eff_members, fr.owned_keys = effective_members(cx.ov, h, cx.allocator) or_return
		count = len(fr.eff_members)
	} else {
		fr.eff_elems = effective_elements(cx.ov, h, cx.allocator) or_return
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
	if n.base != tape.NO_NODE && !in_sorted && (n.state == .Container_Delta || n.base_ref != tape.NO_NODE || sorting || len(n.facts) > 0 || head_changed || !cx.verbatim_ok) {
		append(recs, Splice_Record{
			src_lo      = rec_tags_lo,
			src_hi      = rec_item_hi,
			dst_lo      = dst_start,
			dst_hi      = dst_start,
			base_node   = n.base,
			full_rewalk = true,
		}) or_return
	}

	push_binary_frame(cx, stack, sort_frame, fr, count) or_return
	ok_push = true
	return nil
}

// Iterative binary serializer over `cx.ov`: copies untouched compatible subtrees verbatim and delegates
// edited/upgraded subtrees to `cx.spec` callbacks without native recursion.
@(private = "file")
emit_binary_iterative :: proc(cx: ^Binary_Cx, out: ^[dynamic]u8, recs: ^[dynamic]Splice_Record) -> Error {
	stack := make([dynamic]Binary_Frame, 0, 32, cx.allocator) or_return
	defer {
		for &fr in stack {
			destroy_binary_frame(&fr, cx.allocator)
		}
		delete(stack)
	}

	sort_frame := -1
	emit_binary_node(cx, out, false, recs, &stack, &sort_frame, cx.ov.root, tape.ROOT) or_return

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
			destroy_binary_frame(fr, cx.allocator)
			pop(&stack)
			sort_frame = prev_sf
			continue
		}

		item_idx := fr.idx
		fr.idx += 1
		if .Sorting in fr.flags {
			fr.cur_lo = len(fr.sort_buf)
		}

		child_h := NO_HANDLE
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
				ktlo, _, khi := binary_item_span(cx.doc, m.base_key)
				append(target_buf, ..cx.src[ktlo:khi]) or_return
			} else {
				cx.spec.put_base_key(cx.spec.data, cx.doc, m.base_key, &cx.dropped, target_buf) or_return
			}
			child_h, child_base = m.handle, m.base_val
		case .Eff_Arr:
			e := fr.eff_elems[item_idx]
			child_h, child_base = e.handle, e.base
		}

		if .Sorting in fr.flags {
			fr.cur_mid = len(fr.sort_buf)
			fr.flags += {.In_Val}
		}
		emit_binary_node(cx, target_buf, in_sorted, recs, &stack, &sort_frame, child_h, child_base) or_return
	}
	return nil
}

// In-place O(N log N) heapsort over encoded map `(key, value)` byte ranges.
@(private = "file")
sort_encoded_pairs :: proc "contextless" (entries: []Sorted_Pair, buf: []u8, length_first: bool) {
	less :: proc "contextless" (a, b: Sorted_Pair, buf: []u8, length_first: bool) -> bool {
		ka := buf[a.lo:a.mid]
		kb := buf[b.lo:b.mid]
		if length_first && len(ka) != len(kb) {
			return len(ka) < len(kb)
		}
		m := min(len(ka), len(kb))
		for i in 0 ..< m {
			if ka[i] != kb[i] {
				return ka[i] < kb[i]
			}
		}
		return len(ka) < len(kb)
	}
	sift_down :: proc "contextless" (entries: []Sorted_Pair, start, end: int, buf: []u8, length_first: bool) {
		root := start
		for {
			child := root * 2 + 1
			if child >= end {
				break
			}
			if child + 1 < end && less(entries[child], entries[child + 1], buf, length_first) {
				child += 1
			}
			if !less(entries[root], entries[child], buf, length_first) {
				break
			}
			entries[root], entries[child] = entries[child], entries[root]
			root = child
		}
	}
	n := len(entries)
	if n < 2 {
		return
	}
	for start := n / 2 - 1; start >= 0; start -= 1 {
		sift_down(entries, start, n, buf, length_first)
	}
	for end := n - 1; end > 0; end -= 1 {
		entries[0], entries[end] = entries[end], entries[0]
		sift_down(entries, 0, end, buf, length_first)
	}
}
