// Union arm probing/dispatch, skipped-value duplicate checking, attribute detection, and applicator hooks for document loading.
package model

import "base:runtime"
import "core:mem"
import "stury:lib/ops/typed"
import "stury:lib/schema/rules"

// The plan node of a value read only for the repeated keys `.Refuse` refuses in it.
@(private)
SKIP_NODE :: i32(-1)

// Members of no struct, which every key misses.
@(private = "file", rodata)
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

@(private = "file")
arm_key :: proc "contextless" (v: rules.Value, union_node, rule_idx: i32) -> (Arm_Key, bool) {
	ref, is_ref := v.(rules.Node_Ref); if !is_ref || ref.doc == nil { return {}, false }
	return {ref.doc, ref.node, union_node, rule_idx}, true
}

// Reads `v` through the arm a probe chose. Inside a probe where no frame the probes pushed reads the decoded value,
// the arm stands as read, since its verdict is known.
@(private = "file")
union_chosen :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, node_idx: i32, tn: ^Type_Node, u: ^Union_Info, arm: i32, v: rules.Value, dest: rawptr, rule_idx: i32, at: u64, cell: bool, $PARTIAL: bool) {
	switch arm {
	case NO_ARM:    _ = loader_fail(l, .No_Arm, at)
	case MANY_ARMS: if !(PARTIAL && val_is_open(l, v)) { _ = loader_fail(l, .Many_Arms, at) }
	case:
		if len(l.probes) == 0 || l.observers > l.probes[0].observers { push_arm(l, stack, node_idx, tn, u, u.arms[arm], v, dest, rule_idx, at, cell, PARTIAL); return }
		if tn.judged && !(PARTIAL && val_is_open(l, v)) { _ = push_oom(&l.oom, stack, Load_Frame{kind = .Run_Judged, node_idx = node_idx, val = v}) }
	}
}

@(private = "file")
push_arm :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, node_idx: i32, tn: ^Type_Node, u: ^Union_Info, arm: Union_Arm, v: rules.Value, dest: rawptr, rule_idx: i32, at: u64, cell: bool, $PARTIAL: bool, tag := i32(0), listed := false, lo := 0, text_lo := i32(-1)) {
	if tn.judged && !(PARTIAL && val_is_open(l, v)) && !push_oom(&l.oom, stack, Load_Frame{kind = .Run_Judged, node_idx = node_idx, val = v}) { return }
	// The tag goes first, so that a value the arm fails part way through is freed as that arm's.
	if u.tag_size > 0 { typed.write_size(uintptr(dest) + u.tag_offset, u64(arm.tag_value), u.tag_size) }
	_ = push_oom(&l.oom, stack, Load_Frame{kind = .Node, node_idx = arm.node, val = v, dest = dest, field_rule_idx = rule_idx, tag = tag, text_lo = text_lo, at = at, flags = cell_flags(cell) + ({.Listed} if listed else {}), lo = lo})
}

@(private = "file")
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
