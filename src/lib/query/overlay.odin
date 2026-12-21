package query

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Overlay values (`Kind.Overlay`): block lifecycle, COW cloning, handle resolution, and CSS/doc provenance helpers.

@(private)
Overlay_Group_Key :: struct {
	parent: tape.Node_Index,
	key:    string,
}

@(private)
Overlay_Block :: struct {
	using block: Block,
	ov:          ^edit.Overlay,
	doc_block:   ^Doc_Block,
	synthetic:   bool, // true when wrapping a constructed (non-document) value
	group_cache:  map[Overlay_Group_Key][]tape.Node_Index,
	decoded_refs: map[tape.Node_Index]string,
}

@(private = "file", require_results)
alloc_overlay_block :: proc(h: ^Heap, ov: ^edit.Overlay, db: ^Doc_Block) -> (ob: ^Overlay_Block, status: Status) {
	ob_raw := alloc_block(h, size_of(Overlay_Block)) or_return
	db.rc += 1
	ob = (^Overlay_Block)(ob_raw)
	ob.ov, ob.doc_block, ob.synthetic = ov, db, false
	ob.group_cache = {}
	ob.decoded_refs = {}
	return ob, .Ok
}

@(private)
overlay_group_nodes :: proc(h: ^Heap, ob: ^Overlay_Block, parent: tape.Node_Index, key: string) -> (nodes: []tape.Node_Index, status: Status) {
	gk := Overlay_Group_Key{parent = parent, key = key}
	if cached, found := ob.group_cache[gk]; found {
		return cached, .Ok
	}
	alloc := heap_allocator(h)
	if ob.group_cache.allocator.procedure == nil {
		ob.group_cache.allocator = alloc
	}
	c, p := tape.named(reader(ob.doc_block), parent, key)
	if p != .Found {
		note_presence(h, p)
		return nil, .Ok
	}
	dyn, dyn_err := make([dynamic]tape.Node_Index, 0, 4, alloc)
	if dyn_err != nil {
		return nil, fail_memory(h)
	}
	for {
		_, node, q := tape.next_child(reader(ob.doc_block), &c, .Group)
		if q != .Found {
			note_presence(h, q)
			break
		}
		if _, aerr := append(&dyn, node); aerr != nil {
			delete(dyn)
			return nil, fail_memory(h)
		}
	}
	if len(dyn) == 0 {
		delete(dyn)
		return nil, .Ok
	}
	key_copy, kerr := strings.clone(key, alloc)
	if kerr != nil {
		delete(dyn)
		return nil, fail_memory(h)
	}
	if _, merr := map_insert(&ob.group_cache, Overlay_Group_Key{parent = parent, key = key_copy}, dyn[:]); merr != nil {
		delete(key_copy, alloc)
		delete(dyn)
		return nil, fail_memory(h)
	}
	return dyn[:], .Ok
}

@(private = "file", require_results)
overlay_value :: proc(h: ^Heap, ov: ^edit.Overlay, db: ^Doc_Block) -> (res: Value, status: Status) {
	root_h, rerr := edit.ensure_root(ov)
	if rerr != nil {
		return NULL, overlay_fail_edit(h, rerr)
	}
	ob, s := alloc_overlay_block(h, ov, db)
	if s != .Ok {
		return NULL, s
	}
	res = Value{p = ob, n = root_h.idx, kind = .Overlay, held = true}
	if es := ensure_overlay_decoded_scalar(h, ob, root_h); es != .Ok {
		ob.ov = nil
		release(h, res)
		return NULL, es
	}
	return res, .Ok
}

@(private)
base_needs_decode :: #force_inline proc "contextless" (doc: ^tape.Document, base: tape.Node_Index) -> bool {
	if base == tape.NO_NODE || int(base) >= len(doc.nodes) {
		return false
	}
	bt := doc.nodes[base]
	return (bt.kind == .String || bt.kind == .Plain || bt.kind == .Bytes) && bt.spelling & tape.SPELLING_DECODE != 0
}

@(private)
ensure_overlay_decoded_scalar :: proc(h: ^Heap, ob: ^Overlay_Block, eh: edit.Handle) -> Status {
	if ob == nil || ob.ov == nil || ob.ov.base == nil || eh == edit.NO_HANDLE {
		return .Ok
	}
	ov := ob.ov
	n, ok := edit.get_node(ov, eh)
	if !ok {
		return .Ok
	}
	alloc := heap_allocator(h)
	if n.state == .Ancestor && n.val.kind == .None {
		if base_needs_decode(ov.base, n.base) {
			tk, derr := edit.decode_node_text_tmp(ov.base, n.base, alloc)
			if derr != nil {
				return overlay_fail_edit(h, derr)
			}
			defer edit.free_tmp_text(tk, alloc)
			if cerr := edit.cache_ancestor_text(ov, eh, tk.text); cerr != nil {
				return overlay_fail_edit(h, cerr)
			}
		}
	} else if n.state == .Replaced && n.val.kind == .Base_Ref && n.val.base_ref != tape.NO_NODE && len(n.facts) > 0 && base_needs_decode(ov.base, n.val.base_ref) {
		ref_node := n.val.base_ref
		if n.base == ref_node {
			tk, derr := edit.decode_node_text_tmp(ov.base, ref_node, alloc)
			if derr != nil {
				return overlay_fail_edit(h, derr)
			}
			defer edit.free_tmp_text(tk, alloc)
			n.state = .Ancestor
			n.val = {}
			n.base_ref = tape.NO_NODE
			if cerr := edit.cache_ancestor_text(ov, eh, tk.text); cerr != nil {
				return overlay_fail_edit(h, cerr)
			}
		} else if _, cached := ob.decoded_refs[ref_node]; !cached {
			// Preserve `n.val == .Base_Ref` so format composers keep verbatim spelling (e.g. XML CDATA).
			ref_alloc := ov.allocator
			tk, derr := edit.decode_node_text_tmp(ov.base, ref_node, ref_alloc)
			if derr != nil {
				return overlay_fail_edit(h, derr)
			}
			defer edit.free_tmp_text(tk, ref_alloc)
			if ob.decoded_refs.allocator.procedure == nil {
				ob.decoded_refs.allocator = ref_alloc
			}
			cloned, cerr := strings.clone(tk.text, ref_alloc)
			if cerr != nil {
				return fail_memory(h)
			}
			if _, merr := map_insert(&ob.decoded_refs, ref_node, cloned); merr != nil {
				delete(cloned, ref_alloc)
				return fail_memory(h)
			}
		}
	}
	return .Ok
}

// Clones an `.Overlay` value (taking ownership of `v`) into a fresh heap-owned overlay while
// retaining `ob.doc_block` and preserving `v.n` (including non-root handles).
@(cold, require_results)
overlay_clone_value :: #force_no_inline proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	defer release(h, v)
	ob, eh, _, ok := resolve_overlay(v)
	if !ok {
		return NULL, raise_text(h, "invalid overlay handle for COW")
	}
	alloc := heap_allocator(h)
	handles := [1]edit.Handle{eh}
	cloned_ov, cerr := edit.clone_overlay(ob.ov, handles[:], alloc)
	if cerr != nil {
		return NULL, overlay_fail_edit(h, cerr)
	}
	ov_ptr, aerr := new(edit.Overlay, alloc)
	if aerr != nil {
		edit.destroy(&cloned_ov)
		return NULL, fail_memory(h)
	}
	ov_ptr^ = cloned_ov
	new_ob, s := alloc_overlay_block(h, ov_ptr, ob.doc_block)
	if s != .Ok {
		edit.destroy(ov_ptr)
		free(ov_ptr, alloc)
		return NULL, s
	}
	new_ob.synthetic = ob.synthetic
	return Value{p = new_ob, n = handles[0].idx, kind = .Overlay, held = true}, .Ok
}

@(private, require_results)
ensure_unique_overlay :: proc(h: ^Heap, v: Value, extra_refs := 0) -> (Value, Status) {
	if overlay_is_unique(v, extra_refs) {
		return v, .Ok
	}
	return overlay_clone_value(h, v)
}

@(private = "file", require_results)
finalize_overlay_doc :: proc(h: ^Heap, db: ^Doc_Block, ov_ptr: ^edit.Overlay, doc_owned: bool) -> (val: Value, status: Status) {
	v, vs := overlay_value(h, ov_ptr, db)
	if vs != .Ok {
		edit.destroy(ov_ptr)
		free(ov_ptr, heap_allocator(h))
		free_one(h, .Node, db)
		return NULL, vs
	}
	// The block `alloc_block` made holds the one reference its overlay block took over.
	db.rc -= 1
	db.owned = doc_owned
	return v, .Ok
}

@(require_results)
overlay_from_doc :: proc(h: ^Heap, doc: tape.Document, doc_owned: bool) -> (val: Value, ov: ^edit.Overlay, status: Status) {
	alloc := heap_allocator(h)
	db := (^Doc_Block)(alloc_block(h, size_of(Doc_Block)) or_return)
	// The block takes the document only once the overlay exists, so a failure leaves it to the caller.
	init_doc_block(h, db, doc, false)
	ov_ptr, aerr := new(edit.Overlay, alloc)
	if aerr != nil {
		free_one(h, .Node, db)
		return NULL, nil, fail_memory(h)
	}
	if ierr := edit.init(ov_ptr, &db.doc, alloc, &db.index); ierr != nil {
		free(ov_ptr, alloc)
		free_one(h, .Node, db)
		return NULL, nil, overlay_fail_edit(h, ierr)
	}
	val, status = finalize_overlay_doc(h, db, ov_ptr, doc_owned)
	return val, (ov_ptr if status == .Ok else nil), status
}

// Clones an existing `edit.Overlay` into a heap-owned `.Overlay` value backed by a borrowed `Doc_Block`
// copy of `ov.base^`. Returns `base_doc = &db.doc` so callers can match base-document provenance during
// `reconcile_overlay`.
@(require_results)
overlay_from_existing :: proc(h: ^Heap, ov: ^edit.Overlay) -> (val: Value, base_doc: ^tape.Document, status: Status) {
	if ov == nil || ov.base == nil {
		return NULL, nil, raise_text(h, "overlay has no document")
	}
	alloc := heap_allocator(h)
	db := (^Doc_Block)(alloc_block(h, size_of(Doc_Block)) or_return)
	init_doc_block(h, db, ov.base^, false)
	cloned, cerr := edit.clone_overlay(ov, nil, alloc)
	if cerr != nil {
		free_one(h, .Node, db)
		return NULL, nil, overlay_fail_edit(h, cerr)
	}
	cloned.base = &db.doc
	cloned.index = &db.index
	ov_ptr, aerr := new(edit.Overlay, alloc)
	if aerr != nil {
		edit.destroy(&cloned)
		free_one(h, .Node, db)
		return NULL, nil, fail_memory(h)
	}
	ov_ptr^ = cloned
	val, status = finalize_overlay_doc(h, db, ov_ptr, false)
	return val, (&db.doc if status == .Ok else nil), status
}

// Wraps a document-origin value `v` (taking ownership) in a fresh Overlay over `d.doc` pointing at `at`.
@(private, cold, require_results)
overlay_from_doc_origin :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, v: Value) -> (res: Value, status: Status) {
	defer release(h, v)
	alloc := heap_allocator(h)
	ov_ptr, aerr := new(edit.Overlay, alloc)
	if aerr != nil {
		return NULL, fail_memory(h)
	}
	if ierr := edit.init(ov_ptr, &d.doc, alloc, &d.index); ierr != nil {
		free(ov_ptr, alloc)
		return NULL, overlay_fail_edit(h, ierr)
	}
	eh, herr := edit.handle_for_base(ov_ptr, at)
	if herr != nil {
		edit.destroy(ov_ptr)
		free(ov_ptr, alloc)
		return NULL, overlay_fail_edit(h, herr)
	}
	ob, s := alloc_overlay_block(h, ov_ptr, d)
	if s != .Ok {
		edit.destroy(ov_ptr)
		free(ov_ptr, alloc)
		return NULL, s
	}
	res = Value{p = ob, n = eh.idx, kind = .Overlay, held = true}
	if es := ensure_overlay_decoded_scalar(h, ob, eh); es != .Ok {
		release(h, res)
		return NULL, es
	}
	return res, .Ok
}

@(private = "file", rodata)
SYNTH_NULL_BYTES := [4]u8{'n', 'u', 'l', 'l'}

// Wraps a non-overlay value (taking ownership) in a fresh Overlay so fact writes work on both
// document-origin values (preserving base document provenance and facts) and constructed values.
@(require_results)
overlay_wrap_value :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if v.kind == .Overlay {
		return v, .Ok
	}
	if d, at, from_doc := value_doc_origin(v, true); from_doc && d != nil {
		return overlay_from_doc_origin(h, d, at, v)
	}
	alloc := heap_allocator(h)
	nodes, nerr := make([]tape.Node, 1, alloc)
	if nerr != nil {
		release(h, v)
		return NULL, fail_memory(h)
	}
	nodes[0] = tape.Node{kind = .Null, role = .Value, lo = 0, n = 4}
	doc := tape.Document {
		src        = SYNTH_NULL_BYTES[:],
		nodes      = nodes,
		flags      = {},
		root_close = 4,
		allocator  = alloc,
	}
	ov_val, ov, st := overlay_from_doc(h, doc, doc_owned = true)
	if st != .Ok {
		tape.destroy_document(&doc)
		release(h, v)
		return NULL, st
	}
	ob := (^Overlay_Block)(ov_val.p)
	ob.synthetic = true
	if ob.doc_block != nil {
		ob.doc_block.flags |= BLOCK_SYNTHETIC
	}
	if rerr := reconcile_overlay(h, ov, v); rerr != nil {
		release(h, ov_val)
		release(h, v)
		return NULL, overlay_fail_edit(h, rerr)
	}
	release(h, v)
	return ov_val, .Ok
}

// Whether `v` is a constructed (non-document-view) value or a synthetic overlay. Document nodes,
// doc-origin strings/bytes, and document-backed overlays are views rather than synthetic values.
@(require_results)
value_is_synthetic :: proc "contextless" (v: Value) -> bool {
	#partial switch v.kind {
	case .Node:
		return false
	case .Overlay:
		ob := (^Overlay_Block)(v.p)
		return ob == nil || ob.synthetic
	case .String, .Bytes:
		if v.held {
			sb := (^Str_Block)(block_of(v))
			if sb != nil && sb.flags & BLOCK_HAS_ORIGIN != 0 {
				return false
			}
		}
		return true
	}
	return true
}

// Constructs an owned string value tagged with a `tape.Date_Kind` (`.Tag = tape.DATE_NAMES[dk]`),
// preserving native temporal identity across query operators and into columnar/typed writers.
@(require_results)
date_tagged_value :: proc(h: ^Heap, s: string, dk: tape.Date_Kind) -> (res: Value, status: Status) {
	sv := text_value(h, s) or_return
	if dk == .None {
		return sv, .Ok
	}
	ov_v := overlay_wrap_value(h, sv) or_return
	return fact_write(h, ov_v, .Tag, "", false, text_borrowed(tape.DATE_NAMES[dk]))
}

@(private)
status_to_edit_err :: proc(h: ^Heap) -> edit.Error {
	if h.err.kind == .Memory {
		return runtime.Allocator_Error.Out_Of_Memory
	}
	if h.err.kind == .Budget {
		return tape.Exceeded{}
	}
	return edit.refuse(.Invalid_Result, text_of(h.err.a))
}

@(cold)
overlay_fail_edit :: proc(h: ^Heap, err: edit.Error) -> Status {
	switch e in err {
	case runtime.Allocator_Error: return fail_memory(h)
	case edit.Refusal:
		if e.kind == .Partial_Document {
			h.tainted = true
		}
		return raise_text(h, e.detail if len(e.detail) > 0 else "overlay edit refused")
	case tape.Fault:              return raise_text(h, "invalid syntax in edited value")
	case tape.Exceeded:           return raise_text(h, "edit exceeded format limits")
	case tape.Bad_Option:         return raise_text(h, "invalid edit option")
	}
	return raise_text(h, "overlay edit failed")
}

@(private)
resolve_overlay :: #force_inline proc "contextless" (v: Value) -> (ob: ^Overlay_Block, eh: edit.Handle, n: ^edit.Edit_Node, ok: bool) {
	if v.kind != .Overlay || v.p == nil {
		return nil, edit.NO_HANDLE, nil, false
	}
	ob = (^Overlay_Block)(v.p)
	n, ok = edit.get_node_by_idx(ob.ov, v.n)
	return ob, (n.handle if ok else edit.NO_HANDLE), n, ok
}

// Returns a retained `.Node` view over the base document root of overlay value `v`.
overlay_base_root :: proc "contextless" (v: Value) -> (res: Value, ok: bool) {
	ob, _, _, valid := resolve_overlay(v)
	if !valid || ob.doc_block == nil {
		return ABSENT, false
	}
	return retain(Value{p = ob.doc_block, n = u32(tape.ROOT), kind = .Node, held = true}), true
}

overlay_handle :: proc "contextless" (v: Value) -> (ov: ^edit.Overlay, h: edit.Handle, ok: bool) {
	ob, eh, _, valid := resolve_overlay(v)
	return (ob.ov if valid else nil), eh, valid
}

overlay_doc_origin :: proc(h: ^Heap, v: Value) -> (mat: Value, d: ^Doc_Block, at: tape.Node_Index, status: Status) {
	ob, eh, n, valid := resolve_overlay(v)
	if !valid || ob.doc_block == nil {
		return ABSENT, nil, tape.NO_NODE, .Ok
	}
	if !ob.ov.dirty {
		bn := edit.node_base_container(n)
		return ABSENT, (ob.doc_block if bn != tape.NO_NODE else nil), bn, .Ok
	}
	root_h, rerr := edit.ensure_root(ob.ov)
	if rerr != nil {
		return ABSENT, nil, tape.NO_NODE, overlay_fail_edit(h, rerr)
	}
	mat_node := tape.NO_NODE
	mat_doc, merr := edit.materialize_subtree(ob.ov, root_h, tape.ROOT, {
		flags = {.Attributes, .Include_Root_Comments, .Flatten_Arrays},
		target_format = ob.doc_block.doc.format, track_handle = eh, tracked_node = &mat_node,
	}, heap_allocator(h))
	if merr != nil {
		return ABSENT, nil, tape.NO_NODE, overlay_fail_edit(h, merr)
	}
	dv, ds := document_value(h, mat_doc, owned = true)
	if ds != .Ok {
		tape.destroy_document(&mat_doc)
		return ABSENT, nil, tape.NO_NODE, ds
	}
	if dv.kind != .Node {
		release(h, dv)
		return ABSENT, nil, tape.NO_NODE, .Ok
	}
	if mat_node == tape.NO_NODE && eh == root_h {
		mat_node = tape.ROOT
	}
	return dv, (^Doc_Block)(dv.p), mat_node, .Ok
}

@(private = "file")
overlay_is_unique :: #force_inline proc "contextless" (v: Value, depth: int) -> bool {
	return v.kind == .Overlay && v.held && v.p != nil && (^Overlay_Block)(v.p).rc <= u32(1 + depth)
}

@(private)
overlay_child_ref :: #force_inline proc "contextless" (ob: ^Overlay_Block, eh: edit.Handle) -> Value {
	return retain(Value{p = ob, n = eh.idx, kind = .Overlay, held = true})
}

@(private)
put_key_str :: proc(h: ^Heap, out: ^Value, key: string, val: Value) -> Status {
	kv, ks := text_value(h, key)
	if ks != .Ok {
		release(h, val)
		return ks
	}
	return object_put(h, out, kv, val)
}
