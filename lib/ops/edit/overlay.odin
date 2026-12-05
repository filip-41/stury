package edit

import "base:runtime"
import "core:container/handle_map"
import "core:container/xar"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"

// Sparse, handle-addressed delta tree over an immutable `base: ^tape.Document`.
// Container/path mutations and effective container views live in `overlay_container.odin`.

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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
free_edit_node :: proc(ov: ^Overlay, n: ^Edit_Node) {
	reset_node_deltas(ov, n)
	delete(n.elems)
	delete(n.members)
	for &f in n.facts {
		free_fact_override(ov, &f)
	}
	delete(n.facts)
}

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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
			out.raw = slice.clone(v.raw, ov.allocator) or_return
		}
	}
	return out, nil
}

@(private = "file")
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

@(private = "file")
clone_children :: proc(ov: ^Overlay, val: Edit_Value) -> (elems: [dynamic]Handle, members: [dynamic]Object_Entry, err: runtime.Allocator_Error) {
	if val.kind == .Array && len(val.elems) > 0 {
		elems = make([dynamic]Handle, len(val.elems), ov.allocator) or_return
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
	parents := make([]tape.Node_Index, n, ov.allocator) or_return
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

@(private = "file")
try_inline_bytes :: #force_inline proc "contextless" (val: Edit_Value) -> (src: []u8, ok: bool) {
	#partial switch val.kind {
	case .String, .Number_Text, .Raw:
		if len(val.text) <= 16 {
			return transmute([]u8)val.text, true
		}
	case .Bytes:
		if len(val.raw) <= 16 {
			return val.raw, true
		}
	}
	return nil, false
}

@(private = "file")
store_inline_bytes :: #force_inline proc "contextless" (n: ^Edit_Node, kind: Value_Kind, src: []u8) {
	n.val, n.val_inline = {kind = kind}, true
	if len(src) > 0 {
		copy(n.inline_buf[:len(src)], src)
		if kind == .Bytes {
			n.val.raw = n.inline_buf[:len(src)]
		} else {
			n.val.text = string(n.inline_buf[:len(src)])
		}
	}
}

@(require_results)
new_node :: proc(ov: ^Overlay, val: Edit_Value) -> (res: Handle, err: Error) {
	inline_src, can_inline := try_inline_bytes(val)
	cloned := Edit_Value{kind = val.kind}
	if !can_inline {
		cloned = clone_value(ov, val) or_return
	}
	elems, members, cerr := clone_children(ov, val)
	if cerr != nil {
		free_edit_value(ov, &cloned, can_inline)
		return NO_HANDLE, cerr
	}
	node := Edit_Node{
		base       = tape.NO_NODE,
		base_ref   = tape.NO_NODE,
		state      = .Replaced,
		val_inline = can_inline,
		val        = cloned,
		elems      = elems,
		members    = members,
		has_edits  = true,
	}
	h, aerr := handle_map.dynamic_add(&ov.nodes, node)
	if aerr != nil {
		free_edit_node(ov, &node)
		return NO_HANDLE, aerr
	}
	if created, ok := get_node(ov, h); ok {
		if can_inline {
			store_inline_bytes(created, val.kind, inline_src)
		}
		link_children_parent(ov, h, created)
	}
	return h, nil
}

@(require_results) val_null :: proc "contextless" () -> Edit_Value { return {kind = .Null} }
@(require_results) val_bool :: proc "contextless" (b: bool) -> Edit_Value { return {kind = .True if b else .False} }
@(require_results) val_int :: proc "contextless" (i: i64) -> Edit_Value { return {kind = .Int, i = i} }
@(require_results) val_float :: proc "contextless" (f: f64) -> Edit_Value { return {kind = .Float, f = f} }
@(require_results) val_number_text :: proc "contextless" (s: string) -> Edit_Value { return {kind = .Number_Text, text = s} }
@(require_results) val_string :: proc "contextless" (s: string) -> Edit_Value { return {kind = .String, text = s} }
@(require_results) val_bytes :: proc "contextless" (b: []u8) -> Edit_Value { return {kind = .Bytes, raw = b} }
@(require_results) val_raw :: proc "contextless" (s: string) -> Edit_Value { return {kind = .Raw, text = s} }
@(require_results) val_array :: proc "contextless" (elems: []Handle = nil) -> Edit_Value { return {kind = .Array, elems = elems} }
@(require_results) val_object :: proc "contextless" (entries: []Object_Entry = nil) -> Edit_Value { return {kind = .Object, entries = entries} }
@(require_results) val_base_ref :: proc "contextless" (node: tape.Node_Index) -> Edit_Value { return {kind = .Base_Ref, base_ref = node} }

// Detaches any overlay nodes mapped to base descendants of `base_c` so they remain readable through
// held query handles while no longer participating in base-tree walks, `ensure_linked`, or `ov.by_base`.
@(private = "file")
prune_base_descendants :: proc(ov: ^Overlay, base_c: tape.Node_Index) {
	if base_c == tape.NO_NODE || uint(base_c) >= uint(len(ov.base.nodes)) || len(ov.by_base) <= 1 {
		return
	}
	t := ov.base.nodes[base_c]
	if t.kind < .Array || t.n <= 1 {
		return
	}
	lo, hi := base_c + 1, base_c + tape.Node_Index(t.n)
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in dynamic_iter_next(&it) {
		if n.base != tape.NO_NODE && n.base >= lo && n.base < hi {
			delete_key(&ov.by_base, n.base)
			if n.base_ref == tape.NO_NODE {
				n.base_ref = n.base
			}
			n.base = tape.NO_NODE
			n.parent = NO_HANDLE
			n.has_edits = false
		}
	}
}

set :: proc(ov: ^Overlay, target: Handle, val: Edit_Value) -> Error {
	n, ok := get_node(ov, target)
	if !ok {
		return refuse(.Bad_Handle, "invalid overlay handle")
	}
	if val.kind != .Array && val.kind != .Object {
		inline_src, can_inline := try_inline_bytes(val)
		inline_tmp: [16]u8 = ---
		cloned: Edit_Value
		if can_inline {
			copy(inline_tmp[:len(inline_src)], inline_src)
		} else {
			cloned = clone_value(ov, val) or_return
		}
		if n.base != tape.NO_NODE {
			bn := ov.base.nodes[n.base]
			if n.base == tape.ROOT || bn.kind >= .Array || bn.role != .Value {
				ov.has_structural = true
				if n.state != .Replaced {
					prune_base_descendants(ov, n.base)
				}
			}
		} else {
			ov.has_structural = true
		}
		if val.kind == .Base_Ref {
			ov.has_structural = true
		}
		if n.state != .Ancestor {
			reset_node_deltas(ov, n)
		} else if n.val.kind != .None {
			free_edit_value(ov, &n.val, n.val_inline)
			n.val_inline = false
		}
		n.state = .Replaced
		if can_inline {
			store_inline_bytes(n, val.kind, inline_tmp[:len(inline_src)])
		} else {
			n.val, n.val_inline = cloned, false
		}
		mark_edited(ov, target)
		return nil
	}

	new_elems, new_members := clone_children(ov, val) or_return
	ov.has_structural = true
	if n.base != tape.NO_NODE && n.state != .Replaced {
		prune_base_descendants(ov, n.base)
	}
	reset_node_deltas(ov, n)
	n.state, n.val = .Replaced, {kind = val.kind}
	if val.kind == .Array {
		delete(n.elems)
		n.elems = new_elems
	} else {
		delete(n.members)
		n.members = new_members
	}
	link_children_parent(ov, target, n)
	mark_edited(ov, target)
	return nil
}

@(private = "file")
recompute_present :: proc(ov: ^Overlay) {
	p := ov.base.present if ov.base != nil else tape.Facts{}
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in dynamic_iter_next(&it) {
		if !n.has_edits {
			continue
		}
		for f in n.facts {
			if !f.deleted {
				p += {f.kind}
			}
		}
	}
	ov.present = p
}

@(private = "file")
put_fact_override :: proc(ov: ^Overlay, target: Handle, from: Fact_Override) -> Error {
	n, ok := get_node(ov, target)
	if !ok {
		return refuse(.Bad_Handle, "invalid overlay handle")
	}
	fo := make_fact_override(ov, from) or_return
	ov.has_structural = true
	for &f in n.facts {
		if f.kind == from.kind && (from.kind != .Attribute || f.attr == from.attr) {
			free_fact_override(ov, &f)
			f = fo
			if from.deleted {
				recompute_present(ov)
			} else {
				ov.present += {from.kind}
			}
			mark_edited(ov, target)
			return nil
		}
	}
	if aerr := ov_append(ov, &n.facts, fo, 2); aerr != nil {
		free_fact_override(ov, &fo)
		return aerr
	}
	if !from.deleted {
		ov.present += {from.kind}
	}
	mark_edited(ov, target)
	return nil
}

set_fact :: proc(ov: ^Overlay, target: Handle, kind: tape.Fact_Kind, values: []string, attr := "", padded := true) -> Error {
	return put_fact_override(ov, target, {kind = kind, values = values, attr = attr, padded = padded})
}

// Sets the `.Tag_Number` of `target` to `number`.
set_tag_number :: proc(ov: ^Overlay, target: Handle, number: i64) -> Error {
	return put_fact_override(ov, target, {kind = .Tag_Number, number = number})
}

// Sets the `.Style` of `target` to `style`.
set_style :: proc(ov: ^Overlay, target: Handle, style: tape.Style) -> Error {
	return put_fact_override(ov, target, {kind = .Style, style = style})
}

// Whether spelling style `st` is compatible with replaced value `val` and base node kind `base_kind`.
@(require_results)
style_compatible :: proc "contextless" (st: tape.Style, val: Edit_Value, base_kind: tape.Kind) -> bool {
	#partial switch st {
	case .Plain, .Single, .Double, .Literal, .Folded, .Multiline_Double, .Multiline_Single:
		return val.kind == .String
	case .Hex, .Octal, .Binary:
		return (val.kind == .Int && val.i >= 0) || val.kind == .Uint
	case .Flow, .Block:
		return (val.kind == .Array && base_kind == .Array) || (val.kind == .Object && base_kind == .Object)
	case .Dotted:
		return val.kind == .Object && base_kind == .Object
	}
	return false
}

// Returns any explicit `.Style` override on `n` (`explicit = true`, with `style = .None` when deleted).
@(require_results)
explicit_style :: proc "contextless" (n: ^Edit_Node) -> (style: tape.Style, explicit: bool) {
	if n == nil {
		return .None, false
	}
	for f in n.facts {
		if f.kind == .Style {
			explicit = true
			style = .None if f.deleted else f.style
		}
	}
	return
}

// Base spelling style inherited by replaced overlay node `n` when no explicit `.Style` override or deletion exists
// and `n.val` is compatible with the base node's style.
@(require_results)
inherited_style :: #force_no_inline proc "contextless" (ov: ^Overlay, n: ^Edit_Node) -> tape.Style {
	if ov == nil || ov.base == nil || n == nil || n.state != .Replaced || n.val.kind == .Base_Ref || n.base == tape.NO_NODE {
		return .None
	}
	if uint(n.base) >= uint(len(ov.base.nodes)) {
		return .None
	}
	if _, explicit := explicit_style(n); explicit {
		return .None
	}
	st := tape.style(ov.base, n.base)
	return st if style_compatible(st, n.val, ov.base.nodes[n.base].kind) else .None
}

// Appends non-negative integer `val` in radix `style` (`.Hex`, `.Octal`, `.Binary`) into `out`.
@(require_results)
append_radix_int :: proc(out: ^[dynamic]u8, val: Edit_Value, style: tape.Style, octal_prefix := "0o") -> (wrote: bool, err: runtime.Allocator_Error) {
	u: u64
	if val.kind == .Int && val.i >= 0 {
		u = u64(val.i)
	} else if val.kind == .Uint {
		u = val.u
	} else {
		return false, nil
	}
	shift, mask: uint
	prefix: string
	#partial switch style {
	case .Hex:    shift, mask, prefix = 4, 15, "0x"
	case .Octal:  shift, mask, prefix = 3, 7, octal_prefix
	case .Binary: shift, mask, prefix = 1, 1, "0b"
	case:         return false, nil
	}
	digits := "0123456789abcdef"
	buf: [66]u8 = ---
	i := len(buf)
	for {
		i -= 1
		buf[i] = digits[uint(u) & mask]
		u >>= shift
		if u == 0 {
			break
		}
	}
	append(out, prefix) or_return
	append(out, ..buf[i:]) or_return
	return true, nil
}

del_fact :: proc(ov: ^Overlay, target: Handle, kind: tape.Fact_Kind, attr := "") -> Error {
	return put_fact_override(ov, target, {kind = kind, attr = attr, deleted = true})
}

// A copy of `from` that owns its own `attr` and `values`.
@(private = "file")
make_fact_override :: proc(ov: ^Overlay, from: Fact_Override) -> (fo: Fact_Override, err: runtime.Allocator_Error) {
	fo = from
	fo.attr, fo.values = "", nil
	defer if err != nil {
		free_fact_override(ov, &fo)
	}
	fo.attr = clone_str(ov, from.attr) or_return
	if !from.deleted && len(from.values) > 0 {
		fo.values = make([]string, len(from.values), ov.allocator) or_return
		for v, i in from.values {
			fo.values[i] = clone_str(ov, v) or_return
		}
	}
	return fo, nil
}

@(require_results)
find_fact_override :: proc "contextless" (ov: ^Overlay, target: Handle, kind: tape.Fact_Kind, attr := "") -> (^Fact_Override, bool) {
	n, ok := get_node(ov, target)
	if !ok {
		return nil, false
	}
	for &f in n.facts {
		if f.kind == kind && (kind != .Attribute || f.attr == attr) {
			return &f, true
		}
	}
	return nil, false
}

cache_ancestor_text :: proc(ov: ^Overlay, h: Handle, s: string) -> Error {
	n, ok := get_node(ov, h)
	if !ok || n.state != .Ancestor || n.val.kind != .None {
		return nil
	}
	if len(s) <= 16 {
		store_inline_bytes(n, .String, transmute([]u8)s)
		return nil
	}
	n.val, n.val_inline = {kind = .String, text = strings.clone(s, ov.allocator) or_return}, false
	return nil
}

discard_node :: proc(ov: ^Overlay, h: Handle) {
	if n, ok := get_node(ov, h); ok {
		if n.base != tape.NO_NODE {
			delete_key(&ov.by_base, n.base)
		}
		if h == ov.root {
			ov.root = NO_HANDLE
		}
		free_edit_node(ov, n)
		handle_map.dynamic_remove(&ov.nodes, h)
	}
}

// Moves value/children/delta payload from a detached `src` node (`src.base == tape.NO_NODE`) into `dst`,
// destroys `src`, and preserves `dst.facts` when `len(src.facts) == 0` (otherwise replaces `dst.facts`).
move_node_payload :: proc(ov: ^Overlay, dst, src: Handle) -> Error {
	dn, dok := get_node(ov, dst)
	sn, sok := get_node(ov, src)
	if !dok || !sok {
		return refuse(.Bad_Handle, "invalid overlay handle")
	}
	if dst == src {
		return nil
	}
	if sn.base != tape.NO_NODE {
		return refuse(.Bad_Handle, "move_node_payload requires a detached source node", sn.base)
	}
	ov.has_structural = true
	if dn.base != tape.NO_NODE && dn.state != .Replaced {
		prune_base_descendants(ov, dn.base)
	}
	reset_node_deltas(ov, dn)
	delete(dn.elems)
	delete(dn.members)
	dn.state, dn.base_ref, dn.delta, dn.elems, dn.members = sn.state, sn.base_ref, sn.delta, sn.elems, sn.members
	if sn.val_inline {
		store_inline_bytes(dn, sn.val.kind, sn.val.raw if sn.val.kind == .Bytes else transmute([]u8)sn.val.text)
	} else {
		dn.val, dn.val_inline = sn.val, false
	}
	link_children_parent(ov, dst, dn)
	if len(sn.facts) > 0 {
		for &f in dn.facts {
			free_fact_override(ov, &f)
		}
		delete(dn.facts)
		dn.facts, sn.facts = sn.facts, {}
		recompute_present(ov)
	} else {
		delete(sn.facts)
		sn.facts = {}
	}
	sn^ = {handle = sn.handle, base = tape.NO_NODE, base_ref = tape.NO_NODE, parent = sn.parent, state = .Ancestor}
	handle_map.dynamic_remove(&ov.nodes, src)
	mark_edited(ov, dst)
	return nil
}

@(require_results)
clone_overlay :: proc(src: ^Overlay, remap_handles: []Handle, allocator: runtime.Allocator) -> (dst: Overlay, err: Error) {
	if src == nil || src.base == nil {
		return {}, refuse(.No_Document, "overlay has no document")
	}
	out: Overlay
	init(&out, src.base, allocator, src.index) or_return
	defer if err != nil {
		destroy(&out)
	}
	remap := make(map[Handle]Handle, max(8, xar.len(src.nodes.items)), allocator) or_return
	defer delete(remap)
	if len(src.by_base) > 0 {
		reserve_map(&out.by_base, len(src.by_base)) or_return
	}

	it1 := handle_map.dynamic_iterator_make(&src.nodes)
	for sn in dynamic_iter_next(&it1) {
		nh := handle_map.dynamic_add(&out.nodes, Edit_Node{
			base      = sn.base,
			base_ref  = sn.base_ref,
			state     = sn.state,
			has_edits = sn.has_edits,
		}) or_return
		if _, merr := map_insert(&remap, sn.handle, nh); merr != nil {
			return {}, merr
		}
	}
	it2 := handle_map.dynamic_iterator_make(&src.nodes)
	for sn in dynamic_iter_next(&it2) {
		dn, dok := get_node(&out, remap[sn.handle] or_else NO_HANDLE)
		if !dok {
			return {}, refuse(.Bad_Handle, "cloned overlay handle missing")
		}
		if sn.parent != NO_HANDLE {
			dn.parent = remap[sn.parent] or_else NO_HANDLE
		}
		if sn.val_inline {
			store_inline_bytes(dn, sn.val.kind, sn.val.raw if sn.val.kind == .Bytes else transmute([]u8)sn.val.text)
		} else if sn.val.kind != .None {
			dn.val = clone_value(&out, sn.val) or_return
		}
		for eh in sn.elems {
			ov_append(&out, &dn.elems, remap[eh] or_else NO_HANDLE, len(sn.elems)) or_return
		}
		for m in sn.members {
			ov_append_entry(&out, &dn.members, m.key, remap[m.value] or_else NO_HANDLE, len(sn.members)) or_return
		}
		if sd := sn.delta; sd != nil {
			dd := ensure_delta(&out, dn) or_return
			for dk in sd.deleted_keys {
				ov_append_str(&out, &dd.deleted_keys, dk, len(sd.deleted_keys)) or_return
			}
			for ins in sd.inserted_members {
				ov_append_member_ins(&out, &dd.inserted_members, ins.at, ins.key, remap[ins.value] or_else NO_HANDLE, len(sd.inserted_members)) or_return
			}
			for r in sd.renamed_members {
				ov_append_rename(&out, &dd.renamed_members, r.old_key, r.new_key, r.base_idx, len(sd.renamed_members)) or_return
			}
			for di in sd.deleted_indices {
				ov_append(&out, &dd.deleted_indices, di, len(sd.deleted_indices)) or_return
			}
			for ie in sd.inserted_elems {
				ov_append(&out, &dd.inserted_elems, Array_Insert{ie.at, remap[ie.value] or_else NO_HANDLE}, len(sd.inserted_elems)) or_return
			}
			if len(sd.order) > 0 {
				dd.order = make([dynamic]u32, len(sd.order), allocator) or_return
				copy(dd.order[:], sd.order[:])
			}
		}
		for f in sn.facts {
			fo := make_fact_override(&out, f) or_return
			if aerr := ov_append(&out, &dn.facts, fo, len(sn.facts)); aerr != nil {
				free_fact_override(&out, &fo)
				return {}, aerr
			}
		}
	}

	out.root = remap[src.root] or_else NO_HANDLE
	for bn, h in src.by_base {
		if nh, ok := remap[h]; ok {
			if _, merr := map_insert(&out.by_base, bn, nh); merr != nil {
				return {}, merr
			}
		}
	}
	if src.parents != nil {
		out.parents = slice.clone(src.parents, allocator) or_return
	}
	out.present, out.dirty, out.unlinked_parents, out.has_structural = src.present, src.dirty, src.unlinked_parents, src.has_structural
	for &rh in remap_handles {
		if nh, ok := remap[rh]; ok {
			rh = nh
		}
	}
	return out, nil
}
