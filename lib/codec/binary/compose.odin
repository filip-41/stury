package binary

import "base:runtime"
import "core:container/handle_map"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Binary-family composer (CBOR, MessagePack, and compatible binary wire formats).
//
// Preserves untouched sub-item byte spans verbatim when target compatibility allows it, delegates modified
// or upgraded subtrees to format callbacks, supports container/leaf tags, sorts modified maps when
// `.Sorted_Maps` is set, validates reorder permutations, handles `.Base_Ref` containers, and uses an
// explicit heap stack (zero native recursion; iterative container emission lives in `compose_emit.odin`).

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

@(private)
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

	out_cap := max(len(doc.src), 16)
	out := make([dynamic]u8, 0, out_cap, allocator) or_return
	if cap(out) < out_cap {
		return {}, .Out_Of_Memory
	}
	defer delete(out)
	recs := make([dynamic]edit.Splice_Record, 0, 8, allocator) or_return
	if cap(recs) < 8 {
		return {}, .Out_Of_Memory
	}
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
	inline_spans: [32]Leaf_Span = ---
	heap_spans: [dynamic]Leaf_Span
	defer delete(heap_spans)
	n_inline := 0
	spilled := false

	rep_buf := make([dynamic]u8, 0, 256, allocator) or_return
	if cap(rep_buf) < 256 {
		return false, false, {}, .Out_Of_Memory
	}
	defer delete(rep_buf)
	tmp_head: [dynamic]u8
	if !strict {
		tmp_head = make([dynamic]u8, 0, 16, allocator) or_return
		if cap(tmp_head) < 16 {
			return false, false, {}, .Out_Of_Memory
		}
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
		span := Leaf_Span{
			tags_lo   = tags_lo,
			item_hi   = item_hi,
			rep_lo    = rep_lo,
			rep_hi    = rep_hi,
			base_node = n.base,
		}
		if !spilled {
			if n_inline < len(inline_spans) {
				inline_spans[n_inline] = span
				n_inline += 1
				continue
			}
			heap_spans = make([dynamic]Leaf_Span, 0, len(inline_spans) * 2, allocator) or_return
			if cap(heap_spans) < len(inline_spans) * 2 {
				return false, false, {}, .Out_Of_Memory
			}
			append(&heap_spans, ..inline_spans[:]) or_return
			spilled = true
		}
		if n_app, aerr := append(&heap_spans, span); aerr != nil || n_app == 0 {
			return false, false, {}, aerr if aerr != nil else .Out_Of_Memory
		}
	}

	spans := heap_spans[:] if spilled else inline_spans[:n_inline]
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
