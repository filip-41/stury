package edit

import "base:runtime"
import "core:container/handle_map"
import "core:container/xar"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"

// Sparse, handle-addressed delta tree over an immutable `base: ^tape.Document`.
// Value/fact mutations live in `overlay_value.odin`, container mutations in `overlay_container.odin`,
// concrete path edits in `overlay_path.odin`, and effective container views in `overlay_view.odin`.

Handle :: struct {
	idx, gen: u32,
}

NO_HANDLE :: Handle{}

Value_Kind :: enum u8 {
	None, Null, False, True, Int, Uint, Float, Number_Text, String, Bytes, Raw, Array, Object, Base_Ref,
}

Edit_Value :: struct {
	kind: Value_Kind,
	using _: struct #raw_union {
		i:        i64,
		u:        u64,
		f:        f64,
		text:     string,
		raw:      []u8,
		base_ref: tape.Node_Index,
		elems:    []Handle,
		entries:  []Object_Entry,
	},
}

Object_Entry :: struct {
	key:   string,
	value: Handle,
}

Node_State :: enum u8 { Ancestor, Replaced, Container_Delta }

// `at` is a base-slot insertion index (`0..=n_base`; `< 0` appends after all base items).
Member_Insert :: struct {
	at:    int,
	key:   string,
	value: Handle,
}

// Invariant: `old_key != new_key`.
Member_Rename :: struct {
	old_key, new_key: string,
	base_idx:         int,
}

// `at` is a base-slot insertion index (`0..=n_base`; `< 0` appends after all base items).
Array_Insert :: struct {
	at:    int,
	value: Handle,
}

// Index space for `order`: slots `< n_base` address base items `0..<n_base`, and slots `>= n_base`
// address `inserted_members[slot - n_base]` / `inserted_elems[slot - n_base]`.
Container_Delta :: struct {
	deleted_keys:     [dynamic]string,
	inserted_members: [dynamic]Member_Insert,
	renamed_members:  [dynamic]Member_Rename,
	deleted_indices:  [dynamic]u32,
	inserted_elems:   [dynamic]Array_Insert,
	order:            [dynamic]u32,
}

// A fact an edit sets or deletes, with one value for its kind's shape: the lines of a text, an attribute's name in
// `attr` and its value as the one line, a `.Tag_Number`'s `number`, or a `.Style`'s `style`.
Fact_Override :: struct {
	values:  []string,
	attr:    string,
	number:  i64,
	kind:    tape.Fact_Kind,
	style:   tape.Style,
	deleted: bool,
	padded:  bool,
}

// Self-referential pointer invariant: when `val_inline` is true, `val.text` / `val.raw` slices directly
// into `inline_buf`. This is sound only because `Overlay.nodes` stores `Edit_Node`s in a `core:container/xar`
// (address-stable across growth) and nodes are never relocated by value after `store_inline_bytes`.
Edit_Node :: struct {
	handle:                Handle,
	base, base_ref:        tape.Node_Index,
	parent:                Handle,
	state:                 Node_State,
	val_inline, has_edits: bool,
	val:                   Edit_Value,
	inline_buf:            [16]u8,
	elems:                 [dynamic]Handle,
	members:               [dynamic]Object_Entry,
	delta:                 ^Container_Delta,
	facts:                 [dynamic]Fact_Override,
}

Overlay :: struct {
	base:                                    ^tape.Document,
	// Borrowed from the caller when given to `init`, else `own_index` serves the lookups into `base`.
	index:                                   ^tape.Doc_Index,
	own_index:                               tape.Doc_Index,
	allocator:                               runtime.Allocator,
	nodes:                                   handle_map.Dynamic_Handle_Map(Edit_Node, Handle),
	root:                                    Handle,
	by_base:                                 map[tape.Node_Index]Handle,
	parents:                                 []tape.Node_Index,
	// Conservative superset (`base.present | active_overrides`): deleting a base fact does not clear its bit.
	present:                                 tape.Facts,
	dirty, unlinked_parents, has_structural: bool,
}

@(require_results)
init :: proc(ov: ^Overlay, base: ^tape.Document, allocator := context.allocator, index: ^tape.Doc_Index = nil) -> Error {
	if base == nil || len(base.nodes) == 0 {
		return refuse(.No_Document, "overlay requires a built document")
	}
	if base.partial != nil || .Cut in base.flags {
		return refuse(.Partial_Document, "cannot edit a partial document")
	}
	ov^ = {base = base, index = index, allocator = allocator, present = base.present}
	ov.own_index.allocator = allocator
	handle_map.dynamic_init(&ov.nodes, allocator)
	by_base, merr := make(map[tape.Node_Index]Handle, 16, allocator)
	if merr != nil {
		handle_map.dynamic_destroy(&ov.nodes)
		ov^ = {}
		return merr
	}
	ov.by_base = by_base
	return nil
}

destroy :: proc(ov: ^Overlay) {
	if ov == nil {
		return
	}
	if ov.allocator.procedure == nil {
		ov^ = {}
		return
	}
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in dynamic_iter_next(&it) {
		free_edit_node(ov, n)
	}
	handle_map.dynamic_destroy(&ov.nodes)
	delete(ov.by_base)
	delete(ov.parents, ov.allocator)
	tape.destroy_index(&ov.own_index)
	ov^ = {}
}

// Reads of `base` go through one index per container, so the elements of a container cost one walk in all.
base_reader :: #force_inline proc "contextless" (ov: ^Overlay) -> tape.Reader {
	return {doc = ov.base, index = ov.index if ov.index != nil else &ov.own_index}
}

// Iterates live `Edit_Node`s stored in `Overlay.nodes`.
dynamic_iter_next :: proc "contextless" (it: ^handle_map.Dynamic_Handle_Map_Iterator(handle_map.Dynamic_Handle_Map(Edit_Node, Handle))) -> (^Edit_Node, bool) {
	for it.index < xar.len(it.m.items) {
		p := xar.get_ptr_unsafe(&it.m.items, it.index)
		it.index += 1
		if p.handle.idx != 0 {
			return p, true
		}
	}
	return nil, false
}

// Returns the backing slot capacity count of `ov.nodes` for pre-sizing scratch buffers.
@(require_results)
overlay_node_count :: proc "contextless" (ov: ^Overlay) -> int {
	if ov == nil {
		return 0
	}
	return xar.len(ov.nodes.items)
}

@(private)
ov_append :: proc(ov: ^Overlay, arr: ^[dynamic]$T, val: T, init_cap := 4) -> runtime.Allocator_Error {
	if arr.allocator.procedure == nil {
		arr^ = make([dynamic]T, 0, init_cap, ov.allocator) or_return
	}
	_, err := append(arr, val)
	return err
}

@(private)
ov_inject_at :: proc(ov: ^Overlay, arr: ^[dynamic]$T, at: int, val: T) -> runtime.Allocator_Error {
	if arr.allocator.procedure == nil {
		arr^ = make([dynamic]T, 0, 4, ov.allocator) or_return
	}
	_, err := inject_at(arr, len(arr^) if at < 0 || at > len(arr^) else at, val)
	return err
}

@(private)
ov_append_str :: proc(ov: ^Overlay, arr: ^[dynamic]string, s: string, init_cap := 4) -> runtime.Allocator_Error {
	k := clone_str(ov, s) or_return
	if err := ov_append(ov, arr, k, init_cap); err != nil {
		delete(k, ov.allocator)
		return err
	}
	return nil
}

@(private)
ov_append_entry :: proc(ov: ^Overlay, arr: ^[dynamic]Object_Entry, key: string, val: Handle, init_cap := 4) -> runtime.Allocator_Error {
	k := clone_str(ov, key) or_return
	if err := ov_append(ov, arr, Object_Entry{k, val}, init_cap); err != nil {
		delete(k, ov.allocator)
		return err
	}
	return nil
}

@(private)
ov_append_member_ins :: proc(ov: ^Overlay, arr: ^[dynamic]Member_Insert, at: int, key: string, val: Handle, init_cap := 4) -> runtime.Allocator_Error {
	k := clone_str(ov, key) or_return
	if err := ov_append(ov, arr, Member_Insert{at, k, val}, init_cap); err != nil {
		delete(k, ov.allocator)
		return err
	}
	return nil
}

@(private)
ov_append_rename :: proc(ov: ^Overlay, arr: ^[dynamic]Member_Rename, old_key, new_key: string, bidx: int, init_cap := 2) -> runtime.Allocator_Error {
	ok_s := clone_str(ov, old_key) or_return
	nk_s, nerr := clone_str(ov, new_key)
	if nerr != nil {
		delete(ok_s, ov.allocator)
		return nerr
	}
	if aerr := ov_append(ov, arr, Member_Rename{ok_s, nk_s, bidx}, init_cap); aerr != nil {
		delete(ok_s, ov.allocator)
		delete(nk_s, ov.allocator)
		return aerr
	}
	return nil
}

@(private)
replace_cloned_str :: proc(ov: ^Overlay, dst: ^string, s: string) -> runtime.Allocator_Error {
	nk := clone_str(ov, s) or_return
	delete(dst^, ov.allocator)
	dst^ = nk
	return nil
}

@(private)
ensure_delta :: proc(ov: ^Overlay, n: ^Edit_Node) -> (res: ^Container_Delta, err: runtime.Allocator_Error) {
	if n.delta != nil {
		return n.delta, nil
	}
	d := new(Container_Delta, ov.allocator) or_return
	n.delta = d
	return d, nil
}

@(private = "file")
free_container_delta :: proc(ov: ^Overlay, d: ^Container_Delta) {
	if d == nil {
		return
	}
	a := ov.allocator
	for k in d.deleted_keys {
		delete(k, a)
	}
	for ins in d.inserted_members {
		delete(ins.key, a)
	}
	for r in d.renamed_members {
		delete(r.old_key, a)
		delete(r.new_key, a)
	}
	delete(d.deleted_keys)
	delete(d.inserted_members)
	delete(d.renamed_members)
	delete(d.deleted_indices)
	delete(d.inserted_elems)
	delete(d.order)
	free(d, a)
}

@(private)
reset_node_deltas :: proc(ov: ^Overlay, n: ^Edit_Node) {
	free_edit_value(ov, &n.val, n.val_inline)
	n.val_inline = false
	clear(&n.elems)
	for m in n.members {
		delete(m.key, ov.allocator)
	}
	clear(&n.members)
	free_container_delta(ov, n.delta)
	n.delta, n.base_ref = nil, tape.NO_NODE
}

@(private)
free_edit_node :: proc(ov: ^Overlay, n: ^Edit_Node) {
	reset_node_deltas(ov, n)
	delete(n.elems)
	delete(n.members)
	for &f in n.facts {
		free_fact_override(ov, &f)
	}
	delete(n.facts)
}

@(private)
free_edit_value :: proc(ov: ^Overlay, v: ^Edit_Value, is_inline := false) {
	if !is_inline {
		switch v.kind {
		case .None, .Null, .False, .True, .Int, .Uint, .Float, .Array, .Object, .Base_Ref:
		case .String, .Number_Text, .Raw:
			delete(v.text, ov.allocator)
		case .Bytes:
			delete(v.raw, ov.allocator)
		}
	}
	v^ = {}
}

@(private)
free_fact_override :: proc(ov: ^Overlay, f: ^Fact_Override) {
	delete(f.attr, ov.allocator)
	for s in f.values {
		delete(s, ov.allocator)
	}
	delete(f.values, ov.allocator)
	f^ = {}
}

@(private)
clone_str :: proc(ov: ^Overlay, s: string) -> (string, runtime.Allocator_Error) {
	if len(s) == 0 {
		return "", nil
	}
	return strings.clone(s, ov.allocator)
}

@(private)
clone_value :: proc(ov: ^Overlay, v: Edit_Value) -> (out: Edit_Value, err: runtime.Allocator_Error) {
	out.kind = v.kind
	switch v.kind {
	case .None, .Null, .False, .True, .Array, .Object:
	case .Int:
		out.i = v.i
	case .Uint:
		out.u = v.u
	case .Float:
		out.f = v.f
	case .Base_Ref:
		out.base_ref = v.base_ref
	case .String, .Number_Text, .Raw:
		out.text = clone_str(ov, v.text) or_return
	case .Bytes:
		if len(v.raw) > 0 {
			out.raw = alloc_exact_slice(v.raw, ov.allocator) or_return
		}
	}
	return out, nil
}

@(private)
link_children_parent :: proc "contextless" (ov: ^Overlay, parent: Handle, n: ^Edit_Node) {
	set_p :: proc "contextless" (ov: ^Overlay, ch, parent: Handle) {
		if cn, cok := get_node(ov, ch); cok {
			cn.parent = parent
		}
	}
	for eh in n.elems {
		set_p(ov, eh, parent)
	}
	for entry in n.members {
		set_p(ov, entry.value, parent)
	}
	if d := n.delta; d != nil {
		for ins in d.inserted_members {
			set_p(ov, ins.value, parent)
		}
		for ins in d.inserted_elems {
			set_p(ov, ins.value, parent)
		}
	}
}

@(private)
clone_children :: proc(ov: ^Overlay, val: Edit_Value) -> (elems: [dynamic]Handle, members: [dynamic]Object_Entry, err: runtime.Allocator_Error) {
	if val.kind == .Array && len(val.elems) > 0 {
		elems = make([dynamic]Handle, len(val.elems), ov.allocator) or_return
		if len(elems) < len(val.elems) {
			return nil, nil, .Out_Of_Memory
		}
		copy(elems[:], val.elems)
	} else if val.kind == .Object && len(val.entries) > 0 {
		defer if err != nil {
			for m in members {
				delete(m.key, ov.allocator)
			}
			delete(members)
		}
		for entry in val.entries {
			ov_append_entry(ov, &members, entry.key, entry.value, len(val.entries)) or_return
		}
	}
	return elems, members, nil
}

@(require_results)
is_live_base_node :: #force_inline proc "contextless" (n: ^Edit_Node) -> bool {
	return n.base != tape.NO_NODE && n.base_ref == tape.NO_NODE && !(n.state == .Replaced && n.val.kind == .Base_Ref)
}

@(require_results)
node_base_container :: proc "contextless" (n: ^Edit_Node) -> tape.Node_Index {
	if n.state == .Replaced {
		return n.val.base_ref if n.val.kind == .Base_Ref else tape.NO_NODE
	}
	return n.base_ref if n.base_ref != tape.NO_NODE else n.base
}

@(require_results)
get_node :: proc "contextless" (ov: ^Overlay, h: Handle) -> (^Edit_Node, bool) {
	if ov == nil || h == NO_HANDLE {
		return nil, false
	}
	return handle_map.dynamic_get(&ov.nodes, h)
}

// Fast lookup by raw 32-bit slot index for `lib/query`'s compact `Value.n`.
// Caller contract: skips generational `gen` validation; `idx` must never refer to a slot freed by
// `discard_node` or `move_node_payload`, or ABA slot reuse will resolve to the wrong node.
@(require_results)
get_node_by_idx :: proc "contextless" (ov: ^Overlay, idx: u32) -> (^Edit_Node, bool) {
	if ov == nil || idx == 0 || uint(idx) >= uint(xar.len(ov.nodes.items)) {
		return nil, false
	}
	p := xar.get_ptr_unsafe(&ov.nodes.items, idx)
	if p.handle.idx != idx {
		return nil, false
	}
	return p, true
}

@(require_results)
ensure_root :: proc(ov: ^Overlay) -> (res: Handle, err: Error) {
	if ov.root != NO_HANDLE {
		return ov.root, nil
	}
	h := handle_map.dynamic_add(&ov.nodes, Edit_Node{base = tape.ROOT, base_ref = tape.NO_NODE, state = .Ancestor}) or_return
	if _, merr := map_insert(&ov.by_base, tape.ROOT, h); merr != nil {
		handle_map.dynamic_remove(&ov.nodes, h)
		return NO_HANDLE, merr
	}
	ov.root = h
	return h, nil
}

// Lazily populates `ov.parents`, mapping each base tape node index to its enclosing container (or `tape.NO_NODE`).
ensure_parents :: proc(ov: ^Overlay) -> (err: runtime.Allocator_Error) {
	if ov.parents != nil {
		return nil
	}
	n := len(ov.base.nodes)
	parents := alloc_exact_uninit(tape.Node_Index, n, ov.allocator) or_return
	defer if err != nil {
		delete(parents, ov.allocator)
	}
	slice.fill(parents, tape.NO_NODE)
	Frame :: struct {
		container, end: tape.Node_Index,
	}
	stack := make([dynamic]Frame, 0, 32, ov.allocator) or_return
	defer delete(stack)
	for t, i in ov.base.nodes {
		idx := tape.Node_Index(i)
		for len(stack) > 0 && idx >= stack[len(stack) - 1].end {
			pop(&stack)
		}
		if len(stack) > 0 {
			parents[i] = stack[len(stack) - 1].container
		}
		if t.kind >= .Array && t.n > 1 {
			append(&stack, Frame{idx, idx + tape.Node_Index(t.n)}) or_return
		}
	}
	ov.parents = parents
	return nil
}

@(require_results)
handle_for_base :: proc(ov: ^Overlay, base_node: tape.Node_Index, parent := NO_HANDLE) -> (res: Handle, err: Error) {
	if base_node == tape.NO_NODE || uint(base_node) >= uint(len(ov.base.nodes)) {
		return NO_HANDLE, refuse(.Bad_Handle, "base node out of range", base_node)
	}
	if h, ok := ov.by_base[base_node]; ok {
		if parent != NO_HANDLE && base_node != tape.ROOT {
			if cn, cok := get_node(ov, h); cok && cn.parent == NO_HANDLE {
				cn.parent = parent
				if cn.has_edits {
					mark_edited(ov, parent)
				}
			}
		}
		return h, nil
	}
	if base_node == tape.ROOT {
		return ensure_root(ov)
	}
	h := handle_map.dynamic_add(&ov.nodes, Edit_Node{base = base_node, base_ref = tape.NO_NODE, parent = parent, state = .Ancestor}) or_return
	if _, merr := map_insert(&ov.by_base, base_node, h); merr != nil {
		handle_map.dynamic_remove(&ov.nodes, h)
		return NO_HANDLE, merr
	}
	if parent == NO_HANDLE {
		ov.unlinked_parents = true
	}
	return h, nil
}

@(require_results)
ensure_linked :: proc(ov: ^Overlay) -> runtime.Allocator_Error {
	if ov == nil || !ov.unlinked_parents {
		return nil
	}
	ensure_parents(ov) or_return
	unlinked := make([dynamic]Handle, 0, 16, ov.allocator) or_return
	defer delete(unlinked)
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in dynamic_iter_next(&it) {
		if n.base != tape.NO_NODE && n.base != tape.ROOT && n.parent == NO_HANDLE {
			append(&unlinked, n.handle) or_return
		}
	}
	chain := make([dynamic]tape.Node_Index, 0, 16, ov.allocator) or_return
	defer delete(chain)
	for h in unlinked {
		n, ok := get_node(ov, h)
		if !ok || n.parent != NO_HANDLE {
			continue
		}
		edited := n.has_edits
		clear(&chain)
		parent_h := NO_HANDLE
		for cur := ov.parents[n.base]; cur != tape.NO_NODE; cur = ov.parents[cur] {
			if existing, has := ov.by_base[cur]; has {
				parent_h = existing
				break
			}
			append(&chain, cur) or_return
			if cur == tape.ROOT {
				break
			}
		}
		#reverse for anc in chain {
			ah := handle_map.dynamic_add(&ov.nodes, Edit_Node{base = anc, base_ref = tape.NO_NODE, parent = parent_h, state = .Ancestor}) or_return
			if _, merr := map_insert(&ov.by_base, anc, ah); merr != nil {
				handle_map.dynamic_remove(&ov.nodes, ah)
				return merr
			}
			if anc == tape.ROOT {
				ov.root = ah
			}
			parent_h = ah
		}
		if n2, ok2 := get_node(ov, h); ok2 {
			n2.parent = parent_h
		}
		if edited && parent_h != NO_HANDLE {
			mark_edited(ov, parent_h)
		}
	}
	if ov.root == NO_HANDLE {
		ov.root = ov.by_base[tape.ROOT] or_else NO_HANDLE
	}
	ov.unlinked_parents = false
	return nil
}

@(private)
mark_edited :: proc(ov: ^Overlay, h: Handle) {
	ov.dirty = true
	for cur := h; cur != NO_HANDLE; {
		n, ok := get_node(ov, cur)
		if !ok {
			break
		}
		n.has_edits = true
		cur = n.parent
	}
}
