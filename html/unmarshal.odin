package html

import "base:intrinsics"
import "base:runtime"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Iterative zero-recursion HTML5 typed unmarshaler (`unmarshal` / `unmarshal_fragment`).

Unmarshal_Options :: typed.Unmarshal_Options
Typed_Refusal :: typed.Typed_Refusal

@(require_results)
unmarshal :: proc(src: []u8, target: ^$T, spec := Spec.Html, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_into(src, target, T, spec, {}, read, opts, allocator)
}

@(require_results)
unmarshal_fragment :: proc(src: []u8, target: ^$T, fopts := Fragment_Options{}, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_into(src, target, T, .Fragment, fopts, read, opts, allocator)
}

@(private)
unmarshal_into :: proc(src: []u8, target: rawptr, T: typeid, spec: Spec, fopts: Fragment_Options, read: Unmarshal_Options, opts: Options, caller: runtime.Allocator) -> tape.Error {
	if read.path != nil {
		clear(read.path)
		if read.path.allocator.procedure == nil { read.path.allocator = caller }
	}
	if spec > max(Spec) { return tape.Bad_Option{"spec"} }
	if e := tape.options_refused(&FORMATS[spec], opts); e != nil { return e }
	if target == nil { return tape.Bad_Option{"target"} }
	if opts.pieces != nil { return tape.Bad_Option{"pieces"} }
	if read.plan != nil && (read.plan.type != T || read.plan.tag != TAG) { return tape.Bad_Option{"plan"} }

	arena := new(runtime.Arena, caller) or_return
	defer free(arena, caller)
	runtime.arena_init(arena, 0, caller) or_return
	defer runtime.arena_destroy(arena)
	scratch := runtime.arena_allocator(arena)

	doc: tape.Document
	err: tape.Error
	if spec == .Fragment && (fopts.context_name != "" || fopts.scripting || fopts.context_namespace != .Html) {
		doc, err = build_as_inner(src, spec, opts, fopts, scratch)
	} else {
		doc, err = build(src, spec, opts, scratch)
	}
	if err != nil { return err }
	if len(doc.nodes) == 0 { return nil }

	cx := Unmarshal_Cx{doc = &doc, read = read, opts = opts, caller = caller, tmp = scratch}
	return unmarshal_root(&cx, target, T)
}

@(private)
Path_Node :: struct { parent: int, step: tape.Step }
@(private)
Trial_Block :: struct { ptr: rawptr, size, align: int }
@(private)
Trial_Container :: struct { raw: rawptr, is_map: bool }
@(private)
Trial_Alloc :: struct { backing: runtime.Allocator, blocks: [dynamic]Trial_Block, oom: bool }

@(private)
Field_Plan :: struct {
	name:      string,
	raw_name:  string,
	type:      ^runtime.Type_Info,
	offset:    uintptr,
	hash:      u64,
	is_list:   bool,
	need_all:  bool,
	is_scalar: bool,
	required:  bool,
	skip:      bool,
}

@(private)
Struct_Plan :: struct {
	info:           ^runtime.Type_Info_Struct,
	fields:         []Field_Plan,
	slots:          []i32,
	slot_mask:      u64,
	req_mask:       u64,
	text_field:     i32,
	has_wide_req:   bool,
	has_multi_text: bool,
}

@(private)
Group_Link :: struct {
	val:  tape.Node_Index,
	next: u32,
}

@(private)
Union_Trial :: struct {
	val_node:    tape.Node_Index,
	group_lo:    u32,
	group_len:   u32,
	dst:         rawptr,
	ti:          ^runtime.Type_Info_Union,
	ti_size, path_idx, stack_base, next_var, path_len: int,
	work:        []u8,
	alloc:       ^Trial_Alloc,
	containers:  [dynamic]Trial_Container,
	in_group:    bool,
}

@(private)
Unmarshal_Cx :: struct {
	doc:        ^tape.Document,
	read:       Unmarshal_Options,
	opts:       Options,
	caller:     runtime.Allocator,
	tmp:        runtime.Allocator,
	buf:        [dynamic]u8,
	path_nodes: [dynamic]Path_Node,
	trials:     [dynamic]Union_Trial,
	plans:      [dynamic]Struct_Plan,
	group_pool: [dynamic]tape.Node_Index,
	links:      [dynamic]Group_Link,
}

@(private)
Unmarshal_Frame :: struct {
	val_node:  tape.Node_Index,
	group_lo:  u32,
	group_len: u32,
	dst:       rawptr,
	ti:        ^runtime.Type_Info,
	path_idx:  int,
	in_group:  bool,
}

@(private)
push_path_node :: proc(cx: ^Unmarshal_Cx, parent: int, step: tape.Step) -> int {
	if cx.read.path == nil { return -1 }
	idx := len(cx.path_nodes)
	if _, err := append(&cx.path_nodes, Path_Node{parent, step}); err != nil { return -1 }
	return idx
}

@(private)
caller_alloc :: #force_inline proc "contextless" (cx: ^Unmarshal_Cx) -> runtime.Allocator {
	return runtime.Allocator{trial_alloc_proc, cx.trials[len(cx.trials) - 1].alloc} if len(cx.trials) > 0 else cx.caller
}

@(private)
trial_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	ta := (^Trial_Alloc)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		res, err := ta.backing.procedure(ta.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err != nil { return nil, err }
		if size > 0 {
			if _, perr := append(&ta.blocks, Trial_Block{raw_data(res), size, alignment}); perr != nil {
				_, _ = ta.backing.procedure(ta.backing.data, .Free, 0, 0, raw_data(res), size, loc)
				ta.oom = true
				return nil, .Out_Of_Memory
			}
		}
		return res, nil
	case .Resize, .Resize_Non_Zeroed:
		res, err := ta.backing.procedure(ta.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err != nil { return nil, err }
		if old_memory != nil {
			for &b, idx in ta.blocks {
				if b.ptr == old_memory {
					if size == 0 { unordered_remove(&ta.blocks, idx) } else { b = {raw_data(res), size, alignment} }
					return res, nil
				}
			}
		}
		if size > 0 {
			if _, perr := append(&ta.blocks, Trial_Block{raw_data(res), size, alignment}); perr != nil {
				if old_memory == nil { _, _ = ta.backing.procedure(ta.backing.data, .Free, 0, 0, raw_data(res), size, loc) }
				ta.oom = true
				return res if old_memory != nil else nil, .Out_Of_Memory
			}
		}
		return res, nil
	case .Free:
		if old_memory != nil {
			for b, idx in ta.blocks { if b.ptr == old_memory { unordered_remove(&ta.blocks, idx); break } }
		}
		return ta.backing.procedure(ta.backing.data, mode, size, alignment, old_memory, old_size, loc)
	case .Free_All, .Query_Features, .Query_Info:
		return ta.backing.procedure(ta.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	return nil, .Mode_Not_Implemented
}

@(private)
rollback_trial_allocs :: proc(tr: ^Union_Trial) {
	if tr.alloc != nil {
		#reverse for b in tr.alloc.blocks { runtime.mem_free_with_size(b.ptr, b.size, tr.alloc.backing) }
		clear(&tr.alloc.blocks)
		tr.alloc.oom = false
	}
	clear(&tr.containers)
}

@(private)
set_union_tag :: proc "contextless" (dst: rawptr, info: ^runtime.Type_Info_Union, ti_size: int, tag_val: u64) {
	if info.tag_type == nil || info.tag_offset >= uintptr(ti_size) { return }
	p := rawptr(uintptr(dst) + uintptr(info.tag_offset))
	switch info.tag_type.size {
	case 1: (^u8)(p)^ = u8(tag_val)
	case 2: (^u16)(p)^ = u16(tag_val)
	case 4: (^u32)(p)^ = u32(tag_val)
	case 8: (^u64)(p)^ = tag_val
	}
}

@(private)
push_union_variant :: proc(cx: ^Unmarshal_Cx, tr: ^Union_Trial, vi: int, stack: ^[dynamic]Unmarshal_Frame) -> runtime.Allocator_Error {
	intrinsics.mem_zero(raw_data(tr.work), tr.ti_size)
	set_union_tag(raw_data(tr.work), tr.ti, tr.ti_size, u64(vi) if tr.ti.no_nil else u64(vi + 1))
	append(stack, Unmarshal_Frame{
		val_node = tr.val_node, group_lo = tr.group_lo, group_len = tr.group_len, dst = raw_data(tr.work),
		ti = tr.ti.variants[vi], path_idx = tr.path_idx, in_group = tr.in_group,
	}) or_return
	return nil
}

@(private)
unmarshal_root :: proc(cx: ^Unmarshal_Cx, target: rawptr, T: typeid) -> tape.Error {
	cx.buf.allocator, cx.path_nodes.allocator, cx.trials.allocator = cx.tmp, cx.tmp, cx.tmp
	cx.plans.allocator, cx.group_pool.allocator, cx.links.allocator = cx.tmp, cx.tmp, cx.tmp
	stack := make([dynamic]Unmarshal_Frame, 0, 16, cx.tmp) or_return
	defer for &tr in cx.trials { rollback_trial_allocs(&tr) }
	append(&stack, Unmarshal_Frame{val_node = tape.ROOT, dst = target, ti = type_info_of(T), path_idx = -1}) or_return

	for len(stack) > 0 {
		fr := pop(&stack)
		err := step_unmarshal(cx, &fr, &stack)
		if err != nil {
			f, is_f := err.(tape.Fault)
			can_retry := is_f && f.kind == .Refused && Typed_Refusal(f.detail) != .None && len(cx.trials) > 0
			for can_retry && len(cx.trials) > 0 {
				tr := &cx.trials[len(cx.trials) - 1]
				if len(stack) > tr.stack_base { resize(&stack, tr.stack_base) }
				rollback_trial_allocs(tr)
				if len(cx.path_nodes) > tr.path_len { resize(&cx.path_nodes, tr.path_len) }
				if tr.next_var < len(tr.ti.variants) {
					vi := tr.next_var
					tr.next_var += 1
					push_union_variant(cx, tr, vi, &stack) or_return
					err = nil
					break
				}
				v_idx, p_idx := tr.val_node, tr.path_idx
				_ = pop(&cx.trials)
				err = refuse_typed(cx, cx.doc.nodes[v_idx].lo, .No_Arm)
				fr.path_idx = p_idx
			}
			if err != nil {
				if cx.read.path != nil {
					for cur := fr.path_idx; cur >= 0 && cur < len(cx.path_nodes); cur = cx.path_nodes[cur].parent {
						_, _ = inject_at(cx.read.path, 0, cx.path_nodes[cur].step)
					}
				}
				return err
			}
		}
		for len(cx.trials) > 0 && len(stack) == cx.trials[len(cx.trials) - 1].stack_base {
			tr := pop(&cx.trials)
			next_alloc := caller_alloc(cx)
			work_lo := uintptr(raw_data(tr.work))
			work_hi := work_lo + uintptr(tr.ti_size)
			for tc in tr.containers {
				if tc.is_map { ((^runtime.Raw_Map)(tc.raw)).allocator = next_alloc } else { ((^runtime.Raw_Dynamic_Array)(tc.raw)).allocator = next_alloc }
			}
			intrinsics.mem_copy_non_overlapping(tr.dst, raw_data(tr.work), tr.ti_size)
			if len(cx.trials) > 0 {
				parent := &cx.trials[len(cx.trials) - 1]
				if tr.alloc != nil && len(tr.alloc.blocks) > 0 {
					if _, berr := append(&parent.alloc.blocks, ..tr.alloc.blocks[:]); berr != nil { rollback_trial_allocs(&tr); return berr }
					clear(&tr.alloc.blocks)
				}
				for tc in tr.containers {
					raw_ptr := tc.raw
					if uintptr(raw_ptr) >= work_lo && uintptr(raw_ptr) < work_hi { raw_ptr = rawptr(uintptr(tr.dst) + (uintptr(raw_ptr) - work_lo)) }
					if _, cerr := append(&parent.containers, Trial_Container{raw_ptr, tc.is_map}); cerr != nil { rollback_trial_allocs(&tr); return cerr }
				}
			}
		}
	}
	return nil
}

@(private)
group_pick :: #force_inline proc "contextless" (cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame) -> (tape.Node_Index, bool) {
	if !fr.in_group { return fr.val_node, true }
	if fr.group_len == 0 { return 0, false }
	if fr.group_len == 1 { return fr.val_node, true }
	elems := cx.group_pool[fr.group_lo:][:fr.group_len]
	return elems[0] if cx.opts.dups == .First else elems[len(elems) - 1], true
}

@(private)
step_unmarshal :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	ti := runtime.type_info_base(fr.ti)
	#partial switch info in ti.variant {
	case ^runtime.Type_Info_Struct:        return fill_struct(cx, fr, info, stack)
	case ^runtime.Type_Info_Dynamic_Array: return fill_dynamic_array(cx, fr, info, stack)
	case ^runtime.Type_Info_Slice:         return fill_slice(cx, fr, info, stack)
	case ^runtime.Type_Info_Array:         return fill_fixed_array(cx, fr, info, stack)
	case ^runtime.Type_Info_Map:           return fill_map(cx, fr, info, stack)
	case ^runtime.Type_Info_Pointer:       return fill_pointer(cx, fr, info, stack)
	case ^runtime.Type_Info_Union:         return fill_union(cx, fr, info, stack)
	}
	v, ok := group_pick(cx, fr)
	if !ok { return nil }
	return fill_scalar(cx, v, fr.dst, fr.ti)
}

@(private)
fnv1a_str :: #force_inline proc "contextless" (s: string) -> u64 {
	h := u64(0xcbf29ce484222325)
	for b in transmute([]u8)s {
		h = (h ~ u64(b)) * 0x100000001b3
	}
	return h
}

@(private)
get_struct_plan :: proc(cx: ^Unmarshal_Cx, info: ^runtime.Type_Info_Struct) -> (plan: ^Struct_Plan, err: runtime.Allocator_Error) {
	for &p in cx.plans {
		if p.info == info { return &p, nil }
	}
	n := int(info.field_count)
	fields := make([]Field_Plan, n, cx.tmp) or_return
	p := Struct_Plan{info = info, fields = fields, text_field = -1}
	for fi in 0 ..< n {
		name, req, skip := struct_field_name(info, fi)
		fti := info.types[fi]
		is_list := is_list_type(fti)
		_, is_union := runtime.type_info_base(fti).variant.(^runtime.Type_Info_Union)
		fields[fi] = {
			name      = name,
			raw_name  = info.names[fi],
			type      = fti,
			offset    = info.offsets[fi],
			hash      = fnv1a_str(name),
			is_list   = is_list,
			need_all  = is_list || is_union,
			is_scalar = is_scalar_type(fti),
			required  = req,
			skip      = skip,
		}
		if !skip {
			if req {
				if fi < 64 { p.req_mask |= u64(1) << uint(fi) } else { p.has_wide_req = true }
			}
			if name == tape.TEXT_KEY {
				if p.text_field < 0 { p.text_field = i32(fi) } else { p.has_multi_text = true }
			}
		}
	}
	if n > 8 {
		cap := 16
		for cap < n * 2 { cap *= 2 }
		slots := make([]i32, cap, cx.tmp) or_return
		for &s in slots { s = -1 }
		mask := u64(cap - 1)
		for fi in 0 ..< n {
			if fields[fi].skip { continue }
			idx := fields[fi].hash & mask
			for {
				cur := slots[idx]
				if cur < 0 {
					slots[idx] = i32(fi)
					break
				}
				if fields[cur].hash == fields[fi].hash && fields[cur].name == fields[fi].name {
					break
				}
				idx = (idx + 1) & mask
			}
		}
		p.slots, p.slot_mask = slots, mask
	}
	append(&cx.plans, p) or_return
	return &cx.plans[len(cx.plans) - 1], nil
}

@(private)
plan_find :: #force_inline proc "contextless" (plan: ^Struct_Plan, target: string) -> (int, bool) #no_bounds_check {
	if len(plan.slots) == 0 {
		for &f, i in plan.fields {
			if !f.skip && f.name == target { return i, true }
		}
		return -1, false
	}
	h := fnv1a_str(target)
	idx := h & plan.slot_mask
	for {
		fi := plan.slots[idx]
		if fi < 0 { return -1, false }
		f := &plan.fields[fi]
		if f.hash == h && f.name == target { return int(fi), true }
		idx = (idx + 1) & plan.slot_mask
	}
}

@(private)
mark_seen :: #force_inline proc "contextless" (idx: int, seen_mask: ^u64, seen_wide: []bool) {
	if idx < 64 {
		seen_mask^ |= u64(1) << uint(idx)
	} else {
		seen_wide[idx - 64] = true
	}
}

@(private)
fill_struct :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Struct, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	v, ok := group_pick(cx, fr)
	if !ok { return nil }
	if fr.ti.id == time.Time { return fill_scalar(cx, v, fr.dst, fr.ti) }
	plan := get_struct_plan(cx, info) or_return
	node := cx.doc.nodes[v]
	nfields := len(plan.fields)
	seen_mask: u64
	seen_wide: []bool
	if nfields > 64 {
		seen_wide = make([]bool, nfields - 64, cx.tmp) or_return
	}
	if node.kind == .Null {
		fill_struct_attributes(cx, fr, plan, v, &seen_mask, seen_wide) or_return
		return check_required_fields(cx, plan, seen_mask, seen_wide, node.lo)
	}
	if node.kind != .Object {
		if node.kind > .Plain { return refuse_typed(cx, node.lo, .Expected_Object) }
		has_text := plan.text_field >= 0
		if has_text {
			if !plan.has_multi_text {
				fi := int(plan.text_field)
				f := &plan.fields[fi]
				mark_seen(fi, &seen_mask, seen_wide)
				if err := fill_scalar(cx, v, rawptr(uintptr(fr.dst) + f.offset), f.type); err != nil {
					record_step(cx, tape.Step(tape.Name(f.raw_name)))
					return err
				}
			} else {
				for &f, fi in plan.fields {
					if f.skip || f.name != tape.TEXT_KEY { continue }
					mark_seen(fi, &seen_mask, seen_wide)
					if err := fill_scalar(cx, v, rawptr(uintptr(fr.dst) + f.offset), f.type); err != nil {
						record_step(cx, tape.Step(tape.Name(f.raw_name)))
						return err
					}
				}
			}
		}
		has_attr := false
		for af in tape.facts_of(cx.doc, v) { if af.kind == .Attribute { has_attr = true; break } }
		if !has_text && !has_attr { return refuse_typed(cx, node.lo, .Expected_Object) }
		fill_struct_attributes(cx, fr, plan, v, &seen_mask, seen_wide) or_return
		return check_required_fields(cx, plan, seen_mask, seen_wide, node.lo)
	}

	fill_struct_attributes(cx, fr, plan, v, &seen_mask, seen_wide) or_return

	Field_Slot :: struct { first, last, dup_key: tape.Node_Index, head, tail, count: u32 }
	slots_inline: [32]Field_Slot = ---
	order_inline: [32]i32 = ---
	slots: []Field_Slot
	order: []i32
	if nfields <= len(slots_inline) {
		slots = slots_inline[:nfields]
		order = order_inline[:nfields]
		intrinsics.mem_zero(raw_data(slots), nfields * size_of(Field_Slot))
	} else {
		slots = make([]Field_Slot, nfields, cx.tmp) or_return
		order = make([]i32, nfields, cx.tmp) or_return
	}
	order_n := 0
	all_scalar := true
	clear(&cx.links)

	for k, end := v + 1, tape.node_after(cx.doc, v); k < end; {
		val := tape.node_after(cx.doc, k)
		mname := read_token_tmp(cx, cx.doc.nodes[k]) or_return
		fidx, found := plan_find(plan, mname)
		if !found {
			if cx.read.refuse_unknown { return refuse_typed(cx, cx.doc.nodes[k].lo, .Unknown_Field, tape.Step(tape.Name(path_token_name(cx, cx.doc.nodes[k])))) }
			k = tape.node_after(cx.doc, val)
			continue
		}
		mark_seen(fidx, &seen_mask, seen_wide)
		slot := &slots[fidx]
		f := &plan.fields[fidx]
		if !f.is_scalar { all_scalar = false }
		if slot.count == 0 {
			slot.first = val
			slot.count = 1
			order[order_n] = i32(fidx)
			order_n += 1
		} else if slot.count == 1 {
			slot.dup_key = k
			if f.need_all {
				h1 := u32(len(cx.links) + 1)
				append(&cx.links, Group_Link{val = slot.first}) or_return
				h2 := u32(len(cx.links) + 1)
				append(&cx.links, Group_Link{val = val}) or_return
				cx.links[h1 - 1].next = h2
				slot.head, slot.tail = h1, h2
			} else {
				slot.last = val
			}
			slot.count = 2
		} else {
			if f.need_all {
				h := u32(len(cx.links) + 1)
				append(&cx.links, Group_Link{val = val}) or_return
				cx.links[slot.tail - 1].next = h
				slot.tail = h
			} else {
				slot.last = val
			}
			slot.count += 1
		}
		k = tape.node_after(cx.doc, val)
	}

	check_required_fields(cx, plan, seen_mask, seen_wide, node.lo) or_return

	if all_scalar {
		for oi := order_n - 1; oi >= 0; oi -= 1 {
			fidx := int(order[oi])
			slot := &slots[fidx]
			if slot.count > 1 && cx.opts.dups == .Refuse {
				return tape.Fault{at = cx.doc.nodes[slot.dup_key].lo, rules = &RULES, kind = .Duplicate_Key}
			}
		}
		for oi in 0 ..< order_n {
			fidx := int(order[oi])
			f := &plan.fields[fidx]
			slot := &slots[fidx]
			picked := slot.first if (slot.count == 1 || cx.opts.dups == .First) else slot.last
			if err := fill_scalar(cx, picked, rawptr(uintptr(fr.dst) + f.offset), f.type); err != nil {
				record_step(cx, tape.Step(tape.Name(f.raw_name)))
				return err
			}
		}
		return nil
	}

	for oi := order_n - 1; oi >= 0; oi -= 1 {
		fidx := int(order[oi])
		f := &plan.fields[fidx]
		slot := &slots[fidx]
		if slot.count > 1 && cx.opts.dups == .Refuse && !f.is_list {
			return tape.Fault{at = cx.doc.nodes[slot.dup_key].lo, rules = &RULES, kind = .Duplicate_Key}
		}
		child_path := push_path_node(cx, fr.path_idx, tape.Step(tape.Name(f.raw_name)))
		dst := rawptr(uintptr(fr.dst) + f.offset)
		if !f.need_all {
			picked := slot.first if (slot.count == 1 || cx.opts.dups == .First) else slot.last
			append(stack, Unmarshal_Frame{val_node = picked, dst = dst, ti = f.type, path_idx = child_path}) or_return
		} else if slot.count == 1 {
			append(stack, Unmarshal_Frame{val_node = slot.first, group_len = 1, dst = dst, ti = f.type, path_idx = child_path, in_group = true}) or_return
		} else {
			glo := u32(len(cx.group_pool))
			reserve(&cx.group_pool, len(cx.group_pool) + int(slot.count)) or_return
			for cur := slot.head; cur != 0; cur = cx.links[cur - 1].next {
				append(&cx.group_pool, cx.links[cur - 1].val) or_return
			}
			append(stack, Unmarshal_Frame{val_node = slot.first, group_lo = glo, group_len = slot.count, dst = dst, ti = f.type, path_idx = child_path, in_group = true}) or_return
		}
	}
	return nil
}

@(private)
check_required_fields :: proc(cx: ^Unmarshal_Cx, plan: ^Struct_Plan, seen_mask: u64, seen_wide: []bool, at: u64) -> tape.Error {
	if missing := plan.req_mask & ~seen_mask; missing != 0 {
		fi := int(intrinsics.count_trailing_zeros(missing))
		return refuse_typed(cx, at, .Missing_Field, tape.Step(tape.Name(plan.fields[fi].raw_name)))
	}
	if plan.has_wide_req {
		for fi in 64 ..< len(plan.fields) {
			f := &plan.fields[fi]
			if !f.skip && f.required && !seen_wide[fi - 64] {
				return refuse_typed(cx, at, .Missing_Field, tape.Step(tape.Name(f.raw_name)))
			}
		}
	}
	return nil
}

@(private)
fill_struct_attributes :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, plan: ^Struct_Plan, v: tape.Node_Index, seen_mask: ^u64, seen_wide: []bool) -> tape.Error {
	if len(cx.doc.facts) == 0 { return nil }
	facts := tape.facts_of(cx.doc, v)
	if len(facts) == 0 { return nil }
	for af in facts {
		if af.kind != .Attribute { continue }
		kt, vt := tape.attribute(cx.doc, af)
		aname := read_token_tmp(cx, kt) or_return
		if idx, found := plan_find(plan, aname); found {
			mark_seen(idx, seen_mask, seen_wide)
			f := &plan.fields[idx]
			if err := fill_token_scalar(cx, vt, rawptr(uintptr(fr.dst) + f.offset), f.type); err != nil {
				record_step(cx, tape.Step(tape.Name(f.raw_name)))
				return err
			}
		} else if cx.read.refuse_unknown {
			return refuse_typed(cx, af.lo, .Unknown_Field, tape.Step(tape.Name(path_token_name(cx, kt))))
		}
	}
	return nil
}

@(private)
push_list_frames :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, elems: []tape.Node_Index, data: rawptr, elem_size: int, elem_ti: ^runtime.Type_Info, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	if is_scalar_type(elem_ti) {
		if elem_ti.id == string {
			dsts := ([^]string)(data)[:len(elems)]
			nodes := cx.doc.nodes
			src := cx.doc.src
			held := .Held in cx.doc.flags
			borrow := cx.read.borrow_strings
			alloc := caller_alloc(cx)
			for elem_node, idx in elems {
				tok := nodes[elem_node]
				if tok.kind == .Null {
					dsts[idx] = ""
					continue
				}
				if (tok.kind == .Plain || tok.kind == .String) && !tape.text_decodes(tok) && !held {
					span := src[tok.lo:][:tok.n]
					if borrow || len(span) == 0 {
						dsts[idx] = string(span)
					} else {
						out := runtime.mem_alloc_non_zeroed(len(span), 1, alloc) or_return
						copy(out, span)
						dsts[idx] = string(out)
					}
					continue
				}
				if err := fill_token_scalar(cx, tok, &dsts[idx], elem_ti); err != nil {
					record_step(cx, tape.Step(tape.Index(idx)))
					return err
				}
			}
			return nil
		}
		for elem_node, idx in elems {
			if err := fill_scalar(cx, elem_node, rawptr(uintptr(data) + uintptr(idx * elem_size)), elem_ti); err != nil {
				record_step(cx, tape.Step(tape.Index(idx)))
				return err
			}
		}
		return nil
	}
	for idx := len(elems) - 1; idx >= 0; idx -= 1 {
		cpath := push_path_node(cx, fr.path_idx, tape.Step(tape.Index(idx)))
		append(stack, Unmarshal_Frame{val_node = elems[idx], dst = rawptr(uintptr(data) + uintptr(idx * elem_size)), ti = elem_ti, path_idx = cpath}) or_return
	}
	return nil
}

@(private)
fill_dynamic_array :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Dynamic_Array, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	elems := collect_list_elems(cx, fr) or_return
	raw := (^runtime.Raw_Dynamic_Array)(fr.dst)
	alloc := caller_alloc(cx)
	if raw.allocator.procedure == nil {
		raw.allocator = alloc
		if len(cx.trials) > 0 { append(&cx.trials[len(cx.trials) - 1].containers, Trial_Container{raw, false}) or_return }
	} else {
		alloc = raw.allocator
	}
	if len(elems) == 0 { raw.len = 0; return nil }
	bytes := runtime.mem_alloc(len(elems) * info.elem_size, info.elem.align, alloc) or_return
	if raw.data != nil { runtime.mem_free_with_size(raw.data, raw.cap * info.elem_size, alloc) }
	raw.data, raw.len, raw.cap = raw_data(bytes), len(elems), len(elems)
	push_list_frames(cx, fr, elems, raw.data, info.elem_size, info.elem, stack) or_return
	return nil
}

@(private)
fill_slice :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Slice, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	elems := collect_list_elems(cx, fr) or_return
	raw := (^runtime.Raw_Slice)(fr.dst)
	if len(elems) == 0 { raw^ = {}; return nil }
	bytes := runtime.mem_alloc(len(elems) * info.elem_size, info.elem.align, caller_alloc(cx)) or_return
	raw.data, raw.len = raw_data(bytes), len(elems)
	push_list_frames(cx, fr, elems, raw.data, info.elem_size, info.elem, stack) or_return
	return nil
}

@(private)
fill_fixed_array :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Array, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	elems := collect_list_elems(cx, fr) or_return
	if len(elems) > info.count { return refuse_typed(cx, cx.doc.nodes[elems[info.count]].lo, .Too_Many, tape.Step(tape.Index(info.count))) }
	push_list_frames(cx, fr, elems, fr.dst, info.elem_size, info.elem, stack) or_return
	return nil
}

@(private)
collect_list_elems :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame) -> (elems: []tape.Node_Index, err: tape.Error) {
	if fr.in_group {
		if fr.group_len == 0 { return nil, nil }
		if fr.group_len == 1 { return ([^]tape.Node_Index)(&fr.val_node)[:1], nil }
		return cx.group_pool[fr.group_lo:][:fr.group_len], nil
	}
	node := cx.doc.nodes[fr.val_node]
	if node.kind == .Null { return nil, nil }
	if node.kind != .Array { return nil, refuse_typed(cx, node.lo, .Expected_Array) }
	out := make([dynamic]tape.Node_Index, 0, int(tape.child_count(cx.doc, fr.val_node, node)), cx.tmp) or_return
	for c, end := fr.val_node + 1, tape.node_after(cx.doc, fr.val_node); c < end; c = tape.node_after(cx.doc, c) {
		append(&out, c) or_return
	}
	return out[:], nil
}

@(private)
fill_map :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Map, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	v, ok := group_pick(cx, fr)
	if !ok { return nil }
	node := cx.doc.nodes[v]
	if node.kind == .Null { return nil }
	if node.kind != .Object { return refuse_typed(cx, node.lo, .Expected_Object) }
	if runtime.type_info_base(info.key).id != string { return tape.Bad_Option{"map"} }
	raw := (^runtime.Raw_Map)(fr.dst)
	if raw.allocator.procedure == nil {
		raw.allocator = caller_alloc(cx)
		if len(cx.trials) > 0 { append(&cx.trials[len(cx.trials) - 1].containers, Trial_Container{raw, true}) or_return }
	}
	zero := make([]u8, info.value.size, cx.tmp) or_return
	Map_Pending :: struct { key: string, val_node: tape.Node_Index, path_idx: int }
	pending := make([dynamic]Map_Pending, 0, 8, cx.tmp) or_return
	kalloc := caller_alloc(cx)
	for k, end := v + 1, tape.node_after(cx.doc, v); k < end; {
		val := tape.node_after(cx.doc, k)
		kstr := clone_token(cx, cx.doc.nodes[k]) or_return
		kp, _, just_inserted, merr := runtime.__dynamic_map_entry(raw, info.map_info, &kstr, raw_data(zero))
		if merr != nil {
			if !cx.read.borrow_strings { delete(kstr, kalloc) }
			return runtime.Allocator_Error.Out_Of_Memory
		}
		cpath := push_path_node(cx, fr.path_idx, tape.Step(tape.Name(path_token_name(cx, cx.doc.nodes[k]))))
		if !just_inserted {
			if !cx.read.borrow_strings { delete(kstr, kalloc) }
			if cx.opts.dups == .Refuse { return tape.Fault{at = cx.doc.nodes[k].lo, rules = &RULES, kind = .Duplicate_Key} }
			if cx.opts.dups != .First {
				existing_key := (^string)(kp)^
				for &p in pending { if p.key == existing_key { p.val_node, p.path_idx = val, cpath; break } }
			}
		} else {
			append(&pending, Map_Pending{kstr, val, cpath}) or_return
		}
		k = tape.node_after(cx.doc, val)
	}
	for idx := len(pending) - 1; idx >= 0; idx -= 1 {
		p := pending[idx]
		h := info.map_info.key_hasher(&p.key, runtime.map_seed(raw^))
		slot := runtime.__dynamic_map_get(raw, info.map_info, h, &p.key)
		if slot == nil { return runtime.Allocator_Error.Out_Of_Memory }
		append(stack, Unmarshal_Frame{val_node = p.val_node, dst = slot, ti = info.value, path_idx = p.path_idx}) or_return
	}
	return nil
}

@(private)
fill_pointer :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Pointer, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	v, ok := group_pick(cx, fr)
	if !ok { return nil }
	if cx.doc.nodes[v].kind == .Null { (^rawptr)(fr.dst)^ = nil; return nil }
	p := (^rawptr)(fr.dst)^
	if p == nil {
		bytes := runtime.mem_alloc(info.elem.size, info.elem.align, caller_alloc(cx)) or_return
		p = raw_data(bytes)
		(^rawptr)(fr.dst)^ = p
	}
	append(stack, Unmarshal_Frame{val_node = v, dst = p, ti = info.elem, path_idx = fr.path_idx}) or_return
	return nil
}

@(private)
fill_union :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Union, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	v, ok := group_pick(cx, fr)
	if !ok { return nil }
	if cx.doc.nodes[v].kind == .Null && !info.no_nil && (!fr.in_group || fr.group_len <= 1) {
		intrinsics.mem_zero(fr.dst, fr.ti.size)
		return nil
	}
	if len(info.variants) == 0 { return refuse_typed(cx, cx.doc.nodes[v].lo, .No_Arm) }
	if len(info.variants) == 1 {
		set_union_tag(fr.dst, info, fr.ti.size, u64(0 if info.no_nil else 1))
		append(stack, Unmarshal_Frame{val_node = v, group_lo = fr.group_lo, group_len = fr.group_len, dst = fr.dst, ti = info.variants[0], path_idx = fr.path_idx, in_group = fr.in_group}) or_return
		return nil
	}
	work := make([]u8, fr.ti.size, cx.tmp) or_return
	ta := new(Trial_Alloc, cx.tmp) or_return
	ta^ = {backing = cx.caller}
	ta.blocks.allocator = cx.tmp
	tr := Union_Trial{
		val_node = v, group_lo = fr.group_lo, group_len = fr.group_len, dst = fr.dst, ti = info, ti_size = fr.ti.size,
		path_idx = fr.path_idx, stack_base = len(stack), next_var = 1, work = work,
		path_len = len(cx.path_nodes), alloc = ta, in_group = fr.in_group,
	}
	tr.containers.allocator = cx.tmp
	append(&cx.trials, tr) or_return
	push_union_variant(cx, &cx.trials[len(cx.trials) - 1], 0, stack) or_return
	return nil
}
