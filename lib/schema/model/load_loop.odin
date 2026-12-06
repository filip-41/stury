// Iterative frame machine (`decode_loop`), container frames, union arm probing, and attribute/applicator checks.
package model

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/schema/rules"

@(private)
Load_Frame_Kind :: enum u8 { Node, Struct_Entries, Struct_Finish, Field_After, Node_After, List_Elems, Map_Entries, Map_Insert, Custom_Finish, Union_Probe, Run_Judged, Pop_Step, Leave_Depth }

@(private)
Frame_Flag :: enum u8 {
	Unique,      // the field holding the value wants its elements unique
	Not_Null,    // the field holding the value refuses null
	Cap,         // a map insert into a struct's capture of unknown members
	Secret,      // the step a `.Pop_Step` pops is of a secret field
	Cell,        // the value is text that reads as what it spells, placed at `at`
	Listed,      // the value's members are on `l.entries` from `lo`
	Scratch_Out, // a custom's load ran with `l.scratch` as its output allocator
	Open,        // partial load: container or entry is on the open spine (defer close checks / map commit)
}

@(private)
Frame_Flags :: bit_set[Frame_Flag; u8]

// One step of a load, run when it is on top of the stack. `node_idx` is the plan node it reads: of the value, the
// struct, the list's element, the map, the custom or the union. `idx` steps from `lo` to `hi` over `l.entries` for
// `.Struct_Entries` and `.Map_Entries`, from 0 to `hi` over a list's elements into `dest` for `.List_Elems`, and over
// a union's arms for `.Union_Probe`, which counts in `hi` the arms that matched and keeps the first in `fi`. `tag` is
// one past the index of the union whose tag key a struct's members skip, 0 for none. `idx` of a `.Cap` insert is its
// member's entry.
@(private)
Load_Frame :: struct {
	kind:                Load_Frame_Kind,
	flags:               Frame_Flags,
	node_idx:            i32,
	field_rule_idx, fi:  i32,
	seen, cur:           i32,
	tag, text_lo:        i32,
	idx, hi, lo:         int,
	at, start_fails:     u64,
	val:                 rules.Value,
	dest:                rawptr,
	si:                  ^Struct_Info,
	using _: struct #raw_union {
		using patch: struct { patch_existing: rawptr, patch_node: ^Patch_Node },
		using bufs:  struct { key_buf, val_buf: rawptr },
	},
}

when size_of(rawptr) == 8 { #assert(size_of(Load_Frame) == 128) }

@(private)
cell_flags :: #force_inline proc "contextless" (cell: bool) -> Frame_Flags { return {.Cell} if cell else {} }

@(private)
using_scratch_out :: #force_inline proc "contextless" (l: ^Loader) -> bool {
	return l.allocator.procedure == l.scratch.procedure && l.allocator.data == l.scratch.data
}

@(private)
texts_mark :: #force_inline proc "contextless" (l: ^Loader) -> i32 {
	return i32(len(l.texts)) if len(l.texts) <= int(max(i32)) else -1
}

@(private)
texts_restore :: #force_inline proc(l: ^Loader, mark: i32) {
	if mark >= 0 && int(mark) < len(l.texts) { resize(&l.texts, int(mark)) }
}

@(private)
val_is_open :: #force_inline proc "contextless" (l: ^Loader, v: rules.Value) -> bool {
	if intrinsics.expect(l.partial == nil || len(l.partial.open_nodes) == 0, true) { return false }
	return val_is_open_slow(l, v)
}

@(private, cold)
val_is_open_slow :: #force_no_inline proc "contextless" (l: ^Loader, v: rules.Value) -> bool {
	ref, ok := v.(rules.Node_Ref)
	if !ok { return false }
	for idx in l.partial.open_nodes { if idx == ref.node { return true } }
	return false
}

@(private, cold)
is_innermost_open :: proc "contextless" (l: ^Loader, v: rules.Value) -> bool {
	if l.partial == nil || len(l.partial.open_nodes) == 0 { return false }
	ref, ok := v.(rules.Node_Ref)
	return ok && ref.node == l.partial.open_nodes[len(l.partial.open_nodes) - 1]
}

@(private, cold)
check_dangling_dup_only :: proc(l: ^Loader, entries: []Obj_Entry) -> bool {
	key := l.partial.dangling_key
	for e in entries {
		if e.key == key {
			if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(key))) { return false }
			_ = loader_fail(l, .Duplicate_Key, l.partial.dangling_key_at); pop(&l.steps); return false
		}
	}
	return true
}

@(private, cold)
check_dangling_struct_key :: proc(l: ^Loader, si: ^Struct_Info, entries: []Obj_Entry, tag: i32) -> bool {
	if l.policy == .Refuse && !check_dangling_dup_only(l, entries) { return false }
	if si.forbid_extra {
		key := l.partial.dangling_key
		if tag > 0 && key == l.plan.unions[tag - 1].tag_key { return true }
		fi := struct_find_field(si, key)
		if fi < 0 || .Read_Only in si.fields[fi].flags {
			if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(key))) { return false }
			_ = loader_fail(l, .Not_Allowed, l.partial.dangling_key_at); pop(&l.steps)
			return !loader_stopped(l)
		}
	}
	return true
}

@(private, cold)
check_dangling_map_key :: proc(l: ^Loader, tn: ^Type_Node, entries: []Obj_Entry) -> bool {
	if l.policy == .Refuse && !check_dangling_dup_only(l, entries) { return false }
	key := l.partial.dangling_key
	ktn := &l.plan.nodes[tn.key_node]
	if ktn.kind == .String { return true }
	kbuf, kerr := runtime.mem_alloc(max(ktn.size, 1), ktn.align, l.scratch)
	if kerr != nil { l.oom = true; return false }
	if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(key))) { return false }
	ok := decode_map_key(l, ktn, key, raw_data(kbuf), l.partial.dangling_key_at)
	pop(&l.steps)
	if ok { free_value(raw_data(kbuf), ktn.ti, l.allocator) }
	return ok || !loader_stopped(l)
}

@(private, cold)
copy_fields_set :: proc(dst: ^Fields_Set, src: Fields_Set, allocator: runtime.Allocator) -> bool {
	dst.bits = src.bits
	if len(src.wide) == 0 { dst.wide = nil; return true }
	wcopy, werr := make([]u64, len(src.wide), allocator)
	if werr != nil { return false }
	copy(wcopy, src.wide)
	dst.wide = wcopy
	return true
}

@(private, cold)
clone_scratch_first_err :: #force_no_inline proc(l: ^Loader) {
	if l.first.kind == .None || !l.first.owned { return }
	if l.out.procedure == l.scratch.procedure && l.out.data == l.scratch.data { return }
	ptr, op, wt: string
	err: runtime.Allocator_Error
	if len(l.first.pointer) > 0 { ptr, err = strings.clone(l.first.pointer, l.out) }
	if err == nil && len(l.first.operand) > 0 { op, err = strings.clone(l.first.operand, l.out) }
	if err == nil && len(l.first.want.text) > 0 { wt, err = strings.clone(l.first.want.text, l.out) }
	delete(l.first.pointer, l.scratch); delete(l.first.operand, l.scratch); delete(l.first.want.text, l.scratch)
	if err != nil {
		delete(ptr, l.out); delete(op, l.out); delete(wt, l.out)
		l.first.pointer, l.first.operand, l.first.want.text, l.first.owned = "", "", "", false
		l.oom = true
		return
	}
	l.first.pointer, l.first.operand, l.first.want.text = ptr, op, wt
}

@(private)
decode_loop :: #force_inline proc(l: ^Loader, root_idx: i32, root_val: rules.Value, root_dest, patch_existing: rawptr, patch_node: ^Patch_Node, root_rule_idx := i32(0)) {
	decode_loop_mode(l, root_idx, root_val, root_dest, patch_existing, patch_node, root_rule_idx, false)
}

@(private)
decode_loop_mode :: proc(l: ^Loader, root_idx: i32, root_val: rules.Value, root_dest, patch_existing: rawptr, patch_node: ^Patch_Node, root_rule_idx: i32, $PARTIAL: bool) {
	stack, serr := make([dynamic]Load_Frame, 0, 16, l.scratch); if serr != nil { l.oom = true; return }
	defer {
		for f in stack {
			if f.kind != .Map_Insert || .Scratch_Out in f.flags { continue }
			mtn := &l.plan.nodes[f.node_idx]
			if f.key_buf != nil { free_value(f.key_buf, l.plan.nodes[mtn.key_node].ti, l.out) }
			if f.val_buf != nil { free_value(f.val_buf, l.plan.nodes[mtn.child].ti, l.out) }
		}
		if len(l.probes) > 0 { probe_restore(l, l.probes[0]); clear(&l.probes) }
		delete(stack)
	}
	if !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = root_idx, val = root_val, dest = root_dest, field_rule_idx = root_rule_idx, patch_existing = patch_existing, patch_node = patch_node}) { return }

	for len(stack) > 0 {
		if loader_stopped(l) && !probe_unwind(l, &stack) { break }
		top := &stack[len(stack) - 1]
		switch top.kind {
		case .Pop_Step:    f := pop(&stack); if .Secret in f.flags && l.secret_depth > 0 { l.secret_depth -= 1 }; if len(l.steps) > 0 { pop(&l.steps) }
		case .Leave_Depth: pop(&stack); budget_leave(&l.budget)
		case .Run_Judged:  f := pop(&stack); if !run_node_judged(l, &l.plan.nodes[f.node_idx], .Unique in f.flags, f.val) { l.fail_count += 1 }
		case .Union_Probe: union_probe_next(l, &stack, PARTIAL)
		case .Custom_Finish:
			f := pop(&stack)
			l.allocator = l.scratch if .Scratch_Out in f.flags else l.out; l.observers -= 1
			when PARTIAL {
				if .Open in f.flags { continue }
			}
			if l.fail_count != f.start_fails { continue }
			c := &l.plan.customs[l.plan.nodes[f.node_idx].custom_idx]
			if kind := c.convert_from(c.from, f.val_buf, f.dest, l.allocator); kind == .No_Memory { l.oom = true; return } else if kind != .None { _ = loader_fail(l, kind, f.at) }
		case .Field_After:
			f := pop(&stack); l.observers -= 1; if l.fail_count != f.start_fails { continue }
			fld := &f.si.fields[f.fi]
			run_after_validators(fld.afters, fld.named_validators, f.dest, l.plan.nodes[fld.node].ti, nil, l.validators, &l.rep, l.steps[:], f.at, l.sink, &l.first, &l.oom, &l.fail_count, l.out, l.scratch, l.silent, l.secret_depth > 0)
		case .Node_After:
			f := pop(&stack); l.observers -= 1; if l.fail_count != f.start_fails { continue }
			tn := &l.plan.nodes[f.node_idx]
			if len(tn.named_validators) > 0 {
				run_after_validators(nil, tn.named_validators, f.dest, tn.ti, nil, l.validators, &l.rep, l.steps[:], f.at, l.sink, &l.first, &l.oom, &l.fail_count, l.out, l.scratch, l.silent, l.secret_depth > 0)
			}
		case .Struct_Finish:
			f := pop(&stack); si, tn := f.si, &l.plan.nodes[f.node_idx]
			defer_close := f.patch_node != nil || (PARTIAL && .Open in f.flags)
			seen := l.seen[f.seen]; resize(&l.seen, int(f.seen))
			when PARTIAL {
				if l.partial != nil && l.partial.root_complete != nil && len(l.steps) == 0 && len(l.probes) == 0 && f.node_idx == l.plan.root {
					if !copy_fields_set(l.partial.root_complete, seen, l.partial.root_complete_alloc) { l.oom = true; budget_leave(&l.budget); return }
				}
			}
			if !defer_close && len(si.validators) > 0 { l.observers -= 1 }
			if !defer_close {
				close_at := max(u64) - 1
				if ref, is_ref := f.val.(rules.Node_Ref); is_ref && ref.doc != nil && int(ref.node) < len(ref.doc.nodes) {
					rn := ref.doc.nodes[ref.node]
					if rn.kind >= .Array && ref.doc.format != nil && ref.doc.format.close_end != nil { if ce, cok := ref.doc.format.close_end(ref.doc, ref.node); cok { close_at = ce } } else if rn.kind < .Array { close_at = rn.lo + u64(rn.n) } else { close_at = u64(len(ref.doc.src)) }
				}
				for fld, fi in si.fields {
					if fields_set_has(seen, fi) || .Read_Only in fld.flags { continue }
					if .Has_Default in fld.flags {
						if fld.make_default(rawptr(uintptr(f.dest) + fld.offset), fld.default_data, l.allocator) != nil { l.oom = true; return }
					} else if .Required in fld.flags {
						if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(fld.name))) { return }
						if .Secret in fld.flags { l.secret_depth += 1 }
						cont := loader_fail(l, .Missing_Field, close_at)
						if .Secret in fld.flags && l.secret_depth > 0 { l.secret_depth -= 1 }
						pop(&l.steps); if !cont { break }
					}
				}
			}
			if loader_stopped(l) { budget_leave(&l.budget); continue }
			if !defer_close && tn.judged && !run_node_judged(l, tn, false, f.val) { l.fail_count += 1 }
			if loader_stopped(l) { budget_leave(&l.budget); continue }
			if !defer_close && l.fail_count == f.start_fails && len(si.validators) > 0 {
				run_after_validators(si.validators, nil, f.dest, nil, si, l.validators, &l.rep, l.steps[:], f.at, l.sink, &l.first, &l.oom, &l.fail_count, l.out, l.scratch, l.silent, l.secret_depth > 0)
			}
			budget_leave(&l.budget)
		case .Struct_Entries:
			if top.idx >= top.hi { resize(&l.entries, top.lo); texts_restore(l, top.text_lo); pop(&stack); continue }
			e := l.entries[top.idx]; top.idx += 1
			if top.tag > 0 && e.key == l.plan.unions[top.tag - 1].tag_key { continue }
			si := top.si; fi := -1 if e.cap_only else struct_find_field(si, e.key)
			if fi < 0 || .Read_Only in si.fields[fi].flags {
				if fi < 0 && si.capture_idx >= 0 {
					cap_tn := &l.plan.nodes[si.capture_node]; val_tn := &l.plan.nodes[cap_tn.child]
					val_buf, verr := runtime.mem_alloc(max(val_tn.size, 1), val_tn.align, l.scratch)
					if verr != nil || !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(e.key))) { l.oom = true; return }
					cap_flags: Frame_Flags = {.Cap, .Scratch_Out} if using_scratch_out(l) else {.Cap}
					when PARTIAL {
						if .Open in top.flags && val_is_open(l, e.val) { cap_flags += {.Open} }
					}
					if !push_oom(&l.oom, &stack, Load_Frame{kind = .Pop_Step}) ||
					   !push_oom(&l.oom, &stack, Load_Frame{kind = .Map_Insert, node_idx = si.capture_node, dest = rawptr(uintptr(top.dest) + si.capture_offset), val_buf = raw_data(val_buf), flags = cap_flags, idx = top.idx - 1, start_fails = l.fail_count}) ||
					   !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = cap_tn.child, val = e.val, dest = raw_data(val_buf), at = e.val_at, flags = cell_flags(e.cell)}) { return }
				} else if si.forbid_extra || fi < 0 {
					if si.forbid_extra {
						if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(e.key))) { return }
						_ = loader_fail(l, .Not_Allowed, e.key_at); pop(&l.steps)
					} else if l.policy == .Refuse && !l.keys_once && rules.value_kind(e.val) >= .Array {
						// An unknown member is read only for the repeated keys `.Refuse` refuses in it.
						if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(e.key))) || !push_oom(&l.oom, &stack, Load_Frame{kind = .Pop_Step}) || !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = SKIP_NODE, val = e.val}) { return }
					}
				}
				continue
			}
			fld, total, partial := &si.fields[fi], len(si.fields), top.patch_node != nil
			child_open := false
			when PARTIAL {
				child_open = .Open in top.flags && val_is_open(l, e.val)
			}
			if !child_open {
				if fields_set_set(&l.seen[top.seen], fi, total, l.scratch) != nil ||
				   (si.has_fields_set && fields_set_set((^Fields_Set)(uintptr(top.dest) + si.fields_set_offset), fi, total, l.allocator) != nil) ||
				   (partial && fields_set_set(&top.patch_node.present, fi, total, l.scratch) != nil) { l.oom = true; return }
			}
			if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(fld.name))) { return }

			field_secret, field_val := .Secret in fld.flags, e.val
			if .Has_Before in fld.flags && !child_open {
				mat, merr := rules.clone_value(e.val, l.scratch, l.scratch)
				if merr != nil { l.oom = true; pop(&l.steps); return }
				report_reset(&l.rep); field_val = fld.before(mat, &l.rep)
				if l.rep.failed || l.rep.oom { l.fail_count += 1; _ = emit_report(&l.rep, l.steps[:], entry_at(e), nil, l.sink, &l.first, &l.oom, l.out, l.scratch, l.silent, field_secret || l.secret_depth > 0); pop(&l.steps); continue }
			}
			child_existing: rawptr; child_patch: ^Patch_Node
			if partial && top.patch_existing != nil {
				if ftn := &l.plan.nodes[fld.node]; (ftn.kind == .Struct && l.plan.structs[ftn.struct_idx].has_fields_set) || (ftn.kind == .Maybe && l.plan.nodes[ftn.child].kind == .Struct) {
					child_existing, child_patch = rawptr(uintptr(top.patch_existing) + fld.offset), alloc_patch_child(top.patch_node, fi, total, l.scratch)
					if child_patch == nil { l.oom = true; pop(&l.steps); return }
				}
			}
			field_dest := rawptr(uintptr(top.dest) + fld.offset)
			if field_secret { l.secret_depth += 1 }
			if !push_oom(&l.oom, &stack, Load_Frame{kind = .Pop_Step, flags = {.Secret} if field_secret else {}}) { return }
			if !child_open && (len(fld.afters) > 0 || len(fld.named_validators) > 0) && (!partial || .Write_Only in fld.flags) {
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Field_After, si = si, fi = i32(fi), dest = field_dest, at = entry_at(e), start_fails = l.fail_count}) { return }
				l.observers += 1
			}
			flags := cell_flags(e.cell); if .Has_Unique in fld.flags { flags += {.Unique} }; if .Not_Null in fld.flags { flags += {.Not_Null} }
			if !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = fld.node, val = field_val, dest = field_dest, field_rule_idx = fld.rule_idx, flags = flags, patch_existing = child_existing, patch_node = child_patch, at = e.val_at}) { return }
		case .List_Elems:
			if top.idx >= top.hi { if top.cur >= 0 { resize(&l.cursors, int(top.cur)) }; pop(&stack); continue }
			i := top.idx; top.idx += 1
			ev, eok := next_elem(l, top, i); if !eok { return }
			stride := uintptr(l.plan.nodes[top.node_idx].size) if top.node_idx != SKIP_NODE else 0
			if !push_oom(&l.oom, &l.steps, tape.Step(tape.Index(i))) || !push_oom(&l.oom, &stack, Load_Frame{kind = .Pop_Step}) || !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = top.node_idx, val = ev, dest = rawptr(uintptr(top.dest) + uintptr(i) * stride)}) { return }
		case .Map_Entries:
			if top.idx >= top.hi { resize(&l.entries, top.lo); texts_restore(l, top.text_lo); pop(&stack); continue }
			e := l.entries[top.idx]; top.idx += 1
			tn := &l.plan.nodes[top.node_idx]; ktn, vtn := &l.plan.nodes[tn.key_node], &l.plan.nodes[tn.child]
			if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(e.key))) { return }
			kbuf, kerr := runtime.mem_alloc(max(ktn.size, 1), ktn.align, l.scratch)
			vbuf, verr := runtime.mem_alloc(max(vtn.size, 1), vtn.align, l.scratch)
			if kerr != nil || verr != nil { l.oom = true; pop(&l.steps); return }
			if !decode_map_key(l, ktn, e.key, raw_data(kbuf), e.key_at) { pop(&l.steps); continue }
			map_flags: Frame_Flags = {.Scratch_Out} if using_scratch_out(l) else {}
			when PARTIAL {
				if .Open in top.flags && val_is_open(l, e.val) { map_flags += {.Open} }
			}
			if !push_oom(&l.oom, &stack, Load_Frame{kind = .Pop_Step}) ||
			   !push_oom(&l.oom, &stack, Load_Frame{kind = .Map_Insert, node_idx = top.node_idx, dest = top.dest, key_buf = raw_data(kbuf), val_buf = raw_data(vbuf), flags = map_flags, start_fails = l.fail_count}) {
				free_value(raw_data(kbuf), ktn.ti, l.allocator)
				return
			}
			if !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = tn.child, val = e.val, dest = raw_data(vbuf), at = e.val_at, flags = cell_flags(e.cell)}) { return }
		case .Map_Insert:
			f := pop(&stack)
			mtn := &l.plan.nodes[f.node_idx]; key_ti, val_ti := l.plan.nodes[mtn.key_node].ti, l.plan.nodes[mtn.child].ti
			if l.fail_count != f.start_fails || (PARTIAL && .Open in f.flags) { if f.key_buf != nil { free_value(f.key_buf, key_ti, l.allocator) }; free_value(f.val_buf, val_ti, l.allocator); continue }
			m_info := runtime.type_info_base(mtn.ti).variant.(^runtime.Type_Info_Map).map_info
			rm := (^runtime.Raw_Map)(f.dest); if rm.allocator.procedure == nil { rm.allocator = l.allocator }
			if .Cap in f.flags {
				k_owned, kerr := strings.clone(l.entries[f.idx].key, l.allocator)
				if kerr != nil { free_value(f.val_buf, val_ti, l.allocator); l.oom = true; return }
				if _, merr := typed.raw_map_set(rm, m_info, &k_owned, f.val_buf); merr != nil { delete(k_owned, l.allocator); free_value(f.val_buf, val_ti, l.allocator); l.oom = true; return }
			} else if _, merr := typed.raw_map_set(rm, m_info, f.key_buf, f.val_buf); merr != nil {
				free_value(f.key_buf, key_ti, l.allocator); free_value(f.val_buf, val_ti, l.allocator); l.oom = true; return
			}
		case .Node:
			f := pop(&stack)
			if f.node_idx == SKIP_NODE { skip_value(l, &stack, f.val, PARTIAL); continue }
			at := f.at if .Cell in f.flags else value_offset(f.val); if !budget_node(&l.budget, at) { return }
			tn, vk := &l.plan.nodes[f.node_idx], rules.value_kind(f.val)
			rule_idx, has_unique := f.field_rule_idx if f.field_rule_idx > 0 else tn.rule_idx, .Unique in f.flags || tn.has_unique
			node_open := false
			when PARTIAL {
				node_open = val_is_open(l, f.val)
			}
			if len(tn.named_validators) > 0 && f.patch_node == nil && tn.kind != .Maybe && tn.kind != .Ptr && !node_open {
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Node_After, node_idx = f.node_idx, dest = f.dest, at = at, start_fails = l.fail_count}) { return }
				l.observers += 1
			}
			#partial switch tn.kind {
			case .Maybe, .Ptr:
				if (vk == .Null || is_empty_cell(f.val)) && !reads_attributes(l, tn.child, f.val) {
					if l.oom { return }
					if .Not_Null in f.flags { _ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "non-null"}) } else if tn.kind == .Maybe && f.patch_node != nil { f.patch_node.set_null = true }
					continue
				}
				dest, inner_existing, inner_patch := f.dest, rawptr(nil), (^Patch_Node)(nil)
				if tn.kind == .Maybe {
					if f.patch_node != nil && l.plan.nodes[tn.child].kind == .Struct && f.patch_existing != nil && maybe_is_set(tn, f.patch_existing) {
						inner_existing, inner_patch, f.patch_node.partial_maybe = f.patch_existing, f.patch_node, true
					}
					if !tn.pure_maybe && tn.tag_size > 0 { one := u64(1); mem.copy(rawptr(uintptr(f.dest) + tn.tag_offset), &one, tn.tag_size) }
				} else {
					if !budget_enter(&l.budget, at) { return }
					ctn := &l.plan.nodes[tn.child]
					raw, aerr := runtime.mem_alloc(max(ctn.size, 1), ctn.align, l.allocator); if aerr != nil { l.oom = true; return }
					(^rawptr)(f.dest)^ = raw_data(raw); dest = raw_data(raw)
					if !push_oom(&l.oom, &stack, Load_Frame{kind = .Leave_Depth}) { return }
				}
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = tn.child, val = f.val, dest = dest, field_rule_idx = rule_idx, flags = (f.flags & {.Cell}) + ({.Unique} if has_unique else {}), patch_existing = inner_existing, patch_node = inner_patch, at = at}) { return }
			case .Struct:
				si, listed := &l.plan.structs[tn.struct_idx], .Listed in f.flags; lo := f.lo if listed else len(l.entries); text_lo := f.text_lo if listed else texts_mark(l)
				if listed || vk == .Object || has_attributes(f.val) {
					if !listed { ok: bool; lo, ok = extract_object(l, f.val); if !ok { resize(&l.entries, lo); texts_restore(l, text_lo); continue } }
				} else if vk == .Array && is_cell(f.val) {
					ch, n, ok := open_array(l, f.val); if !ok { return }
					writable := 0; for &fld in si.fields { if .Read_Only not_in fld.flags { writable += 1 } }
					keep := n if (si.capture_idx >= 0 || si.forbid_extra) else min(n, writable)
					ref := f.val.(rules.Node_Ref); fi, kbuf := 0, [24]u8{}
					for k in 0 ..< keep {
						_, vn, np := tape.next_child({doc = ref.doc}, &ch); if np != .Found { l.oom = true; return }
						ev := rules.Value(rules.Node_Ref{ref.doc, vn})
						for fi < len(si.fields) && (.Read_Only in si.fields[fi].flags) { fi += 1 }
						e := Obj_Entry{key_at = value_offset(ev), val = ev}
						if fi < len(si.fields) { e.key = si.fields[fi].name; fi += 1 } else {
							at_text := len(l.texts)
							if _, terr := append(&l.texts, strconv.write_int(kbuf[:], i64(k + 1), 10)); terr != nil { l.oom = true; return }
							e.key, e.cap_only = string(l.texts[at_text:]), true
						}
						if !push_oom(&l.oom, &l.entries, e) { return }
					}
				} else { _ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "object"}); continue }
				if !budget_enter(&l.budget, at) || !budget_step(&l.budget, at) { return }
				when PARTIAL {
					if node_open && l.partial != nil && l.partial.has_dangling_key && is_innermost_open(l, f.val) {
						if !check_dangling_struct_key(l, si, l.entries[lo:], f.tag) { resize(&l.entries, lo); texts_restore(l, text_lo); budget_leave(&l.budget); continue }
					}
				}
				if f.patch_node != nil { f.patch_node.struct_idx = tn.struct_idx }
				seen := len(l.seen); if !push_oom(&l.oom, &l.seen, Fields_Set{}) { return }
				open_flag: Frame_Flags = {.Open} if (PARTIAL && node_open) else {}
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Struct_Finish, flags = open_flag, node_idx = f.node_idx, val = f.val, dest = f.dest, si = si, seen = i32(seen), patch_node = f.patch_node, start_fails = l.fail_count, at = at}) { return }
				if f.patch_node == nil && !node_open && len(si.validators) > 0 { l.observers += 1 }
				if len(l.entries) > lo {
					if !push_oom(&l.oom, &stack, Load_Frame{kind = .Struct_Entries, flags = open_flag, si = si, dest = f.dest, seen = i32(seen), lo = lo, idx = lo, hi = len(l.entries), text_lo = text_lo, patch_existing = f.patch_existing, patch_node = f.patch_node, tag = f.tag}) { return }
				} else {
					texts_restore(l, text_lo)
				}
			case .Slice, .Dynamic, .Array, .Fixed_List:
				elems, is_list := f.val.([]rules.Value); n: int; ch: tape.Children
				if is_list { n = len(elems) } else if vk == .Array { ok: bool; ch, n, ok = open_array(l, f.val); if !ok { return } } else if l.policy == .Group && vk != .Null { n = 1 } else {
					_ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "array"}); continue
				}
				if !budget_enter(&l.budget, at) || !budget_step(&l.budget, at) { return }
				if PARTIAL && node_open {
					if (tn.kind == .Array || tn.kind == .Fixed_List) && n > tn.count {
						if !loader_fail(l, .Too_Many, at) { budget_leave(&l.budget); continue }
					} else if !check_max_count_leaf(l.plan, rule_idx, u64(n), false, at, l.steps[:], l.sink, &l.first, &l.oom, l.out, l.scratch, l.silent, l.secret_depth > 0) {
						l.fail_count += 1; if loader_stopped(l) { budget_leave(&l.budget); continue }
					}
				} else if (tn.kind == .Array && n < tn.count) || ((tn.kind == .Array || tn.kind == .Fixed_List) && n > tn.count) {
					if !loader_fail(l, .Too_Few if n < tn.count else .Too_Many, at) { budget_leave(&l.budget); continue }
				} else if !check_count_leaf(l.plan, rule_idx, u64(n), false, at, l.steps[:], l.sink, &l.first, &l.oom, l.out, l.scratch, l.silent, l.secret_depth > 0) {
					l.fail_count += 1; if loader_stopped(l) { budget_leave(&l.budget); continue }
				}
				ctn := &l.plan.nodes[tn.child]; elem_base, decode_n := uintptr(f.dest), n
				#partial switch tn.kind {
				case .Slice, .Dynamic:
					if tn.kind == .Dynamic { (^runtime.Raw_Dynamic_Array)(f.dest).allocator = l.allocator }
					if n > 0 {
						raw, aerr := runtime.mem_alloc(n * max(ctn.size, 1), ctn.align, l.allocator); if aerr != nil { l.oom = true; return }
						elem_base = uintptr(raw_data(raw))
						if tn.kind == .Slice { (^runtime.Raw_Slice)(f.dest)^ = {raw_data(raw), n} } else { (^runtime.Raw_Dynamic_Array)(f.dest)^ = {raw_data(raw), n, n, l.allocator} }
					}
				case .Array:      decode_n = min(n, tn.count)
				case .Fixed_List: decode_n = min(n, tn.count); (^int)(uintptr(f.dest) + tn.len_offset)^ = decode_n
				}
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Leave_Depth}) { return }
				if !node_open && (has_unique || tn.judged) && !push_oom(&l.oom, &stack, Load_Frame{kind = .Run_Judged, node_idx = f.node_idx, val = f.val, flags = {.Unique} if has_unique else {}}) { return }
				if decode_n > 0 {
					cur := i32(-1); if !is_list && vk == .Array { cur = i32(len(l.cursors)); if !push_oom(&l.oom, &l.cursors, ch) { return } }
					if !push_oom(&l.oom, &stack, Load_Frame{kind = .List_Elems, node_idx = tn.child, val = f.val, cur = cur, dest = rawptr(elem_base), hi = decode_n}) { return }
				}
			case .Map:
				if vk != .Object && !has_attributes(f.val) { _ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "object"}); continue }
				text_lo := texts_mark(l)
				lo, ok := extract_object(l, f.val); if !ok { resize(&l.entries, lo); texts_restore(l, text_lo); continue }
				if !budget_enter(&l.budget, at) || !budget_step(&l.budget, at) { return }
				when PARTIAL {
					if node_open && l.partial != nil && l.partial.has_dangling_key && is_innermost_open(l, f.val) {
						if !check_dangling_map_key(l, tn, l.entries[lo:]) { resize(&l.entries, lo); texts_restore(l, text_lo); budget_leave(&l.budget); continue }
					}
				}
				map_count_ok := check_max_count_leaf(l.plan, rule_idx, u64(len(l.entries) - lo), true, at, l.steps[:], l.sink, &l.first, &l.oom, l.out, l.scratch, l.silent, l.secret_depth > 0) if (PARTIAL && node_open) else check_count_leaf(l.plan, rule_idx, u64(len(l.entries) - lo), true, at, l.steps[:], l.sink, &l.first, &l.oom, l.out, l.scratch, l.silent, l.secret_depth > 0)
				if !map_count_ok {
					l.fail_count += 1; if loader_stopped(l) { resize(&l.entries, lo); texts_restore(l, text_lo); budget_leave(&l.budget); continue }
				}
				(^runtime.Raw_Map)(f.dest).allocator = l.allocator
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Leave_Depth}) { return }
				if !node_open && tn.judged && !push_oom(&l.oom, &stack, Load_Frame{kind = .Run_Judged, node_idx = f.node_idx, val = f.val}) { return }
				if len(l.entries) > lo {
					open_flag: Frame_Flags = {.Open} if (PARTIAL && node_open) else {}
					if !push_oom(&l.oom, &stack, Load_Frame{kind = .Map_Entries, flags = open_flag, node_idx = f.node_idx, dest = f.dest, lo = lo, idx = lo, hi = len(l.entries), text_lo = text_lo}) { return }
				} else {
					texts_restore(l, text_lo)
				}
			case .Custom:
				ctn := &l.plan.nodes[tn.child]
				cbuf, cerr := runtime.mem_alloc(max(ctn.size, 1), ctn.align, l.scratch); if cerr != nil { l.oom = true; return }
				if !node_open && tn.judged && !push_oom(&l.oom, &stack, Load_Frame{kind = .Run_Judged, node_idx = f.node_idx, val = f.val}) { return }
				saved := l.allocator; l.allocator = l.scratch
				custom_flags: Frame_Flags = {.Scratch_Out} if saved.procedure == l.scratch.procedure && saved.data == l.scratch.data else {}
				if PARTIAL && node_open { custom_flags += {.Open} }
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Custom_Finish, node_idx = f.node_idx, dest = f.dest, val_buf = raw_data(cbuf), flags = custom_flags, at = at, start_fails = l.fail_count}) ||
				   !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = tn.child, val = f.val, dest = raw_data(cbuf), field_rule_idx = rule_idx, at = at, flags = f.flags & {.Cell}}) { l.allocator = saved; return }
				l.observers += 1
			case .Union: decode_union_push(l, &stack, f.node_idx, tn, f.val, f.dest, rule_idx, at, .Cell in f.flags, PARTIAL)
			case:       decode_scalar(l, tn, f.val, f.dest, rule_idx, .Not_Null in f.flags, at, .Cell in f.flags, PARTIAL); if !loader_stopped(l) && tn.judged && !node_open && !run_node_judged(l, tn, false, f.val) { l.fail_count += 1 }
			}
		}
	}
}

// The plan node of a value read only for the repeated keys `.Refuse` refuses in it.
@(private)
SKIP_NODE :: i32(-1)

// Members of no struct, which every key misses.
@(private, rodata)
SKIPPED_MEMBERS := Struct_Info{capture_idx = -1, capture_node = -1}

@(private)
skip_value :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, v: rules.Value, $PARTIAL: bool) {
	#partial switch rules.value_kind(v) {
	case .Object:
		text_lo := texts_mark(l)
		lo, ok := extract_object(l, v)
		when PARTIAL {
			if ok && l.policy == .Refuse && l.partial != nil && l.partial.has_dangling_key && is_innermost_open(l, v) {
				if !check_dangling_dup_only(l, l.entries[lo:]) {
					resize(&l.entries, lo); texts_restore(l, text_lo); return
				}
			}
		}
		if ok && len(l.entries) > lo {
			_ = push_oom(&l.oom, stack, Load_Frame{kind = .Struct_Entries, si = &SKIPPED_MEMBERS, lo = lo, idx = lo, hi = len(l.entries), text_lo = text_lo})
		} else {
			resize(&l.entries, lo); texts_restore(l, text_lo)
		}
	case .Array:
		if elems, is_list := v.([]rules.Value); is_list {
			_ = push_oom(&l.oom, stack, Load_Frame{kind = .List_Elems, node_idx = SKIP_NODE, val = v, hi = len(elems)}); return
		}
		ch, n, ok := open_array(l, v); if !ok || n == 0 { return }
		cur := i32(len(l.cursors))
		if push_oom(&l.oom, &l.cursors, ch) { _ = push_oom(&l.oom, stack, Load_Frame{kind = .List_Elems, node_idx = SKIP_NODE, val = v, cur = cur, hi = n}) }
	}
}

@(private)
decode_union_push :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, node_idx: i32, tn: ^Type_Node, v: rules.Value, dest: rawptr, rule_idx: i32, at: u64, cell: bool, $PARTIAL: bool) {
	u, vk := &l.plan.unions[tn.union_idx], rules.value_kind(v)
	if vk == .Null || is_empty_cell(v) {
		if !reads_attributes(l, node_idx, v) { if l.oom { return }; if u.no_nil { _ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "non-null"}) }; return }
		vk = .Object
	}
	if u.mode == .Tag && vk == .Object && u.tag_key != "" {
		text_lo := texts_mark(l)
		lo, ok := extract_object(l, v); if !ok { resize(&l.entries, lo); texts_restore(l, text_lo); return }
		buf: [128]u8 = ---
		saw_tag := false
		for e in l.entries[lo:] {
			if e.key != u.tag_key { continue }
			saw_tag = true
			ts, _, tok := extract_string(l, e.val, buf[:], e.cell); if !tok { break }
			for arm in u.arms {
				if !arm.is_struct || arm.name != ts { continue }
				// A struct arm reads the members found here, any other its own.
				listed := l.plan.nodes[arm.node].kind == .Struct; if !listed { resize(&l.entries, lo); texts_restore(l, text_lo) }
				push_arm(l, stack, node_idx, tn, u, arm, v, dest, rule_idx, at, false, PARTIAL, tn.union_idx + 1, listed, lo, text_lo); return
			}
			break
		}
		when PARTIAL {
			if !saw_tag && val_is_open(l, v) {
				if l.policy == .Refuse && l.partial != nil && l.partial.has_dangling_key && is_innermost_open(l, v) {
					_ = check_dangling_dup_only(l, l.entries[lo:])
				}
				resize(&l.entries, lo); texts_restore(l, text_lo)
				return
			}
		}
		resize(&l.entries, lo); texts_restore(l, text_lo)
		_ = loader_fail(l, .No_Arm, at); return
	}
	if u.mode == .Tag {
		first_match, kind_matches := -1, 0
		for arm, ai in u.arms { if arm_matches_kind(l.plan, arm.node, vk) { if first_match < 0 { first_match = ai }; kind_matches += 1 } }
		if kind_matches == 0 { _ = loader_fail(l, .No_Arm, at); return }
		if kind_matches == 1 { push_arm(l, stack, node_idx, tn, u, u.arms[first_match], v, dest, rule_idx, at, cell, PARTIAL); return }
	}
	if key, keyed := arm_key(v, node_idx, rule_idx); keyed {
		if arm, known := l.arms[key]; known { union_chosen(l, stack, node_idx, tn, u, arm, v, dest, rule_idx, at, cell, PARTIAL); return }
	}
	probe_buf, perr := runtime.mem_alloc(max(tn.size, 1), tn.align, l.scratch); if perr != nil { l.oom = true; return }
	if !push_oom(&l.oom, stack, Load_Frame{kind = .Union_Probe, node_idx = node_idx, val = v, dest = dest, field_rule_idx = rule_idx, at = at, flags = cell_flags(cell), idx = -1, fi = -1, val_buf = raw_data(probe_buf)}) { return }
	saved := Probe{first = l.first, sink = l.sink, allocator = l.allocator, fail_count = l.fail_count, frame = len(stack) - 1, steps = len(l.steps), secret_depth = l.secret_depth, observers = l.observers, entries = len(l.entries), texts = len(l.texts), seen = len(l.seen), cursors = len(l.cursors), depth = l.budget.depth, silent = l.silent}
	if !push_oom(&l.oom, &l.probes, saved) { return }
	l.first, l.sink, l.allocator, l.silent = {}, nil, l.scratch, true
}

// Steps the union probe on top of `stack`: counts the arm that just ran, starts the next one, or, once the arms
// decide, restores the loader and reads the value through the chosen arm.
@(private)
union_probe_next :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, $PARTIAL: bool) {
	top, p := &stack[len(stack) - 1], &l.probes[len(l.probes) - 1]
	tn := &l.plan.nodes[top.node_idx]; u := &l.plan.unions[tn.union_idx]
	if top.idx >= 0 && !p.failed { if top.fi < 0 { top.fi = i32(top.idx) }; top.hi += 1 }
	p.failed = false
	if top.hi == 0 || (u.mode == .One_Match && top.hi == 1) {
		// A null reaches a probe only as an element with attributes.
		vk := rules.value_kind(top.val); if vk == .Null { vk = .Object }
		for top.idx += 1; top.idx < len(u.arms); top.idx += 1 { if u.mode != .Tag || arm_matches_kind(l.plan, u.arms[top.idx].node, vk) { break } }
		if top.idx < len(u.arms) {
			mem.zero(top.val_buf, max(tn.size, 1))
			_ = push_oom(&l.oom, stack, Load_Frame{kind = .Node, node_idx = u.arms[top.idx].node, val = top.val, dest = top.val_buf, field_rule_idx = top.field_rule_idx, at = top.at, flags = top.flags & {.Cell}})
			return
		}
	}
	f := pop(stack); probe_restore(l, pop(&l.probes))
	arm := NO_ARM if f.hi == 0 else (MANY_ARMS if f.hi > 1 && u.mode == .One_Match else f.fi)
	if key, keyed := arm_key(f.val, f.node_idx, f.field_rule_idx); keyed {
		if _, merr := map_insert(&l.arms, key, arm); merr != nil { l.oom = true; return }
	}
	union_chosen(l, stack, f.node_idx, tn, u, arm, f.val, f.dest, f.field_rule_idx, f.at, .Cell in f.flags, PARTIAL)
}

@(private)
probe_restore :: proc(l: ^Loader, p: Probe) { l.first, l.sink, l.allocator, l.silent, l.fail_count = p.first, p.sink, p.allocator, p.silent, p.fail_count }

// Drops what the failed arm of the innermost probe left on the stack, so that the probe tries its next arm. False
// when no probe is open, or when the load stops whatever an arm does.
@(private)
probe_unwind :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame) -> bool {
	if len(l.probes) == 0 || l.oom || l.budget.exceeded.kind != .None { return false }
	p := &l.probes[len(l.probes) - 1]
	resize(stack, p.frame + 1); resize(&l.steps, p.steps); resize(&l.entries, p.entries); resize(&l.texts, p.texts); resize(&l.seen, p.seen); resize(&l.cursors, p.cursors)
	l.first, l.allocator, l.secret_depth, l.observers, l.budget.depth, p.failed = {}, l.scratch, p.secret_depth, p.observers, p.depth, true
	return true
}

@(private)
arm_key :: proc "contextless" (v: rules.Value, union_node, rule_idx: i32) -> (Arm_Key, bool) {
	ref, is_ref := v.(rules.Node_Ref); if !is_ref || ref.doc == nil { return {}, false }
	return {ref.doc, ref.node, union_node, rule_idx}, true
}

// Reads `v` through the arm a probe chose. Inside a probe where no frame the probes pushed reads the decoded value,
// the arm stands as read, since its verdict is known.
@(private)
union_chosen :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, node_idx: i32, tn: ^Type_Node, u: ^Union_Info, arm: i32, v: rules.Value, dest: rawptr, rule_idx: i32, at: u64, cell: bool, $PARTIAL: bool) {
	switch arm {
	case NO_ARM:    _ = loader_fail(l, .No_Arm, at)
	case MANY_ARMS: if !(PARTIAL && val_is_open(l, v)) { _ = loader_fail(l, .Many_Arms, at) }
	case:
		if len(l.probes) == 0 || l.observers > l.probes[0].observers { push_arm(l, stack, node_idx, tn, u, u.arms[arm], v, dest, rule_idx, at, cell, PARTIAL); return }
		if tn.judged && !(PARTIAL && val_is_open(l, v)) { _ = push_oom(&l.oom, stack, Load_Frame{kind = .Run_Judged, node_idx = node_idx, val = v}) }
	}
}

@(private)
push_arm :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, node_idx: i32, tn: ^Type_Node, u: ^Union_Info, arm: Union_Arm, v: rules.Value, dest: rawptr, rule_idx: i32, at: u64, cell: bool, $PARTIAL: bool, tag := i32(0), listed := false, lo := 0, text_lo := i32(-1)) {
	if tn.judged && !(PARTIAL && val_is_open(l, v)) && !push_oom(&l.oom, stack, Load_Frame{kind = .Run_Judged, node_idx = node_idx, val = v}) { return }
	// The tag goes first, so that a value the arm fails part way through is freed as that arm's.
	if u.tag_size > 0 { tv := arm.tag_value; mem.copy(rawptr(uintptr(dest) + u.tag_offset), &tv, u.tag_size) }
	_ = push_oom(&l.oom, stack, Load_Frame{kind = .Node, node_idx = arm.node, val = v, dest = dest, field_rule_idx = rule_idx, tag = tag, text_lo = text_lo, at = at, flags = cell_flags(cell) + ({.Listed} if listed else {}), lo = lo})
}

@(private)
arm_matches_kind :: proc(plan: ^Type_Plan, node_idx: i32, vk: rules.Value_Kind) -> bool {
	for cur := node_idx; cur >= 0; {
		tn := &plan.nodes[cur]
		#partial switch tn.kind {
		case .Maybe, .Ptr, .Custom:                             cur = tn.child; continue
		case .Struct, .Map:                                     return vk == .Object
		case .Slice, .Dynamic, .Array, .Fixed_List, .Bit_Set:   return vk == .Array
		case .Bool, .Bool_Wide:                                 return vk == .True || vk == .False
		case .I8 ..= .F64, .Number_Text:                        return vk == .Number
		case .Decimal, .Time:                                   return vk == .Number || vk == .String
		case .Bytes:                                            return vk == .String || vk == .Bytes
		case .String, .Cstring, .Email, .Uuid, .Base64, .Hex:   return vk == .String
		case .Enum:                                             return vk == .String if plan.enums[tn.enum_idx].by_name else vk == .Number
		case .Raw, .Value:                                      return true
		}
		break
	}
	return false
}

// Whether node `node_idx` reads an element with attributes and no content, as the struct or map they make.
@(private)
reads_attributes :: proc(l: ^Loader, node_idx: i32, v: rules.Value) -> bool {
	if !has_attributes(v) { return false }
	plan := l.plan
	n := len(plan.nodes)
	if node_idx < 0 || int(node_idx) >= n { return false }
	seen_inline: [4]u64
	seen_words := (n + 63) / 64
	seen: []u64
	if seen_words <= len(seen_inline) {
		seen = seen_inline[:seen_words]
	} else {
		var_seen, serr := make([]u64, seen_words, l.scratch)
		if serr != nil { l.oom = true; return false }
		seen = var_seen
	}
	stack_inline: [32]i32 = ---
	stack_n := 0
	stack_dyn: [dynamic]i32
	stack_dyn.allocator = l.scratch
	push_node :: proc(idx: i32, seen: []u64, inline: []i32, n: ^int, dyn: ^[dynamic]i32, oom: ^bool) -> bool {
		if idx < 0 { return true }
		word, bit := uint(idx) >> 6, u64(1) << (uint(idx) & 63)
		if seen[word] & bit != 0 { return true }
		seen[word] |= bit
		if cap(dyn^) == 0 {
			if n^ < len(inline) { inline[n^] = idx; n^ += 1; return true }
			if reserve(dyn, len(inline) * 2) != nil { oom^ = true; return false }
			if _, err := append(dyn, ..inline[:n^]); err != nil { oom^ = true; return false }
		}
		if _, err := append(dyn, idx); err != nil { oom^ = true; return false }
		return true
	}
	if !push_node(node_idx, seen, stack_inline[:], &stack_n, &stack_dyn, &l.oom) { return false }
	for {
		cur: i32
		if cap(stack_dyn) > 0 {
			if len(stack_dyn) == 0 { break }
			cur = pop(&stack_dyn)
		} else {
			if stack_n == 0 { break }
			stack_n -= 1; cur = stack_inline[stack_n]
		}
		tn := &plan.nodes[cur]
		#partial switch tn.kind {
		case .Maybe, .Ptr, .Custom:
			if !push_node(tn.child, seen, stack_inline[:], &stack_n, &stack_dyn, &l.oom) { return false }
		case .Struct, .Map:
			return true
		case .Union:
			for arm in plan.unions[tn.union_idx].arms {
				if !push_node(arm.node, seen, stack_inline[:], &stack_n, &stack_dyn, &l.oom) { return false }
			}
		}
	}
	return false
}

@(private)
run_node_judged :: proc(l: ^Loader, tn: ^Type_Node, unique: bool, v: rules.Value) -> bool {
	if l.judging == nil { return true }
	j := judged_of(l.judging, tn.type, unique); if j == nil && unique { j = judged_of(l.judging, tn.type, false) }; if j == nil { return true }
	return run_judged_on_value(j, v, l.policy, l.budget.limit, l.steps[:], l.sink, &l.first, &l.oom, &l.budget.exceeded, l.out, l.scratch, l.silent, l.secret_depth > 0)
}
