package sq

import "base:runtime"
import "core:mem"
import "core:strings"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"

// Snapshot-isolated `update { ... }` engine: collects intents against the immutable input snapshot,
// validates facets and structural overlaps, then applies value/fact edits, renames, and declarative
// `edit.Container_Plan` mutations to a single fresh `lib/ops/edit.Overlay`.

@(private = "file")
Small_Vec :: struct($T: typeid, $N: int) {
	buf: [N]T,
	len: int,
	dyn: [dynamic]T,
}

@(private = "file")
small_vec_slice :: proc(v: ^Small_Vec($T, $N)) -> []T {
	return v.dyn[:] if len(v.dyn) > 0 else v.buf[:v.len]
}

@(private = "file")
small_vec_push :: proc(v: ^Small_Vec($T, $N), item: T, alloc: runtime.Allocator) -> bool {
	if len(v.dyn) > 0 {
		_, err := append(&v.dyn, item)
		return err == nil
	}
	if v.len < N {
		v.buf[v.len] = item
		v.len += 1
		return true
	}
	v.dyn.allocator = alloc
	if _, err := append(&v.dyn, ..v.buf[:]); err != nil { return false }
	_, err := append(&v.dyn, item)
	return err == nil
}

@(private = "file")
small_vec_clear :: proc(v: ^Small_Vec($T, $N)) {
	v.len = 0
	clear(&v.dyn)
}

@(private = "file")
Node_Key_Kind :: enum u8 { Doc, Ptr, Missing, Root }

@(private = "file")
Node_Key :: struct {
	kind: Node_Key_Kind,
	doc:  ^tape.Document,
	idx:  int,
	ptr:  rawptr,
	hash: u64,
}

@(private = "file")
Sibling_Key :: struct { container: Node_Key, key: string }

@(private = "file")
Facet_Key :: struct { node: Node_Key, is_attr: bool, fact_kind: tape.Fact_Kind, attr: string }

@(private = "file")
node_key_doc :: #force_inline proc "contextless" (doc: ^tape.Document, idx: int) -> Node_Key {
	return {kind = .Doc, doc = doc, idx = idx}
}

@(private = "file")
node_key_value :: proc(v: query.Value) -> (Node_Key, bool) {
	if v.kind == .Absent { return {}, false }
	if doc, at, ok := query.value_origin_doc(v); ok && doc != nil { return node_key_doc(doc, int(at)), true }
	if v.kind == .Array || v.kind == .Object { return {kind = .Ptr, ptr = v.p}, true }
	return {}, false
}

@(private = "file")
node_key_step_hash :: proc "contextless" (parent: Node_Key, step: tape.Step) -> Node_Key {
	h := spell.mix64(u64(parent.kind))
	h = spell.mix64(h ~ u64(uintptr(parent.doc)))
	h = spell.mix64(h ~ u64(parent.idx))
	h = spell.mix64(h ~ u64(uintptr(parent.ptr)))
	h = spell.mix64(h ~ parent.hash)
	#partial switch s in step {
	case tape.Index: h = spell.mix64(spell.mix64(h ~ 0x9e3779b97f4a7c15) ~ u64(s))
	case tape.Name:  h = spell.mix64(spell.mix64(h ~ 0x517cc1b727220a95) ~ tape.text_hash64(transmute([]u8)string(s)))
	}
	return {kind = .Missing, hash = h}
}

@(private = "file")
node_key_missing_from :: proc "contextless" (base_key: Node_Key, steps: []tape.Step) -> Node_Key {
	k := base_key
	for s in steps { k = node_key_step_hash(k, s) }
	return k
}

@(private = "file")
doc_step_node :: proc(doc: ^tape.Document, idx: int, step: tape.Step) -> (tape.Node_Index, tape.Presence) {
	r := tape.Reader{doc = doc, index = doc_index_of(doc)}
	#partial switch s in step {
	case tape.Name:  return tape.member(r, tape.Node_Index(idx), string(s))
	case tape.Index: return tape.element(r, tape.Node_Index(idx), int(s))
	}
	return tape.NO_NODE, .Missing
}

@(private = "file")
canonical_missing_key :: proc(base_key: Node_Key, steps: []tape.Step) -> Node_Key {
	cur, i := base_key, 0
	for cur.kind == .Doc && cur.doc != nil && i < len(steps) {
		next, pres := doc_step_node(cur.doc, cur.idx, steps[i])
		if pres != .Found || next == tape.NO_NODE { break }
		cur, i = node_key_doc(cur.doc, int(next)), i + 1
	}
	return node_key_missing_from(cur, steps[i:])
}

@(private = "file")
doc_is_ancestor :: proc "contextless" (a, b: Node_Key) -> bool {
	if a.kind != .Doc || b.kind != .Doc || a.doc == nil || a.doc != b.doc || a.idx == b.idx { return false }
	if uint(a.idx) >= uint(len(a.doc.nodes)) || uint(b.idx) >= uint(len(b.doc.nodes)) { return false }
	nt := a.doc.nodes[a.idx]
	return nt.kind >= .Array && b.idx > a.idx && b.idx < a.idx + int(nt.n)
}

@(private = "file")
node_key_eq_or_ancestor :: #force_inline proc "contextless" (a, b: Node_Key) -> bool {
	return a == b || doc_is_ancestor(a, b)
}

// ---- Intents & Builder

@(private = "file")
Intent_Kind :: enum u8 { Set, Merge, Rename, Insert, Append, Prepend, Move, Drop, Fact_Set, Fact_Drop }

@(private = "file")
Update_Intent :: struct {
	kind:               Intent_Kind,
	is_member:          bool,
	before:             bool,
	is_attr:            bool,
	has_base_key:       bool,
	has_drop_base_node: bool,
	autovivify:         bool,
	owned_rhs:          bool,
	base_idx:           int,
	container_base_idx: int,
	elem_index:         int,
	ref_index:          int,
	offset:             int,
	steps:              []tape.Step,
	container_steps:    []tape.Step,
	base_key:           Node_Key,
	target_key:         Node_Key,
	container_key:      Node_Key,
	ref_key:            Node_Key,
	fact_name:          string,
	old_key:            string,
	new_name:           string,
	ref_member_key:     string,
	rhs:                query.Value,
}

@(private = "file")
Parent_Slot :: struct { parent_idx: int, is_array: bool, elem_index: int, key: string }

@(private = "file")
Update_Builder :: struct {
	h:                 ^query.Heap,
	ctx:               ^Eval_Ctx,
	alloc:             runtime.Allocator,
	arena:             mem.Dynamic_Arena,
	arena_alloc:       runtime.Allocator,
	steps_pool:        [16]tape.Step,
	steps_used:        int,
	intents:           Small_Vec(Update_Intent, 4),
	doc:               ^tape.Document,
	input_doc:         ^tape.Document,
	has_input_doc:     bool,
	parents:           []tape.Node_Index,
	existing_keys:     map[Sibling_Key]bool,
	repeated_keys:     map[Sibling_Key]bool,
	loaded_containers: map[Node_Key]bool,
	parent_slots:      map[int]Parent_Slot,
}

@(private = "file")
ensure_map :: proc(m: ^map[$K]$V, alloc: runtime.Allocator, cap_hint := 16) -> bool {
	if m^ != nil { return true }
	nm, err := make(map[K]V, max(cap_hint, 1), alloc)
	if err != nil { return false }
	m^ = nm
	return true
}

@(private = "file")
b_clone_str :: proc(b: ^Update_Builder, s: string) -> (string, bool) {
	if len(s) == 0 { return "", true }
	cl, err := strings.clone(s, b.arena_alloc)
	return cl, err == nil
}

@(private = "file")
b_copy_steps :: proc(b: ^Update_Builder, src: []tape.Step) -> ([]tape.Step, bool) {
	if len(src) == 0 { return nil, true }
	if b.steps_used + len(src) <= len(b.steps_pool) {
		dst := b.steps_pool[b.steps_used : b.steps_used + len(src)]
		copy(dst, src)
		b.steps_used += len(src)
		return dst, true
	}
	dst, err := make([]tape.Step, len(src), b.arena_alloc)
	if err != nil { return nil, false }
	copy(dst, src)
	return dst, true
}

@(private = "file")
builder_destroy :: proc(b: ^Update_Builder) {
	for &it in small_vec_slice(&b.intents) {
		if it.owned_rhs { query.release(b.h, it.rhs) }
	}
	delete(b.intents.dyn)
	if b.parents != nil { delete(b.parents, b.alloc) }
	delete(b.existing_keys)
	delete(b.repeated_keys)
	delete(b.loaded_containers)
	delete(b.parent_slots)
	mem.dynamic_arena_destroy(&b.arena)
	b^ = {}
}

@(private = "file")
builder_add_intent :: proc(b: ^Update_Builder, raw_it: Update_Intent) -> bool {
	it := raw_it
	it.offset = b.ctx.cur_offset if b.ctx != nil else -1
	if !small_vec_push(&b.intents, it, b.alloc) {
		if it.owned_rhs { query.release(b.h, it.rhs) }
		return false
	}
	return true
}

@(private = "file")
builder_parents :: proc(b: ^Update_Builder) -> []tape.Node_Index {
	if b.parents == nil && b.doc != nil && len(b.doc.nodes) > 0 {
		if parents, err := tape.build_parents(b.doc, b.alloc); err == nil { b.parents = parents }
	}
	return b.parents
}

// Decodes a doc object key, borrowing `doc.src` zero-alloc when unescaped and spilling to `b.arena` only if needed.
@(private = "file")
decode_child_key :: proc(b: ^Update_Builder, doc: ^tape.Document, kn: tape.Node_Index) -> (string, bool) {
	if doc == nil || kn == tape.NO_NODE || uint(kn) >= uint(len(doc.nodes)) { return "", false }
	t := doc.nodes[kn]
	stack: [256]u8 = ---
	if s, ok := tape.node_text(doc, t, stack[:]); ok {
		if len(s) == 0 { return "", true }
		lo, sp := uintptr(&stack[0]), uintptr(raw_data(s))
		if sp >= lo && sp < lo + len(stack) { return b_clone_str(b, s) }
		return s, true
	}
	buf, err := make([]u8, max(tape.text_room(doc, t), 64), b.arena_alloc)
	if err != nil { return "", false }
	return tape.node_text(doc, t, buf)
}

// Unified container cache: populates `parent_slots`, `existing_keys`, and `repeated_keys` in one pass per container.
@(private = "file")
load_container_cache :: proc(b: ^Update_Builder, ck: Node_Key, parent_val: query.Value = query.ABSENT) -> query.Status {
	ctx, h := b.ctx, b.ctx.h
	if b.loaded_containers[ck] { return .Ok }
	if ck.kind == .Doc {
		doc := ck.doc
		if doc == nil || ck.idx < 0 || uint(ck.idx) >= uint(len(doc.nodes)) { return .Ok }
		pn := doc.nodes[ck.idx]
		if pn.kind != .Array && pn.kind != .Object { return .Ok }
		if !ensure_map(&b.loaded_containers, b.alloc) || !ensure_map(&b.parent_slots, b.alloc) { return query.fail_memory(h) }
		if pn.kind == .Object && !ensure_map(&b.existing_keys, b.alloc) { return query.fail_memory(h) }
		r := tape.Reader{doc = doc}
		ch, p, cerr := tape.children(r, tape.Node_Index(ck.idx), b.alloc)
		if cerr != nil { return query.fail_memory(h) }
		if p == .Found {
			defer tape.destroy_children(&ch)
			idx := 0
			for {
				ctx_step(ctx) or_return
				kn, vn, vp := tape.next_child(r, &ch)
				if vp != .Found { break }
				if pn.kind == .Array {
					b.parent_slots[int(vn)] = {parent_idx = ck.idx, is_array = true, elem_index = idx}
					idx += 1
				} else {
					ks, kok := decode_child_key(b, doc, kn)
					if !kok { return query.fail_memory(h) }
					sk := Sibling_Key{ck, ks}
					if sk in b.existing_keys {
						if !ensure_map(&b.repeated_keys, b.alloc) { return query.fail_memory(h) }
						b.repeated_keys[sk] = true
					} else {
						b.existing_keys[sk] = true
					}
					b.parent_slots[int(vn)] = {parent_idx = ck.idx, elem_index = -1, key = ks}
				}
			}
		}
		b.loaded_containers[ck] = true
		return .Ok
	}
	if parent_val.kind == .Absent || query.type_of(parent_val) != .Object { return .Ok }
	if !ensure_map(&b.loaded_containers, b.alloc) || !ensure_map(&b.existing_keys, b.alloc) { return query.fail_memory(h) }
	c := query.cursor_open(h, parent_val) or_return
	defer query.cursor_close(&c)
	for {
		ctx_step(ctx) or_return
		k, x, more, nst := query.cursor_next(h, &c)
		defer { query.release(h, k); query.release(h, x) }
		if nst != .Ok { return nst }
		if !more { break }
		if query.type_of(k) == .String {
			cl, ok := b_clone_str(b, query.text_of(k))
			if !ok { return query.fail_memory(h) }
			b.existing_keys[{ck, cl}] = true
		}
	}
	b.loaded_containers[ck] = true
	return .Ok
}

@(private = "file")
find_parent_slot :: proc(b: ^Update_Builder, doc: ^tape.Document, target_idx: int) -> (slot: Parent_Slot, ok: bool) {
	if doc == nil || uint(target_idx) >= uint(len(doc.nodes)) { return }
	if b.doc == nil { b.doc = doc }
	if b.doc != doc { return }
	parents := builder_parents(b)
	if parents == nil || uint(target_idx) >= uint(len(parents)) || parents[target_idx] == tape.NO_NODE { return }
	if load_container_cache(b, node_key_doc(doc, int(parents[target_idx]))) != .Ok { return }
	return b.parent_slots[target_idx]
}

// ---- LValue resolution against the snapshot

@(private = "file")
Resolved_LValue :: struct {
	value, parent:        query.Value,
	exists:               bool,
	root_is_input:        bool,
	has_base_key:         bool,
	is_fact, is_attr:     bool,
	last_is_member:       bool,
	last_is_index:        bool,
	has_parent_container: bool,
	base_idx:             int,
	last_index:           int,
	container_idx:        int,
	base_key:             Node_Key,
	container_key:        Node_Key,
	steps:                []tape.Step,
	fact_name, last_name: string,
}

@(private = "file")
resolved_destroy :: proc(ctx: ^Eval_Ctx, rv: ^Resolved_LValue) {
	if rv.value.kind != .Absent { query.release(ctx.h, rv.value) }
	if rv.parent.kind != .Absent { query.release(ctx.h, rv.parent) }
	rv^ = {}
}

@(private = "file")
resolved_target_key :: proc(rv: ^Resolved_LValue) -> Node_Key {
	if k, ok := node_key_value(rv.value); ok { return k }
	if rv.has_base_key { return canonical_missing_key(rv.base_key, rv.steps) }
	return {kind = .Missing, hash = tape.text_hash64(nil)}
}

@(private = "file")
set_intent_container :: proc "contextless" (it: ^Update_Intent, rv: ^Resolved_LValue) {
	if rv.container_idx >= 0 {
		it.container_base_idx, it.container_steps = rv.container_idx, nil
	} else {
		it.container_base_idx = rv.base_idx
		it.container_steps = rv.steps[:len(rv.steps) - 1] if len(rv.steps) > 0 else nil
	}
}

@(private = "file")
assign_doc_parent_slot :: proc(b: ^Update_Builder, rv: ^Resolved_LValue, doc: ^tape.Document, target_idx: int) {
	slot, pok := find_parent_slot(b, doc, target_idx)
	if !pok { return }
	rv.has_parent_container = true
	rv.container_idx = slot.parent_idx
	rv.container_key = node_key_doc(doc, slot.parent_idx)
	if slot.is_array {
		rv.last_is_index, rv.last_is_member, rv.last_index = true, false, slot.elem_index
	} else {
		rv.last_is_member, rv.last_is_index, rv.last_name = true, false, slot.key
	}
}

@(private = "file")
resolve_lvalue :: proc(b: ^Update_Builder, lv: ^LValue) -> (rv: Resolved_LValue, status: query.Status) {
	ctx, h, alloc := b.ctx, b.ctx.h, b.alloc
	if lv == nil { return rv, ctx_raise(ctx, "missing lvalue") }
	current := query.ABSENT
	succeeded := false
	defer if !succeeded {
		if current.kind != .Absent { query.release(h, current) }
		resolved_destroy(ctx, &rv)
	}

	segs_vec: Small_Vec(^LValue, 8)
	defer delete(segs_vec.dyn)
	cur_lv := lv
	for cur_lv != nil && cur_lv.kind != .Root {
		if !small_vec_push(&segs_vec, cur_lv, alloc) { return rv, query.fail_memory(h) }
		cur_lv = cur_lv.base
	}
	if cur_lv == nil || cur_lv.kind != .Root { return rv, ctx_raise(ctx, "invalid lvalue") }
	segs := small_vec_slice(&segs_vec)
	for i, j := 0, len(segs) - 1; i < j; i, j = i + 1, j - 1 { segs[i], segs[j] = segs[j], segs[i] }

	if cur_lv.is_builtin {
		#partial switch cur_lv.host {
		case .Input:   current = query.retain(ctx.opts.input); rv.root_is_input = true
		case .Args:    current = query.retain(ctx.args_value)
		case .Sources: current = query.retain(ctx.sources_value)
		case .Inputs:  current = query.retain(ctx.opts.inputs)
		}
	} else {
		if cur_lv.slot < 0 || cur_lv.slot >= len(ctx.slots) { return rv, ctx_raise(ctx, "unknown update target binding") }
		if cur_lv.slot < len(ctx.seq_exprs) && ctx.seq_exprs[cur_lv.slot] != nil {
			return rv, ctx_raise(ctx, "cannot update a sequence binding")
		}
		current = query.retain(ctx.slots[cur_lv.slot])
	}

	if doc, at, dok := query.value_origin_doc(current); dok && doc != nil {
		if !b.has_input_doc || doc != b.input_doc {
			return rv, ctx_raise(ctx, "update target is not in the input document")
		}
		rv.base_idx, rv.base_key, rv.has_base_key = int(at), node_key_doc(doc, int(at)), true
		if b.doc == nil { b.doc = doc }
	} else if rv.root_is_input {
		rv.base_idx, rv.base_key, rv.has_base_key = -1, {kind = .Root}, true
	} else {
		return rv, ctx_raise(ctx, "update target is not document-backed")
	}

	steps_vec: Small_Vec(tape.Step, 8)
	defer delete(steps_vec.dyn)
	reached_fact := false

	for seg, si in segs {
		is_last := si == len(segs) - 1
		#partial switch seg.kind {
		case .Member, .Index:
			if reached_fact { return rv, ctx_raise(ctx, "fact must be terminal in update lvalue") }
			next := query.ABSENT
			step_is_member := seg.kind == .Member
			if seg.kind == .Member {
				if !small_vec_push(&steps_vec, tape.Step(tape.Name(seg.name)), alloc) { return rv, query.fail_memory(h) }
				if query.type_of(current) == .Object {
					next = query.member(h, current, seg.name) or_return
				}
				if is_last { rv.last_name = seg.name }
			} else {
				idxv := eval_value_expr(ctx, seg.index) or_return
				defer query.release(h, idxv)
				it, ct := query.type_of(idxv), query.type_of(current)
				if ct == .String { return rv, ctx_raise(ctx, "cannot index a string lvalue") }
				if it == .String {
					step_is_member = true
					key_cl, key_ok := b_clone_str(b, query.text_of(idxv))
					if !key_ok || !small_vec_push(&steps_vec, tape.Step(tape.Name(key_cl)), alloc) { return rv, query.fail_memory(h) }
					if ct == .Object { next = query.member(h, current, key_cl) or_return }
					rv.last_name = key_cl
				} else if it == .Number {
					iv, iok := access_integer(idxv)
					if !iok && (ct == .Array || ct == .Null || ct == .Absent) {
						return rv, ctx_raise(ctx, "array index lvalue must be an integer")
					}
					norm, ln := iv, 0
					if ct == .Array {
						ln = query.length_of(h, current)
						if norm < 0 { norm += ln }
						if norm < 0 { return rv, ctx_raise(ctx, "negative array index out of bounds") }
					}
					if !small_vec_push(&steps_vec, tape.Step(tape.Index(norm)), alloc) { return rv, query.fail_memory(h) }
					if ct == .Array && norm >= 0 && norm < ln { next = query.element(h, current, norm) or_return }
					rv.last_index = norm
					// Repeated XML sibling arrays (`current.kind == .Array` holding document `.Node` elements):
					// re-anchor directly at the document node so `book[0].price` and `drop book[1]` target the exact sibling.
					if current.kind == .Array && next.kind != .Absent {
						if ndoc, nat, nok := query.value_origin_doc(next); nok && ndoc != nil && (b.doc == nil || ndoc == b.doc) {
							if b.doc == nil { b.doc = ndoc }
							small_vec_clear(&steps_vec)
							rv.base_idx, rv.base_key, rv.has_base_key, rv.root_is_input = int(nat), node_key_doc(ndoc, int(nat)), true, false
							query.release(h, current)
							if is_last {
								current, rv.value, rv.exists = query.ABSENT, next, true
								assign_doc_parent_slot(b, &rv, ndoc, int(nat))
							} else {
								current = next
							}
							continue
						}
					}
				} else {
					return rv, ctx_raise(ctx, "invalid index in update lvalue")
				}
			}
			if is_last {
				rv.parent, rv.value, rv.exists = current, next, next.kind != .Absent
				rv.last_is_member, rv.last_is_index = step_is_member, !step_is_member
				current = query.ABSENT
				if rv.parent.kind != .Absent {
					if ck, ok := node_key_value(rv.parent); ok {
						rv.container_idx, rv.container_key = ck.idx if ck.kind == .Doc else -1, ck
					} else {
						rv.container_idx, rv.container_key = -1, {kind = .Ptr, ptr = rv.parent.p}
					}
					rv.has_parent_container = true
				}
			} else {
				query.release(h, current)
				current = next
			}
		case .Fact, .Attr:
			if !is_last { return rv, ctx_raise(ctx, "fact or attribute must be the last step of an lvalue") }
			rv.is_fact, rv.is_attr, rv.fact_name = seg.kind == .Fact, seg.kind == .Attr, seg.name
			rv.value, rv.exists, current, reached_fact = current, current.kind != .Absent, query.ABSENT, true
		case .Root:
			return rv, ctx_raise(ctx, "invalid lvalue")
		}
	}
	if current.kind != .Absent { rv.value, rv.exists, current = current, true, query.ABSENT }
	copied, cok := b_copy_steps(b, small_vec_slice(&steps_vec))
	if !cok { return rv, query.fail_memory(h) }
	rv.steps, succeeded = copied, true
	return rv, .Ok
}

// ---- Change collection

@(private = "file")
resolve_doc_parent_if_needed :: proc(b: ^Update_Builder, rv: ^Resolved_LValue) {
	if rv.has_parent_container { return }
	if tk, tok := node_key_value(rv.value); tok && tk.kind == .Doc {
		assign_doc_parent_slot(b, rv, tk.doc, tk.idx)
	}
}

@(private = "file")
eval_update_rhs :: proc(ctx: ^Eval_Ctx, expr: ^Expr) -> (rhs: query.Value, skip: bool, status: query.Status) {
	rhs, status = eval_value_expr(ctx, expr)
	if status != .Ok { return query.ABSENT, false, status }
	if is_pattern_marker(rhs) {
		query.release(ctx.h, rhs)
		return query.ABSENT, false, ctx_raise(ctx, "pattern values cannot be used in updates")
	}
	if rhs.kind == .Absent { return query.ABSENT, true, .Ok }
	return rhs, false, .Ok
}

@(private = "file")
collect_fact_change :: proc(b: ^Update_Builder, rv: ^Resolved_LValue, rhs: query.Value, is_drop: bool) -> query.Status {
	ctx, h := b.ctx, b.ctx.h
	release_rhs := !is_drop
	defer if release_rhs { query.release(h, rhs) }
	if !rv.is_attr {
		kind, kok := fact_kind_for_name(rv.fact_name)
		if !kok { return query.fail_unknown_fact(h, rv.fact_name) }
		if info, ok := query.fact_info(kind); ok && info.read_only { return ctx_raise(ctx, "fact .@", rv.fact_name, " is read-only") }
	}
	if rv.value.kind == .Absent { return .Ok if is_drop else ctx_raise(ctx, "cannot set a fact on a missing update target") }
	if is_drop {
		old_val := sq_fact_read(ctx, rv.value, rv.fact_name, rv.is_attr) or_return
		missing := old_val.kind == .Absent || (query.type_of(old_val) == .Array && query.length_of(h, old_val) == 0)
		query.release(h, old_val)
		if missing { return .Ok }
	}
	it := Update_Intent{
		kind = .Fact_Drop if is_drop else .Fact_Set, base_idx = rv.base_idx, steps = rv.steps,
		base_key = rv.base_key, has_base_key = rv.has_base_key, target_key = resolved_target_key(rv),
		fact_name = rv.fact_name, is_attr = rv.is_attr, rhs = rhs, owned_rhs = !is_drop,
	}
	release_rhs = false
	return .Ok if builder_add_intent(b, it) else query.fail_memory(h)
}

@(private = "file")
collect_change :: proc(b: ^Update_Builder, ch: ^Change) -> query.Status {
	ctx, h := b.ctx, b.ctx.h
	prev_off := ctx.cur_offset
	ctx.cur_offset = ch.offset
	defer ctx.cur_offset = prev_off
	switch ch.kind {
	case .Set, .Merge:
		rhs, skip, rst := eval_update_rhs(ctx, ch.value)
		if rst != .Ok || skip { return rst }
		release_rhs := true
		defer if release_rhs { query.release(h, rhs) }
		rv := resolve_lvalue(b, ch.lvalue) or_return
		defer resolved_destroy(ctx, &rv)
		if rv.is_fact || rv.is_attr {
			if ch.kind == .Merge { return ctx_raise(ctx, "merge target must be a value, not a fact") }
			release_rhs = false
			return collect_fact_change(b, &rv, rhs, false)
		}
		autoviv := false
		if ch.kind == .Set {
			if len(rv.steps) == 0 && (rv.root_is_input || rv.base_idx == int(tape.ROOT)) { return ctx_raise(ctx, "cannot set the root document") }
		} else {
			if query.type_of(rhs) != .Object { return ctx_raise(ctx, "merge value must be an object") }
			if !rv.exists {
				if !(rv.has_parent_container && rv.last_is_member && rv.parent.kind != .Absent && query.type_of(rv.parent) == .Object) {
					return ctx_raise(ctx, "merge target does not exist")
				}
				autoviv = true
			} else if query.type_of(rv.value) != .Object {
				return ctx_raise(ctx, "merge target must be an object")
			}
		}
		it := Update_Intent{
			kind = .Set if ch.kind == .Set else .Merge, base_idx = rv.base_idx, steps = rv.steps,
			base_key = rv.base_key, has_base_key = rv.has_base_key, target_key = resolved_target_key(&rv),
			container_key = rv.container_key, autovivify = autoviv, rhs = rhs, owned_rhs = true,
		}
		release_rhs = false
		return .Ok if builder_add_intent(b, it) else query.fail_memory(h)

	case .Drop:
		rv := resolve_lvalue(b, ch.lvalue) or_return
		defer resolved_destroy(ctx, &rv)
		if rv.is_fact || rv.is_attr { return collect_fact_change(b, &rv, query.ABSENT, true) }
		if len(rv.steps) == 0 && (rv.root_is_input || rv.base_idx == int(tape.ROOT)) { return ctx_raise(ctx, "cannot drop the root document") }
		if !rv.exists { return .Ok }
		resolve_doc_parent_if_needed(b, &rv)
		if rv.has_parent_container && (rv.container_idx >= 0 || len(rv.steps) > 0) && (rv.last_is_index || rv.last_is_member) {
			it := Update_Intent{
				kind = .Drop, is_member = rv.last_is_member, base_idx = rv.base_idx, steps = rv.steps,
				base_key = rv.base_key, has_base_key = rv.has_base_key, target_key = resolved_target_key(&rv),
				container_key = rv.container_key, elem_index = rv.last_index, old_key = rv.last_name,
			}
			if rv.last_is_member && rv.container_idx >= 0 {
				if tk, tok := node_key_value(rv.value); tok && tk.kind == .Doc {
					ck := node_key_doc(tk.doc, rv.container_idx)
					if load_container_cache(b, ck) == .Ok && (Sibling_Key{ck, rv.last_name}) in b.repeated_keys {
						it.has_drop_base_node = true
					}
				}
			}
			set_intent_container(&it, &rv)
			return .Ok if builder_add_intent(b, it) else query.fail_memory(h)
		}
		if tk, tok := node_key_value(rv.value); tok && tk.kind == .Doc { return ctx_raise(ctx, "cannot locate the parent container for drop target") }
		return ctx_raise(ctx, "cannot drop a non-child update target")

	case .Rename:
		rv := resolve_lvalue(b, ch.lvalue) or_return
		defer resolved_destroy(ctx, &rv)
		if rv.is_fact || rv.is_attr || !rv.last_is_member || !rv.has_parent_container { return ctx_raise(ctx, "rename target must be a member lvalue") }
		if !rv.exists { return ctx_raise(ctx, "rename target '", rv.last_name, "' does not exist") }
		if rv.last_name == ch.new_name { return .Ok }
		load_container_cache(b, rv.container_key, rv.parent) or_return
		if (Sibling_Key{rv.container_key, ch.new_name}) in b.existing_keys {
			return ctx_raise(ctx, "rename destination '", ch.new_name, "' already exists")
		}
		it := Update_Intent{
			kind = .Rename, is_member = true, target_key = resolved_target_key(&rv),
			container_key = rv.container_key, old_key = rv.last_name, new_name = ch.new_name,
		}
		set_intent_container(&it, &rv)
		return .Ok if builder_add_intent(b, it) else query.fail_memory(h)

	case .Insert:
		ins_key := ch.insert_key
		if ch.insert_is_obj && ch.insert_key_expr != nil {
			kv := eval_value_expr(ctx, ch.insert_key_expr) or_return
			defer query.release(h, kv)
			if kv.kind == .Absent || query.type_of(kv) != .String { return ctx_raise(ctx, "insert member key must be a string") }
			kcl, kok := b_clone_str(b, query.text_of(kv))
			if !kok { return query.fail_memory(h) }
			ins_key = kcl
		}
		rhs, skip, rst := eval_update_rhs(ctx, ch.value)
		if rst != .Ok || skip { return rst }
		release_rhs := true
		defer if release_rhs { query.release(h, rhs) }
		rv := resolve_lvalue(b, ch.lvalue) or_return
		defer resolved_destroy(ctx, &rv)
		if !rv.exists { return ctx_raise(ctx, "insert target does not exist") }
		resolve_doc_parent_if_needed(b, &rv)
		has_addr := rv.has_parent_container && (rv.container_idx >= 0 || len(rv.steps) > 0)
		if ch.insert_is_obj {
			if !has_addr || !rv.last_is_member { return ctx_raise(ctx, "object insert before/after requires an object member anchor") }
			if rv.parent.kind != .Absent && query.type_of(rv.parent) != .Object { return ctx_raise(ctx, "object insert before/after requires an object container") }
			load_container_cache(b, rv.container_key, rv.parent) or_return
			if (Sibling_Key{rv.container_key, ins_key}) in b.existing_keys { return ctx_raise(ctx, "insert key '", ins_key, "' already exists") }
		} else {
			if !has_addr || !rv.last_is_index { return ctx_raise(ctx, "insert before/after requires an array element target") }
			if rv.parent.kind != .Absent && query.type_of(rv.parent) != .Array { return ctx_raise(ctx, "insert before/after requires an array container") }
		}
		it := Update_Intent{
			kind = .Insert, is_member = ch.insert_is_obj, before = ch.before,
			target_key = resolved_target_key(&rv), container_key = rv.container_key,
			elem_index = rv.last_index, ref_member_key = rv.last_name if ch.insert_is_obj else "",
			new_name = ins_key if ch.insert_is_obj else "", rhs = rhs, owned_rhs = true,
		}
		set_intent_container(&it, &rv)
		release_rhs = false
		return .Ok if builder_add_intent(b, it) else query.fail_memory(h)

	case .Append, .Prepend:
		rhs, skip, rst := eval_update_rhs(ctx, ch.value)
		if rst != .Ok || skip { return rst }
		release_rhs := true
		defer if release_rhs { query.release(h, rhs) }
		rv := resolve_lvalue(b, ch.lvalue) or_return
		defer resolved_destroy(ctx, &rv)
		it := Update_Intent{kind = .Append if ch.kind == .Append else .Prepend, rhs = rhs, owned_rhs = true}
		if !rv.exists {
			if !(rv.has_parent_container && rv.last_is_member && rv.parent.kind != .Absent && query.type_of(rv.parent) == .Object) {
				return ctx_raise(ctx, "append/prepend target does not exist")
			}
			it.base_key, it.has_base_key, it.target_key = rv.base_key, rv.has_base_key, rv.container_key
			it.container_key = node_key_step_hash(rv.container_key, tape.Name(rv.last_name)) if rv.container_key.kind == .Doc else resolved_target_key(&rv)
			it.container_base_idx, it.container_steps, it.autovivify = rv.base_idx, rv.steps, true
		} else {
			if query.type_of(rv.value) != .Array { return ctx_raise(ctx, "append/prepend requires an array target") }
			c_key, cok := node_key_value(rv.value)
			if !cok { return query.fail_memory(h) }
			c_idx := c_key.idx if c_key.kind == .Doc else -1
			it.container_key = c_key
			it.container_base_idx = c_idx if c_idx >= 0 else rv.base_idx
			it.container_steps = nil if c_idx >= 0 else rv.steps
		}
		release_rhs = false
		return .Ok if builder_add_intent(b, it) else query.fail_memory(h)

	case .Move:
		rv_t := resolve_lvalue(b, ch.lvalue) or_return
		defer resolved_destroy(ctx, &rv_t)
		rv_r := resolve_lvalue(b, ch.target) or_return
		defer resolved_destroy(ctx, &rv_r)
		if !rv_t.exists || !rv_r.exists { return ctx_raise(ctx, "move target or reference does not exist") }
		resolve_doc_parent_if_needed(b, &rv_t)
		resolve_doc_parent_if_needed(b, &rv_r)
		if !rv_t.has_parent_container || (rv_t.container_idx < 0 && len(rv_t.steps) == 0) ||
		   !rv_r.has_parent_container || (rv_r.container_idx < 0 && len(rv_r.steps) == 0) {
			return ctx_raise(ctx, "move requires array element or object member target and reference")
		}
		if rv_t.container_key != rv_r.container_key { return ctx_raise(ctx, "move target and reference must be in the same container") }
		is_mem := rv_t.last_is_member && rv_r.last_is_member
		if !is_mem && (!rv_t.last_is_index || !rv_r.last_is_index) {
			return ctx_raise(ctx, "move requires array element or object member target and reference")
		}
		if rv_t.parent.kind != .Absent && query.type_of(rv_t.parent) != (.Object if is_mem else .Array) {
			return ctx_raise(ctx, "move requires an object container" if is_mem else "move requires an array container")
		}
		it := Update_Intent{
			kind = .Move, is_member = is_mem, before = ch.before,
			base_key = rv_t.base_key, has_base_key = rv_t.has_base_key, steps = rv_t.steps,
			target_key = resolved_target_key(&rv_t), ref_key = resolved_target_key(&rv_r),
			container_key = rv_t.container_key, elem_index = rv_t.last_index, ref_index = rv_r.last_index,
			old_key = rv_t.last_name if is_mem else "", ref_member_key = rv_r.last_name if is_mem else "",
		}
		set_intent_container(&it, &rv_t)
		return .Ok if builder_add_intent(b, it) else query.fail_memory(h)
	}
	return ctx_raise(ctx, "unsupported update change")
}

@(private = "file")
Update_For_Ctx :: struct { b: ^Update_Builder, item: ^Update_Item, depth: int }

@(private = "file")
update_for_elem_cb :: proc(raw: rawptr, elem: query.Value) -> (bool, query.Status) {
	uf := (^Update_For_Ctx)(raw)
	b, ctx, item := uf.b, uf.b.ctx, uf.item
	if uf.depth > ctx.max_depth { return false, query.fail(ctx.h, .Depth, .None) }
	if st := ctx_step(ctx); st != .Ok { return false, st }
	skip, pst := for_row_preamble(ctx, item.pattern, elem, item.clauses, false, "update pattern did not match row value")
	if pst != .Ok || skip { return skip, pst }
	for &sub in item.items {
		if st := collect_update_item(b, &sub, uf.depth); st != .Ok { return false, st }
	}
	return true, .Ok
}

@(private = "file")
collect_update_item :: proc(b: ^Update_Builder, item: ^Update_Item, depth: int) -> query.Status {
	ctx := b.ctx
	if item == nil { return .Ok }
	if depth > ctx.max_depth { return query.fail(ctx.h, .Depth, .None) }
	switch item.kind {
	case .Change: return collect_change(b, &item.change)
	case .For:
		ctx_step(ctx) or_return
		uf := Update_For_Ctx{b = b, item = item, depth = depth + 1}
		_, sst := eval_source_seq(ctx, item.source, update_for_elem_cb, &uf)
		return sst
	}
	return .Ok
}

// ---- Conflict validation

@(private = "file")
Node_Flag :: enum u8 { Value, Merge, Dropped, Moved, Move_Ancestor, Insert_Anchor }

@(private = "file")
Node_Flags_Entry :: struct { flags: bit_set[Node_Flag; u8], value_idx, drop_idx, move_idx: int }

@(private = "file")
Member_Flag :: enum u8 { Drop, Rename_Old, Rename_New, Set_Dest, Insert_New, Autoviv_Array }

@(private = "file")
Member_Entry :: struct { flags: bit_set[Member_Flag; u8], offset: int }

@(private = "file")
intent_facet_key :: proc(it: ^Update_Intent) -> Facet_Key {
	if it.is_attr { return {node = it.target_key, is_attr = true, attr = it.fact_name} }
	k, _ := fact_kind_for_name(it.fact_name)
	return {node = it.target_key, fact_kind = .Tag if k == .Tag_Number else k}
}

@(private = "file")
validate_small_value_intents :: proc(ctx: ^Eval_Ctx, intents: []Update_Intent) -> (handled: bool, status: query.Status) {
	for &it in intents {
		if it.kind != .Set && it.kind != .Merge && it.kind != .Fact_Set && it.kind != .Fact_Drop { return false, .Ok }
	}
	for &b_it, j in intents {
		ctx.cur_offset = b_it.offset
		if st := ctx_step(ctx); st != .Ok { return true, st }
		b_val := b_it.kind == .Set || b_it.kind == .Merge
		for i in 0 ..< j {
			a_it := &intents[i]
			a_val := a_it.kind == .Set || a_it.kind == .Merge
			if a_val && b_val && a_it.target_key == b_it.target_key {
				return true, ctx_raise(ctx, "conflicting value edits on the same target")
			}
			if !a_val && !b_val && intent_facet_key(a_it) == intent_facet_key(&b_it) {
				return true, ctx_raise(ctx, "conflicting fact edits on the same target")
			}
		}
	}
	for &other, i in intents {
		ctx.cur_offset = other.offset
		for &anc, j in intents {
			if i == j || (anc.kind != .Set && anc.kind != .Merge) { continue }
			if anc.kind == .Merge && other.kind != .Merge && anc.target_key == other.target_key {
				return true, ctx_raise(ctx, "edit conflicts with an enclosing merge target")
			}
			is_anc := doc_is_ancestor(anc.target_key, other.target_key) ||
				(other.has_base_key && len(other.steps) > 0 && node_key_eq_or_ancestor(anc.target_key, other.base_key)) ||
				(anc.has_base_key && other.has_base_key && anc.base_key == other.base_key &&
					len(anc.steps) < len(other.steps) && steps_prefix_equal(anc.steps, other.steps[:len(anc.steps)]))
			if is_anc {
				return true, ctx_raise(ctx, "edit conflicts with an enclosing merge target" if (anc.kind == .Merge && other.kind != .Merge) else "edit conflicts with a replaced ancestor value")
			}
		}
	}
	return true, .Ok
}

@(private = "file")
steps_prefix_equal :: proc "contextless" (a, b: []tape.Step) -> bool {
	if len(a) != len(b) { return false }
	for s, i in a {
		if s != b[i] { return false }
	}
	return true
}

@(private = "file")
validate_intents :: proc(b: ^Update_Builder) -> query.Status {
	ctx, alloc := b.ctx, b.alloc
	intents := small_vec_slice(&b.intents)
	M := len(intents)
	if M == 0 { return .Ok }
	prev_off := ctx.cur_offset
	defer ctx.cur_offset = prev_off

	if M == 1 {
		it := &intents[0]
		ctx.cur_offset = it.offset
		ctx_step(ctx) or_return
		if it.kind == .Move {
			if it.target_key == it.ref_key { return ctx_raise(ctx, "move target and reference must be distinct") }
			if node_key_eq_or_ancestor(it.target_key, it.ref_key) || node_key_eq_or_ancestor(it.ref_key, it.target_key) {
				return ctx_raise(ctx, "move target and reference overlap")
			}
		}
		return .Ok
	}
	if M <= 4 {
		if handled, st := validate_small_value_intents(ctx, intents); handled { return st }
	}

	nodes: map[Node_Key]Node_Flags_Entry; defer delete(nodes)
	members: map[Sibling_Key]Member_Entry; defer delete(members)
	fact_facets: map[Facet_Key]bool; defer delete(fact_facets)
	path_targets: map[Node_Key]int; defer delete(path_targets)

	mark_member :: proc(m: ^map[Sibling_Key]Member_Entry, alloc: runtime.Allocator, cap_hint: int, ck: Node_Key, key: string, flag: Member_Flag, offset: int) -> bool {
		if !ensure_map(m, alloc, cap_hint) { return false }
		sk := Sibling_Key{ck, key}
		me := m^[sk]
		me.flags += {flag}
		me.offset = offset
		m^[sk] = me
		return true
	}

	// Pass 1: index facets and check duplicate/exact structural constraints.
	for &it, i in intents {
		ctx.cur_offset = it.offset
		ctx_step(ctx) or_return
		if it.has_base_key && (it.kind == .Set || it.kind == .Merge || it.kind == .Move || it.kind == .Drop) {
			if !ensure_map(&path_targets, alloc, M) { return query.fail_memory(ctx.h) }
			path_targets[canonical_missing_key(it.base_key, it.steps)] = i
		}
		switch it.kind {
		case .Set, .Merge:
			e := nodes[it.target_key]
			if .Value in e.flags && e.value_idx != i { return ctx_raise(ctx, "conflicting value edits on the same target") }
			e.flags += {.Value}
			e.value_idx = i
			if it.kind == .Merge { e.flags += {.Merge} }
			if !ensure_map(&nodes, alloc, M) { return query.fail_memory(ctx.h) }
			nodes[it.target_key] = e
			if (it.kind == .Set || (it.kind == .Merge && it.autovivify)) && len(it.steps) > 0 {
				if it.container_key.doc != nil || it.container_key.kind == .Root || it.container_key.kind == .Ptr {
					if last_name, is_n := it.steps[len(it.steps) - 1].(tape.Name); is_n {
						if !mark_member(&members, alloc, M, it.container_key, string(last_name), .Set_Dest, it.offset) { return query.fail_memory(ctx.h) }
					}
				}
				if it.has_base_key && (it.base_key.doc != nil || it.base_key.kind == .Root) {
					cur := it.base_key
					for k in 0 ..< len(it.steps) - 1 {
						if s, is_n := it.steps[k].(tape.Name); is_n {
							if !mark_member(&members, alloc, M, cur, string(s), .Set_Dest, it.offset) { return query.fail_memory(ctx.h) }
						}
						if cur.kind != .Doc || cur.doc == nil { break }
						next, pres := doc_step_node(cur.doc, cur.idx, it.steps[k])
						if pres != .Found || next == tape.NO_NODE { break }
						cur = node_key_doc(cur.doc, int(next))
					}
				}
			}
		case .Fact_Set, .Fact_Drop:
			fk := intent_facet_key(&it)
			if fk in fact_facets { return ctx_raise(ctx, "conflicting fact edits on the same target") }
			if !ensure_map(&fact_facets, alloc, M) { return query.fail_memory(ctx.h) }
			fact_facets[fk] = true
		case .Rename:
			me := members[{it.container_key, it.old_key}]
			if .Rename_Old in me.flags { return ctx_raise(ctx, "duplicate rename of the same member") }
			if .Drop in me.flags { return ctx_raise(ctx, "member cannot be both renamed and dropped") }
			if !mark_member(&members, alloc, M, it.container_key, it.old_key, .Rename_Old, it.offset) { return query.fail_memory(ctx.h) }
			if .Rename_New in members[{it.container_key, it.new_name}].flags { return ctx_raise(ctx, "two renames target the same name '", it.new_name, "'") }
			if !mark_member(&members, alloc, M, it.container_key, it.new_name, .Rename_New, it.offset) { return query.fail_memory(ctx.h) }
		case .Drop:
			if it.is_member {
				me := members[{it.container_key, it.old_key}]
				if !it.has_drop_base_node && .Drop in me.flags { return ctx_raise(ctx, "duplicate drop of the same member") }
				if .Rename_Old in me.flags { return ctx_raise(ctx, "member cannot be both renamed and dropped") }
				if !mark_member(&members, alloc, M, it.container_key, it.old_key, .Drop, it.offset) { return query.fail_memory(ctx.h) }
			}
			e := nodes[it.target_key]
			if .Dropped in e.flags && e.drop_idx != i { return ctx_raise(ctx, "conflicting drops on the same target") }
			e.flags += {.Dropped}; e.drop_idx = i
			if !ensure_map(&nodes, alloc, M) { return query.fail_memory(ctx.h) }
			nodes[it.target_key] = e
		case .Insert:
			e := nodes[it.target_key]
			e.flags += {.Insert_Anchor}
			if !ensure_map(&nodes, alloc, M) { return query.fail_memory(ctx.h) }
			nodes[it.target_key] = e
			if it.is_member {
				if .Insert_New in members[{it.container_key, it.new_name}].flags { return ctx_raise(ctx, "duplicate insert of member '", it.new_name, "'") }
				if !mark_member(&members, alloc, M, it.container_key, it.new_name, .Insert_New, it.offset) { return query.fail_memory(ctx.h) }
			}
		case .Move:
			if it.target_key == it.ref_key { return ctx_raise(ctx, "move target and reference must be distinct") }
			if node_key_eq_or_ancestor(it.target_key, it.ref_key) || node_key_eq_or_ancestor(it.ref_key, it.target_key) {
				return ctx_raise(ctx, "move target and reference overlap")
			}
			for key in ([2]Node_Key{it.target_key, it.ref_key}) {
				e := nodes[key]
				if (.Moved in e.flags && e.move_idx != i) || .Move_Ancestor in e.flags { return ctx_raise(ctx, "overlapping moves in the same container") }
				if .Dropped in e.flags { return ctx_raise(ctx, "move target or reference is dropped") }
				if .Insert_Anchor in e.flags { return ctx_raise(ctx, "move overlaps an insert anchor") }
				e.flags += {.Moved}; e.move_idx = i
				if !ensure_map(&nodes, alloc, M) { return query.fail_memory(ctx.h) }
				nodes[key] = e
			}
			for key in ([2]Node_Key{it.target_key, it.ref_key}) {
				if key.kind == .Doc && b.doc != nil {
					if parents := builder_parents(b); parents != nil && uint(key.idx) < uint(len(parents)) {
						for cur := parents[key.idx]; cur != tape.NO_NODE; cur = parents[cur] {
							ak := node_key_doc(key.doc, int(cur))
							ae := nodes[ak]; ae.flags += {.Move_Ancestor}; nodes[ak] = ae
						}
					}
				}
			}
		case .Append, .Prepend:
			if it.autovivify && len(it.container_steps) > 0 && (it.target_key.doc != nil || it.target_key.kind == .Root || it.target_key.kind == .Ptr) {
				if last_name, is_n := it.container_steps[len(it.container_steps) - 1].(tape.Name); is_n {
					if !mark_member(&members, alloc, M, it.target_key, string(last_name), .Autoviv_Array, it.offset) { return query.fail_memory(ctx.h) }
				}
			}
		}
	}
	for k, me in members {
		ctx.cur_offset = me.offset
		mf := me.flags
		if .Rename_New in mf && (.Set_Dest in mf || .Autoviv_Array in mf) { return ctx_raise(ctx, "rename destination '", k.key, "' conflicts with a set edit") }
		if .Insert_New in mf && .Rename_New in mf { return ctx_raise(ctx, "insert key '", k.key, "' conflicts with a rename destination") }
		if .Insert_New in mf && (.Set_Dest in mf || .Autoviv_Array in mf) { return ctx_raise(ctx, "insert key '", k.key, "' conflicts with a set edit") }
		if .Set_Dest in mf && .Autoviv_Array in mf { return ctx_raise(ctx, "conflicting set and append/prepend edits on member '", k.key, "'") }
	}

	// Pass 2: cross-facet rules (ancestor/descendant, merge strictness, drops, moves/insert anchors).
	if len(nodes) > 0 {
		for &it, i in intents {
			ctx.cur_offset = it.offset
			ctx_step(ctx) or_return
			protected: [3]Node_Key
			np := 1
			switch it.kind {
			case .Set, .Merge, .Fact_Set, .Fact_Drop, .Drop: protected[0] = it.target_key
			case .Rename:                                    protected[0] = it.container_key
			case .Append, .Prepend:
				protected[0] = it.container_key
				if it.autovivify { protected[1] = it.target_key; np = 2 }
			case .Insert: protected[0], protected[1], np = it.container_key, it.target_key, 2
			case .Move:   protected[0], protected[1], protected[2], np = it.container_key, it.target_key, it.ref_key, 3
			}
			is_insert, is_move, is_drop := it.kind == .Insert, it.kind == .Move, it.kind == .Drop
			inclusive_val := it.kind == .Rename || is_insert || it.kind == .Append || it.kind == .Prepend || is_move

			for pi in 0 ..< np {
				pk := protected[pi]
				is_ins_anchor := is_insert && pi == 1
				parents := builder_parents(b) if pk.kind == .Doc && pk.doc != nil && pk.doc == b.doc else nil
				cur := tape.Node_Index(pk.idx) if parents != nil && uint(pk.idx) < uint(len(parents)) else tape.NO_NODE
				for is_self := true; ; is_self = false {
					ctx_step(ctx) or_return
					ck := node_key_doc(pk.doc, int(cur)) if cur != tape.NO_NODE else pk
					if e, has := nodes[ck]; has {
						if it.kind != .Merge && !(is_ins_anchor && is_self) && .Merge in e.flags {
							return ctx_raise(ctx, "edit conflicts with an enclosing merge target")
						}
						if (!is_self || (inclusive_val && !is_ins_anchor)) && .Value in e.flags && e.value_idx != i {
							return ctx_raise(ctx, "edit conflicts with a replaced ancestor value")
						}
						if !is_move && .Moved in e.flags && e.move_idx != i { return ctx_raise(ctx, "edit conflicts with a moved element") }
						if (!is_drop || pi > 0 || !is_self) && .Dropped in e.flags && e.drop_idx != i { return ctx_raise(ctx, "edit inside a dropped node") }
					}
					if cur == tape.NO_NODE { break }
					cur = parents[cur]
					if cur == tape.NO_NODE || uint(cur) >= uint(len(parents)) { break }
				}
			}
			if is_move && (.Insert_Anchor in nodes[it.target_key].flags || .Insert_Anchor in nodes[it.ref_key].flags) {
				return ctx_raise(ctx, "move overlaps an insert anchor")
			}
		}
	}

	// Pass 3: value/fact path ancestor conflicts, including missing-path targets.
	if len(path_targets) > 0 {
		for &it, i in intents {
			ctx.cur_offset = it.offset
			if !it.has_base_key { continue }
			is_autoviv := it.autovivify && (it.kind == .Append || it.kind == .Prepend)
			if it.kind != .Set && it.kind != .Merge && it.kind != .Fact_Set && it.kind != .Fact_Drop && it.kind != .Move && !is_autoviv { continue }
			steps := it.container_steps if is_autoviv else it.steps
			for k in 0 ..< len(steps) {
				ctx_step(ctx) or_return
				if j, ok := path_targets[canonical_missing_key(it.base_key, steps[:k])]; ok && j != i {
					anc := intents[j]
					if anc.kind == .Move { return ctx_raise(ctx, "edit conflicts with a moved element") }
					if anc.kind == .Drop { return ctx_raise(ctx, "edit inside a dropped node") }
					return ctx_raise(ctx, "edit conflicts with an enclosing merge target" if (anc.kind == .Merge && it.kind != .Merge) else "edit conflicts with a replaced ancestor value")
				}
			}
		}
	}
	return .Ok
}

// ---- Overlay application helpers

@(private = "file")
resolve_overlay_handle :: proc(ctx: ^Eval_Ctx, ov: ^edit.Overlay, base_idx: int, steps: []tape.Step, create: bool) -> (res: edit.Handle, status: query.Status) {
	h, start := ctx.h, edit.NO_HANDLE
	if base_idx >= 0 {
		if base_idx >= int(len(ov.base.nodes)) { return edit.NO_HANDLE, ctx_raise(ctx, "update target base node out of range") }
		bh, berr := edit.handle_for_base(ov, tape.Node_Index(base_idx))
		if berr != nil { return edit.NO_HANDLE, query.overlay_fail_edit(h, berr) }
		start = bh
	}
	for _ in 0 ..< len(steps) { ctx_step(ctx) or_return }
	resolved, err := edit.resolve_path(ov, start, steps, create = create, promote_null = create)
	if err != nil { return edit.NO_HANDLE, query.overlay_fail_edit(h, err) }
	if resolved == edit.NO_HANDLE { return edit.NO_HANDLE, ctx_raise(ctx, "update target does not exist") }
	return resolved, .Ok
}

@(private = "file")
apply_fact_edit :: proc(ctx: ^Eval_Ctx, ov: ^edit.Overlay, target_h: edit.Handle, name: string, is_attr: bool, val: query.Value) -> query.Status {
	h, kind, vt := ctx.h, tape.Fact_Kind.Attribute, query.type_of(val)
	if is_attr {
		if vt != .String && vt != .Null && vt != .Absent { return ctx_raise(ctx, "an attribute is a string or null") }
	} else {
		k, kok := fact_kind_for_name(name)
		if !kok { return query.fail_unknown_fact(h, name) }
		info, ok := query.fact_info(k)
		if !ok || info.read_only || k == .Attribute { return ctx_raise(ctx, "fact .@", name, " is read-only") }
		if info.is_comment {
			if vt == .Array {
				c := query.cursor_open(h, val) or_return
				defer query.cursor_close(&c)
				for {
					_, elem, more := query.cursor_next(h, &c) or_return
					if !more { break }
					is_str := query.is_text(elem)
					query.release(h, elem)
					if !is_str { return ctx_raise(ctx, "a comment is a string, an array of strings, or null") }
				}
			} else if vt != .String && vt != .Null && vt != .Absent {
				return ctx_raise(ctx, "a comment is a string, an array of strings, or null")
			}
		} else if k == .Template_Syntax {
			if vt != .True && vt != .False && vt != .Null && vt != .Absent { return ctx_raise(ctx, "template_syntax is a boolean or null") }
			if (vt == .True || vt == .False) && edit.node_kind(ov, target_h) != .String { return ctx_raise(ctx, "template_syntax applies only to strings") }
		} else if k == .Tag_Number {
			if vt != .Number && vt != .Null && vt != .Absent { return ctx_raise(ctx, "tag_number requires an integer") }
		} else if vt != .String && vt != .Null && vt != .Absent && !(k == .Tag && vt == .Number) {
			return ctx_raise(ctx, "a tag, an anchor, an alias, a style or a formula is a string or null, and a tag may be a number")
		}
		kind = k
	}
	return query.write_fact_to_handle(h, ov, target_h, kind, name if is_attr else "", is_attr, val)
}

@(private = "file")
write_semantic :: proc(h: ^query.Heap, ov: ^edit.Overlay, target_h: edit.Handle, rhs: query.Value) -> query.Status {
	base_node := tape.NO_NODE
	if tn, ok := edit.get_node(ov, target_h); ok && tn.state == .Ancestor && tn.base != tape.NO_NODE {
		base_node = tn.base
	}
	if err := query.write_value_to_handle(h, ov, target_h, rhs, copy_all_facts = false); err != nil {
		return query.overlay_fail_edit(h, err)
	}
	if base_node != tape.NO_NODE {
		if err := edit.copy_doc_facts(ov, target_h, ov.base, base_node, preserved = true); err != nil {
			return query.overlay_fail_edit(h, err)
		}
	}
	return .Ok
}

@(private = "file")
apply_merge_target :: proc(ctx: ^Eval_Ctx, ov: ^edit.Overlay, target_h: edit.Handle, rhs: query.Value, depth: int) -> query.Status {
	h := ctx.h
	if depth > ctx.max_depth { return query.fail(h, .Depth, .None) }
	if rhs.kind == .Absent { return .Ok }
	if query.type_of(rhs) != .Object {
		if depth == 0 { return ctx_raise(ctx, "merge value must be an object") }
		return write_semantic(h, ov, target_h, rhs)
	}
	if edit.node_kind(ov, target_h) != .Object {
		return write_semantic(h, ov, target_h, rhs)
	}
	c := query.cursor_open(h, rhs) or_return
	defer query.cursor_close(&c)
	for {
		ctx_step(ctx) or_return
		k, x, more, nst := query.cursor_next(h, &c)
		defer { query.release(h, k); query.release(h, x) }
		if nst != .Ok { return nst }
		if !more { break }
		if query.type_of(k) != .String { return ctx_raise(ctx, "merge source object key must be a string") }
		key := query.text_of(k)
		ch, cb, found := edit.lookup_member(ov, target_h, key)
		if found {
			if ch == edit.NO_HANDLE && cb != tape.NO_NODE {
				hh, herr := edit.handle_for_base(ov, cb, target_h)
				if herr != nil { return query.overlay_fail_edit(h, herr) }
				ch = hh
			}
			if query.type_of(x) == .Object && edit.node_kind(ov, ch) == .Object {
				apply_merge_target(ctx, ov, ch, x, depth + 1) or_return
			} else {
				write_semantic(h, ov, ch, x) or_return
			}
		} else {
			nh, err := edit.insert_member(ov, target_h, -1, key, edit.val_null())
			if err != nil { return query.overlay_fail_edit(h, err) }
			write_semantic(h, ov, nh, x) or_return
		}
	}
	return .Ok
}

// ---- Unified declarative container structural application

@(private = "file")
Container_Group :: struct {
	container_key:      Node_Key,
	container_base_idx: int,
	container_steps:    []tape.Step,
	is_object:          bool,
	autovivify:         bool,
	offset:             int,
	intent_indices:     [dynamic]int,
}

@(private = "file")
resolve_group_container :: proc(ctx: ^Eval_Ctx, ov: ^edit.Overlay, grp: ^Container_Group) -> (res: edit.Handle, status: query.Status) {
	if !grp.is_object && grp.autovivify && len(grp.container_steps) > 0 {
		if last_name, is_n := grp.container_steps[len(grp.container_steps) - 1].(tape.Name); is_n {
			parent_h := resolve_overlay_handle(ctx, ov, grp.container_base_idx, grp.container_steps[:len(grp.container_steps) - 1], false) or_return
			if edit.node_kind(ov, parent_h) != .Object {
				return edit.NO_HANDLE, ctx_raise(ctx, "cannot autovivify array member '", string(last_name), "' on a non-object")
			}
			if _, _, found := edit.lookup_member(ov, parent_h, string(last_name)); !found {
				nh, ierr := edit.insert_member(ov, parent_h, -1, string(last_name), edit.val_array())
				if ierr != nil { return edit.NO_HANDLE, query.overlay_fail_edit(ctx.h, ierr) }
				return nh, .Ok
			}
		}
	}
	return resolve_overlay_handle(ctx, ov, grp.container_base_idx, grp.container_steps, false)
}

@(private = "file")
apply_container_group :: proc(ctx: ^Eval_Ctx, ov: ^edit.Overlay, alloc: runtime.Allocator, intents: []Update_Intent, grp: ^Container_Group) -> query.Status {
	h := ctx.h
	container_h := resolve_group_container(ctx, ov, grp) or_return
	if grp.is_object && edit.node_kind(ov, container_h) != .Object { return ctx_raise(ctx, "object insert/move requires an object container") }
	if !grp.is_object && edit.node_kind(ov, container_h) != .Array { return ctx_raise(ctx, "append/prepend target is not an array") }

	eff_members: []edit.Effective_Member
	owned_keys: string
	by_base_val: map[tape.Node_Index]int
	by_key: map[string]int
	defer {
		if eff_members != nil { edit.destroy_effective_members(eff_members, owned_keys, alloc) }
		delete(by_base_val)
		delete(by_key)
	}
	if grp.is_object {
		eerr: runtime.Allocator_Error
		eff_members, owned_keys, eerr = edit.effective_members(ov, container_h, alloc)
		if eerr != nil { return query.fail_memory(h) }
		by_base_val, eerr = make(map[tape.Node_Index]int, len(eff_members), alloc)
		if eerr != nil { return query.fail_memory(h) }
		by_key, eerr = make(map[string]int, len(eff_members), alloc)
		if eerr != nil { return query.fail_memory(h) }
		for m, i in eff_members {
			if m.base_val != tape.NO_NODE { by_base_val[m.base_val] = i }
			if _, exists := by_key[m.key]; !exists { by_key[m.key] = i }
		}
	}

	find_obj_slot :: proc(by_base_val: ^map[tape.Node_Index]int, by_key: ^map[string]int, nk: Node_Key, key: string) -> int {
		if nk.kind == .Doc { if idx, ok := by_base_val^[tape.Node_Index(nk.idx)]; ok { return idx } }
		if idx, ok := by_key^[key]; ok { return idx }
		return -1
	}

	deletes: [dynamic]int; deletes.allocator = alloc; defer delete(deletes)
	moves: [dynamic]edit.Plan_Move; moves.allocator = alloc; defer delete(moves)
	prepends: [dynamic]edit.Plan_Edge_Insert; prepends.allocator = alloc; defer delete(prepends)
	appends: [dynamic]edit.Plan_Edge_Insert; appends.allocator = alloc; defer delete(appends)
	anchored: [dynamic]edit.Plan_Anchored_Insert; anchored.allocator = alloc; defer delete(anchored)

	for ii in grp.intent_indices {
		it := &intents[ii]
		ctx.cur_offset = it.offset
		ctx_step(ctx) or_return
		#partial switch it.kind {
		case .Drop:
			slot := find_obj_slot(&by_base_val, &by_key, it.target_key, it.old_key) if grp.is_object else it.elem_index
			if slot >= 0 { if _, err := append(&deletes, slot); err != nil { return query.fail_memory(h) } }
		case .Move:
			tid := find_obj_slot(&by_base_val, &by_key, it.target_key, it.old_key) if grp.is_object else it.elem_index
			rid := find_obj_slot(&by_base_val, &by_key, it.ref_key, it.ref_member_key) if grp.is_object else it.ref_index
			if tid < 0 || rid < 0 { return ctx_raise(ctx, "move target or reference is missing") }
			if _, err := append(&moves, edit.Plan_Move{from = tid, to = rid, before = it.before}); err != nil { return query.fail_memory(h) }
		case .Prepend:
			if _, err := append(&prepends, edit.Plan_Edge_Insert{}); err != nil { return query.fail_memory(h) }
		case .Append:
			if _, err := append(&appends, edit.Plan_Edge_Insert{}); err != nil { return query.fail_memory(h) }
		case .Insert:
			aid := find_obj_slot(&by_base_val, &by_key, it.target_key, it.ref_member_key) if grp.is_object else it.elem_index
			if aid < 0 { return ctx_raise(ctx, "insert anchor '", it.ref_member_key, "' is missing") }
			item := edit.Plan_Anchored_Insert{anchor_slot = aid, is_after = !it.before, key = it.new_name if grp.is_object else ""}
			if _, err := append(&anchored, item); err != nil { return query.fail_memory(h) }
		}
	}

	plan := edit.Container_Plan{deletes = deletes[:], moves = moves[:], prepends = prepends[:], appends = appends[:], anchored = anchored[:]}
	inserted_handles, perr := edit.apply_container_plan(ov, container_h, plan, alloc)
	if perr != nil { return query.overlay_fail_edit(h, perr) }
	defer delete(inserted_handles, alloc)

	pos := 0
	for want in ([3]Intent_Kind{.Prepend, .Append, .Insert}) {
		for ii in grp.intent_indices {
			if intents[ii].kind != want { continue }
			ctx_step(ctx) or_return
			write_semantic(h, ov, inserted_handles[pos], intents[ii].rhs) or_return
			pos += 1
		}
	}
	return .Ok
}

// ---- Public update block evaluator

@(private = "file")
apply_intents :: proc(b: ^Update_Builder, ov: ^edit.Overlay) -> (res_status: query.Status) {
	ctx, h, alloc := b.ctx, b.ctx.h, b.alloc
	intents := small_vec_slice(&b.intents)
	prev_off := ctx.cur_offset
	defer {
		if res_status != .Ok { _ = ctx_wrap_query_err(ctx, ctx.cur_offset) }
		ctx.cur_offset = prev_off
	}
	if ov.base == b.doc && ov.parents == nil && b.parents != nil { ov.parents, b.parents = b.parents, nil }

	has_rename, has_structural := false, false
	// Pass 1: value and fact edits on existing nodes before renames/structural plans.
	for &it in intents {
		ctx.cur_offset = it.offset
		ctx_step(ctx) or_return
		switch it.kind {
		case .Set:
			th := resolve_overlay_handle(ctx, ov, it.base_idx, it.steps, true) or_return
			write_semantic(h, ov, th, it.rhs) or_return
		case .Merge:
			th := resolve_overlay_handle(ctx, ov, it.base_idx, it.steps, true) or_return
			if it.autovivify && edit.node_kind(ov, th) == .Null {
				if err := edit.set(ov, th, edit.val_object()); err != nil { return query.overlay_fail_edit(h, err) }
			}
			apply_merge_target(ctx, ov, th, it.rhs, 0) or_return
		case .Fact_Set, .Fact_Drop:
			th := resolve_overlay_handle(ctx, ov, it.base_idx, it.steps, false) or_return
			apply_fact_edit(ctx, ov, th, it.fact_name, it.is_attr, it.rhs if it.kind == .Fact_Set else query.ABSENT) or_return
		case .Rename:
			has_rename = true
		case .Drop, .Insert, .Append, .Prepend, .Move:
			has_structural = true
		}
	}
	if has_rename {
		for &it in intents {
			if it.kind != .Rename { continue }
			ctx.cur_offset = it.offset
			ctx_step(ctx) or_return
			ch := resolve_overlay_handle(ctx, ov, it.container_base_idx, it.container_steps, false) or_return
			if err := edit.rename_member(ov, ch, it.old_key, it.new_name); err != nil { return query.overlay_fail_edit(h, err) }
		}
	}
	if has_structural {
		groups: [dynamic]Container_Group
		groups.allocator = alloc
		defer {
			for &g in groups { delete(g.intent_indices) }
			delete(groups)
		}
		group_index: map[Node_Key]int
		defer delete(group_index)
		for &it, i in intents {
			if it.kind != .Drop && it.kind != .Insert && it.kind != .Append && it.kind != .Prepend && it.kind != .Move { continue }
			ctx_step(ctx) or_return
			gi, found := group_index[it.container_key]
			if !found {
				if !ensure_map(&group_index, alloc) { return query.fail_memory(h) }
				g := Container_Group{
					container_key = it.container_key, container_base_idx = it.container_base_idx,
					container_steps = it.container_steps, is_object = it.is_member, offset = it.offset,
				}
				g.intent_indices.allocator = alloc
				if _, err := append(&groups, g); err != nil { return query.fail_memory(h) }
				gi = len(groups) - 1
				group_index[it.container_key] = gi
			}
			if it.autovivify { groups[gi].autovivify = true }
			if _, err := append(&groups[gi].intent_indices, i); err != nil { return query.fail_memory(h) }
		}
		if len(groups) > 1 {
			base_sort.by(groups[:], proc(a, b: Container_Group) -> bool { return len(a.container_steps) > len(b.container_steps) })
		}
		for &g in groups {
			ctx.cur_offset = g.offset
			apply_container_group(ctx, ov, alloc, intents, &g) or_return
		}
	}
	if ov.unlinked_parents {
		if edit.ensure_linked(ov) != nil { return query.fail_memory(h) }
	}
	return .Ok
}

@(private)
eval_update_block :: proc(ctx: ^Eval_Ctx, ub: ^Update_Block, emit: Emit_Proc, user: rawptr) -> query.Status {
	h := ctx.h
	alloc := query.heap_allocator(h)
	b := Update_Builder{h = h, ctx = ctx, alloc = alloc}
	mem.dynamic_arena_init(&b.arena, alloc, alloc, block_size = 512)
	b.arena_alloc = mem.dynamic_arena_allocator(&b.arena)
	defer builder_destroy(&b)
	if db, _, dok := query.value_origin_doc(ctx.opts.input); dok && db != nil {
		b.input_doc, b.has_input_doc, b.doc = db, true, db
	}

	if ub != nil {
		for &item in ub.items { collect_update_item(&b, &item, 0) or_return }
	}
	validate_intents(&b) or_return

	root_val: query.Value
	status: query.Status
	if ctx.opts.input.kind == .Overlay {
		root_val, status = query.overlay_clone_value(h, ctx.opts.input)
	} else {
		root_val, status = query.overlay_wrap_value(h, query.retain(ctx.opts.input))
	}
	if status != .Ok { return status }
	ov, _, vok := query.overlay_handle(root_val)
	if !vok {
		query.release(h, root_val)
		return ctx_raise(ctx, "failed to prepare overlay")
	}
	if st := apply_intents(&b, ov); st != .Ok {
		query.release(h, root_val)
		return st
	}
	if emit == nil {
		query.release(h, root_val)
		return .Ok
	}
	_, est := emit(user, root_val)
	return est
}
