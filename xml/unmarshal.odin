package xml

import "base:intrinsics"
import "base:runtime"
import "core:time"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Iterative zero-recursion typed XML unmarshaler (WASM32-clean, zero `context.temp_allocator`,
// OOM-safe rollback, full `Budget` and `Options.scratch` support). Struct fields honor `xml:"..."`
// tags first, then `stury:"..."`. Supports child elements, attributes, `#text`/`$text` content,
// and repeated sibling elements mapped to slices/arrays in document order.

Unmarshal_Options :: typed.Unmarshal_Options
Raw :: typed.Raw
Typed_Refusal :: typed.Typed_Refusal

// Reads `src`, an XML text of `spec`, into `target`. Absent fields keep destination defaults.
@(require_results)
unmarshal :: proc(src: []u8, target: ^$T, spec := Spec.Xml, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_into(src, target, T, spec, read, opts, allocator)
}

@(private)
unmarshal_into :: proc(src: []u8, target: rawptr, T: typeid, spec: Spec, read: Unmarshal_Options, opts: Options, caller: runtime.Allocator) -> tape.Error {
	if read.path != nil {
		clear(read.path)
		if read.path.allocator.procedure == nil { read.path.allocator = caller }
	}
	if spec > max(Spec) { return tape.Bad_Option{"spec"} }
	if e := tape.options_refused(&FORMATS[spec], opts); e != nil { return e }
	if target == nil { return tape.Bad_Option{"target"} }
	if opts.pieces != nil { return tape.Bad_Option{"pieces"} }
	if read.plan != nil && (read.plan.type != T || read.plan.tag != TAG) { return tape.Bad_Option{"plan"} }

	rb_buf: [size_of(hook.Read_Budget) / size_of(u64)]u64
	#assert(size_of(rb_buf) == size_of(hook.Read_Budget) && align_of(hook.Read_Budget) <= align_of(u64))
	rb := (^hook.Read_Budget)(rawptr(&rb_buf[0]))
	sc_buf: [size_of(hook.Memory_Budget) / size_of(u64)]u64
	#assert(size_of(sc_buf) == size_of(hook.Memory_Budget) && align_of(hook.Memory_Budget) <= align_of(u64))
	local_sc := (^hook.Memory_Budget)(rawptr(&sc_buf[0]))

	alloc := caller
	scratch_alloc: runtime.Allocator
	if opts.budget.memory == 0 {
		scratch_alloc = hook.scratch(opts, caller, local_sc)
	} else {
		alloc = hook.read_budget(rb, opts, caller)
		scratch_alloc = hook.scratch(opts, alloc, local_sc)
	}

	build_opts := opts
	build_opts.scratch = scratch_alloc
	if build_opts.dups == .Refuse { build_opts.dups = .Group }
	doc, err := build(src, spec, build_opts, scratch_alloc)
	if err != nil { return hook.memory_budget_error(&rb.main, err) if opts.budget.memory != 0 else err }
	defer tape.destroy(&doc)
	if len(doc.nodes) == 0 { return nil }

	err = unmarshal_root(&doc, target, T, read, opts, caller, alloc, scratch_alloc)
	return hook.memory_budget_error(&rb.main, err) if err != nil && opts.budget.memory != 0 else err
}

@(private)
Path_Node :: struct { parent: int, step: tape.Step }

@(private)
Union_Trial :: struct {
	val_node:                                            tape.Node_Index,
	group_lo, group_hi:                                  u32,
	dst:                                                 rawptr,
	ti:                                                  ^runtime.Type_Info_Union,
	ti_size, path_idx, stack_base, next_var, path_len, pool_len: int,
	work:                                                []u8,
	alloc:                                               ^Trial_Alloc,
	in_group:                                            bool,
}

@(private)
Member_Occ :: struct {
	bi:  u32,
	val: tape.Node_Index,
}

@(private)
Field_Bucket :: struct {
	field_idx: int,
	count, lo: u32,
	dup_lo:    u64,
	name:      string,
}

@(private)
Unmarshal_Cx :: struct {
	doc:            ^tape.Document,
	read:           Unmarshal_Options,
	opts:           Options,
	caller:         runtime.Allocator,
	alloc:          runtime.Allocator,
	tmp:            runtime.Allocator,
	buf:            [dynamic]u8,
	group_pool:     [dynamic]tape.Node_Index,
	path_nodes:     [dynamic]Path_Node,
	trials:         [dynamic]Union_Trial,
	root_alloc:     Trial_Alloc,
	deferred_frees: [dynamic]Deferred_Free,
	plans:          [dynamic]Struct_Plan,
	occs:           [dynamic]Member_Occ,
	buckets:        [dynamic]Field_Bucket,
}

@(private)
Unmarshal_Frame :: struct {
	val_node:           tape.Node_Index,
	group_lo, group_hi: u32,
	dst:                rawptr,
	ti:                 ^runtime.Type_Info,
	path_idx:           int,
	in_group:           bool,
}

@(private)
BEFORE_STACK :: 128

@(private)
push_path_node :: proc(cx: ^Unmarshal_Cx, parent: int, step: tape.Step) -> int {
	if cx.read.path == nil { return -1 }
	idx := len(cx.path_nodes)
	if _, err := append(&cx.path_nodes, Path_Node{parent, step}); err != nil { return -1 }
	return idx
}

@(private)
work_alloc :: #force_inline proc "contextless" (cx: ^Unmarshal_Cx) -> runtime.Allocator {
	ta := cx.trials[len(cx.trials) - 1].alloc if len(cx.trials) > 0 else &cx.root_alloc
	return runtime.Allocator{trial_alloc_proc, ta}
}

@(private)
push_union_variant :: proc(tr: ^Union_Trial, vi: int, stack: ^[dynamic]Unmarshal_Frame) -> runtime.Allocator_Error {
	intrinsics.mem_zero(raw_data(tr.work), tr.ti_size)
	set_union_tag(raw_data(tr.work), tr.ti, tr.ti_size, u64(vi) if tr.ti.no_nil else u64(vi + 1))
	append(stack, Unmarshal_Frame{
		val_node = tr.val_node, group_lo = tr.group_lo, group_hi = tr.group_hi,
		dst = raw_data(tr.work), ti = tr.ti.variants[vi], path_idx = tr.path_idx, in_group = tr.in_group,
	}) or_return
	return nil
}

@(private)
unmarshal_root :: proc(
	doc: ^tape.Document, target: rawptr, T: typeid, read: Unmarshal_Options, opts: Options,
	caller, alloc, tmp: runtime.Allocator,
) -> (err: tape.Error) {
	ti := type_info_of(T)
	before_buf: [BEFORE_STACK]u8 = ---
	before: []u8
	before_heap := false
	if ti.size > 0 {
		if ti.size <= BEFORE_STACK {
			before = before_buf[:ti.size]
		} else {
			before = make([]u8, ti.size, tmp) or_return
			before_heap = true
		}
		intrinsics.mem_copy_non_overlapping(raw_data(before), target, ti.size)
	}
	defer if before_heap { delete(before, tmp) }

	cx := Unmarshal_Cx{doc = doc, read = read, opts = opts, caller = caller, alloc = alloc, tmp = tmp, root_alloc = {backing = alloc}}
	cx.buf.allocator, cx.group_pool.allocator, cx.path_nodes.allocator = tmp, tmp, tmp
	cx.trials.allocator, cx.root_alloc.blocks.allocator, cx.deferred_frees.allocator = tmp, tmp, tmp
	cx.plans.allocator, cx.occs.allocator, cx.buckets.allocator = tmp, tmp, tmp
	defer {
		if err != nil {
			#reverse for &tr in cx.trials {
				rollback_blocks(tr.alloc)
				free_trial(&cx, &tr)
			}
			rollback_blocks(&cx.root_alloc)
			if len(before) > 0 { intrinsics.mem_copy_non_overlapping(target, raw_data(before), len(before)) }
		} else {
			for df in cx.deferred_frees { runtime.mem_free_with_size(df.ptr, df.size, df.alloc) }
		}
		for sp in cx.plans {
			delete(sp.fields, tmp)
			delete(sp.slots, tmp)
		}
		delete(cx.plans)
		delete(cx.occs)
		delete(cx.buckets)
		delete(cx.deferred_frees)
		delete(cx.root_alloc.blocks)
		delete(cx.trials)
		delete(cx.path_nodes)
		delete(cx.group_pool)
		delete(cx.buf)
	}

	stack := make([dynamic]Unmarshal_Frame, 0, 16, tmp) or_return
	defer delete(stack)
	append(&stack, Unmarshal_Frame{val_node = tape.ROOT, dst = target, ti = ti, path_idx = -1}) or_return

	for len(stack) > 0 {
		fr := pop(&stack)
		step_err := step_unmarshal(&cx, &fr, &stack)
		if step_err != nil {
			f, is_f := step_err.(tape.Fault)
			can_retry := is_f && f.kind == .Refused && Typed_Refusal(f.detail) != .None && len(cx.trials) > 0
			for can_retry && len(cx.trials) > 0 {
				tr := &cx.trials[len(cx.trials) - 1]
				if len(stack) > tr.stack_base { resize(&stack, tr.stack_base) }
				rollback_blocks(tr.alloc)
				if len(cx.path_nodes) > tr.path_len { resize(&cx.path_nodes, tr.path_len) }
				if len(cx.group_pool) > tr.pool_len { resize(&cx.group_pool, tr.pool_len) }
				if tr.next_var < len(tr.ti.variants) {
					vi := tr.next_var
					tr.next_var += 1
					push_union_variant(tr, vi, &stack) or_return
					step_err = nil
					break
				}
				v_idx, p_idx := tr.val_node, tr.path_idx
				popped := pop(&cx.trials)
				free_trial(&cx, &popped)
				fr.path_idx = p_idx
				step_err = refuse_typed(&cx, &fr, cx.doc.nodes[v_idx].lo, .No_Arm)
			}
			if step_err != nil {
				if cx.read.path != nil {
					for cur := fr.path_idx; cur >= 0 && cur < len(cx.path_nodes); cur = cx.path_nodes[cur].parent {
						_, _ = inject_at(cx.read.path, 0, cx.path_nodes[cur].step)
					}
				}
				return step_err
			}
		}
		for len(cx.trials) > 0 && len(stack) == cx.trials[len(cx.trials) - 1].stack_base {
			tr := pop(&cx.trials)
			intrinsics.mem_copy_non_overlapping(tr.dst, raw_data(tr.work), tr.ti_size)
			if tr.alloc != nil && len(tr.alloc.blocks) > 0 {
				parent_blocks := &cx.trials[len(cx.trials) - 1].alloc.blocks if len(cx.trials) > 0 else &cx.root_alloc.blocks
				if _, berr := append(parent_blocks, ..tr.alloc.blocks[:]); berr != nil {
					rollback_blocks(tr.alloc)
					free_trial(&cx, &tr)
					return berr
				}
				clear(&tr.alloc.blocks)
			}
			free_trial(&cx, &tr)
		}
	}
	return nil
}

@(private)
group_pick :: #force_inline proc "contextless" (cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame) -> (tape.Node_Index, bool) {
	v := fr.val_node
	if fr.in_group {
		g := cx.group_pool[fr.group_lo:fr.group_hi]
		if len(g) == 0 { return 0, false }
		v = g[len(g) - 1] if cx.opts.dups == .Last else g[0]
	}
	if cx.doc.nodes[v].kind == .Array {
		end := tape.node_after(cx.doc, v)
		if v + 1 >= end { return 0, false }
		if cx.opts.dups != .Last { return v + 1, true }
		last := v + 1
		for c := v + 1; c < end; c = tape.node_after(cx.doc, c) { last = c }
		return last, true
	}
	return v, true
}

@(private)
has_attributes :: #force_inline proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> bool {
	for af in tape.facts_of(doc, v) { if af.kind == .Attribute { return true } }
	return false
}

@(private)
step_unmarshal :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	if fr.ti.id == typed.Raw || fr.ti.id == time.Time {
		v, ok := group_pick(cx, fr)
		return fill_scalar(cx, fr, v, fr.dst, fr.ti) if ok else nil
	}
	#partial switch info in runtime.type_info_base(fr.ti).variant {
	case ^runtime.Type_Info_Struct:           return fill_struct(cx, fr, info, stack)
	case ^runtime.Type_Info_Dynamic_Array:    return fill_dynamic_array(cx, fr, info, stack)
	case ^runtime.Type_Info_Slice:            return fill_slice(cx, fr, info, stack)
	case ^runtime.Type_Info_Array:            return fill_fixed_array(cx, fr, info.elem, info.elem_size, info.count, stack)
	case ^runtime.Type_Info_Enumerated_Array:
		if info.is_sparse { return tape.Bad_Option{"type"} }
		return fill_fixed_array(cx, fr, info.elem, info.elem_size, info.count, stack)
	case ^runtime.Type_Info_Map:              return fill_map(cx, fr, info, stack)
	case ^runtime.Type_Info_Pointer:          return fill_pointer(cx, fr, info, stack)
	case ^runtime.Type_Info_Union:            return fill_union(cx, fr, info, stack)
	case ^runtime.Type_Info_Bit_Set:          return fill_bit_set(cx, fr, info)
	}
	v, ok := group_pick(cx, fr)
	return fill_scalar(cx, fr, v, fr.dst, fr.ti) if ok else nil
}

@(private)
fill_struct :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Struct, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	if info.soa_kind != .None || .raw_union in info.flags { return tape.Bad_Option{"type"} }
	v, ok := group_pick(cx, fr)
	if !ok { return nil }
	sp := get_struct_plan(cx, info) or_return
	nfields := len(sp.fields)
	node := cx.doc.nodes[v]
	seen: Seen_Fields
	if nfields > 64 { seen.hi = make([]bool, nfields - 64, cx.tmp) or_return }
	defer if seen.hi != nil { delete(seen.hi, cx.tmp) }

	if node.kind == .Null {
		if .Attribute in cx.doc.present {
			fill_struct_attributes(cx, fr, sp, v, &seen) or_return
		}
		return check_required_plan(cx, fr, sp, &seen, node.lo)
	}
	if node.kind != .Object {
		if node.kind > .Plain { return refuse_typed(cx, fr, node.lo, .Expected_Object) }
		has_attr := false
		if .Attribute in cx.doc.present {
			has_attr = fill_struct_attributes(cx, fr, sp, v, &seen) or_return
		}
		has_text := false
		if sp.has_text {
			for &fp, fi in sp.fields {
				if !fp.is_text { continue }
				has_text = true
				mark_seen(&seen, fi)
				pool_lo := u32(len(cx.group_pool))
				append(&cx.group_pool, v) or_return
				child_path := push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
				append(stack, Unmarshal_Frame{
					val_node = v, group_lo = pool_lo, group_hi = pool_lo + 1,
					dst = rawptr(uintptr(fr.dst) + fp.offset), ti = fp.ti, path_idx = child_path, in_group = true,
				}) or_return
			}
		}
		if !has_text && !has_attr { return refuse_typed(cx, fr, node.lo, .Expected_Object) }
		if !has_text && cx.read.refuse_unknown { return refuse_typed(cx, fr, node.lo, .Unknown_Field, tape.Step(tape.Name(tape.TEXT_KEY))) }
		return check_required_plan(cx, fr, sp, &seen, node.lo + u64(node.n))
	}

	if .Attribute in cx.doc.present {
		fill_struct_attributes(cx, fr, sp, v, &seen) or_return
	}

	// Fast path: when dups is neither `.Last` nor `.Refuse`, scalar child elements decode
	// directly in place without allocating buckets, group_pool entries, frames, or path nodes.
	direct_scalars := cx.opts.dups != .Last && cx.opts.dups != .Refuse
	clear(&cx.occs)
	clear(&cx.buckets)
	bmap_stack: [64]i32 = ---
	bmap: []i32
	if nfields <= 64 {
		bmap = bmap_stack[:nfields]
	} else {
		bmap = make([]i32, nfields, cx.tmp) or_return
	}
	defer if nfields > 64 { delete(bmap, cx.tmp) }
	for i in 0 ..< nfields {
		bmap[i] = -1
	}

	nodes := cx.doc.nodes
	src := cx.doc.src
	for k, end := v + 1, tape.node_after(cx.doc, v); k < end; {
		val := tape.node_after(cx.doc, k)
		ktok := nodes[k]
		mname := key_text(src, ktok)
		fi := plan_find_field(sp, mname)
		if fi < 0 {
			if cx.read.refuse_unknown { return refuse_typed(cx, fr, ktok.lo, .Unknown_Field, tape.Step(tape.Name(mname))) }
			k = tape.node_after(cx.doc, val)
			continue
		}
		fp := &sp.fields[fi]
		bm := bmap[fi]
		if bm == -2 {
			k = tape.node_after(cx.doc, val)
			continue
		}
		if direct_scalars && bm == -1 && fp.scalar_kind != .None && nodes[val].kind <= .Plain {
			bmap[fi] = -2
			mark_seen(&seen, fi)
			if serr := fill_scalar_fast(cx, fr, nodes[val], rawptr(uintptr(fr.dst) + fp.offset), fp); serr != nil {
				fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
				return serr
			}
			k = val + 1
			continue
		}
		mark_seen(&seen, fi)
		bi := bm
		if bi < 0 {
			bi = i32(len(cx.buckets))
			bmap[fi] = bi
			append(&cx.buckets, Field_Bucket{field_idx = fi, name = fp.name}) or_return
		}
		b := &cx.buckets[bi]
		if b.count == 1 { b.dup_lo = ktok.lo }
		b.count += 1
		append(&cx.occs, Member_Occ{u32(bi), val}) or_return
		k = tape.node_after(cx.doc, val)
	}

	if sp.has_required {
		if len(sp.fields) > 64 || (seen.lo & sp.req_mask_lo) != sp.req_mask_lo {
			end_at, has_end := close_end(cx.doc, v)
			check_required_plan(cx, fr, sp, &seen, end_at if has_end else node.lo) or_return
		}
	}

	if cx.opts.dups == .Refuse {
		for b in cx.buckets {
			if b.count > 1 && !sp.fields[b.field_idx].is_list {
				return tape.Fault{at = b.dup_lo, rules = &RULES, kind = .Duplicate_Key}
			}
		}
	}
	if len(cx.occs) == 0 { return nil }

	pool_base := len(cx.group_pool)
	resize(&cx.group_pool, pool_base + len(cx.occs)) or_return
	cur := u32(pool_base)
	for &b in cx.buckets {
		b.lo = cur
		cur += b.count
		b.count = 0
	}
	for occ in cx.occs {
		b := &cx.buckets[occ.bi]
		cx.group_pool[b.lo + b.count] = occ.val
		b.count += 1
	}

	#reverse for b in cx.buckets {
		fp := &sp.fields[b.field_idx]
		child_path := push_path_node(cx, fr.path_idx, tape.Step(tape.Name(b.name)))
		append(stack, Unmarshal_Frame{
			val_node = cx.group_pool[b.lo], group_lo = b.lo, group_hi = b.lo + b.count,
			dst = rawptr(uintptr(fr.dst) + fp.offset),
			ti = fp.ti, path_idx = child_path, in_group = true,
		}) or_return
	}
	return nil
}

@(private)
fill_struct_attributes :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, sp: ^Struct_Plan, v: tape.Node_Index, seen: ^Seen_Fields) -> (has_attr: bool, err: tape.Error) {
	doc := cx.doc
	src := doc.src
	raw_src := .Held not_in doc.flags
	for af in tape.facts_of(doc, v) {
		if af.kind != .Attribute { continue }
		has_attr = true
		kt, vt := tape.attribute(doc, af)
		aname := string(src[kt.lo:][:kt.n]) if raw_src else key_text(src, kt)
		if fi := plan_find_field(sp, aname); fi >= 0 {
			mark_seen(seen, fi)
			fp := &sp.fields[fi]
			if fp.scalar_kind != .None {
				if serr := fill_scalar_fast(cx, fr, vt, rawptr(uintptr(fr.dst) + fp.offset), fp); serr != nil {
					fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
					return has_attr, serr
				}
			} else {
				child_fr := Unmarshal_Frame{path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))}
				if serr := fill_attr_value(cx, &child_fr, vt, rawptr(uintptr(fr.dst) + fp.offset), fp.ti); serr != nil {
					fr.path_idx = child_fr.path_idx
					return has_attr, serr
				}
			}
		} else if cx.read.refuse_unknown && af.marks & ATTR_MARK_NS == {} {
			return has_attr, refuse_typed(cx, fr, af.lo, .Unknown_Field, tape.Step(tape.Name(aname)))
		}
	}
	return has_attr, nil
}

@(private)
fill_attr_value :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, tok: tape.Token, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	cur_dst, cur_ti := dst, ti
	for {
		base := runtime.type_info_base(cur_ti)
		if u, is_u := base.variant.(^runtime.Type_Info_Union); is_u && len(u.variants) == 1 && !u.no_nil {
			set_union_tag(cur_dst, u, cur_ti.size, 1)
			cur_ti = u.variants[0]
			continue
		}
		if ptr, is_p := base.variant.(^runtime.Type_Info_Pointer); is_p && ptr.elem != nil {
			p := (^rawptr)(cur_dst)^
			if p == nil {
				bytes := runtime.mem_alloc(ptr.elem.size, ptr.elem.align, work_alloc(cx)) or_return
				p = raw_data(bytes)
				(^rawptr)(cur_dst)^ = p
			}
			cur_dst = p
			cur_ti = ptr.elem
			continue
		}
		return fill_token_scalar(cx, fr, tok, cur_dst, cur_ti)
	}
}

@(private)
collect_list_elems :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame) -> (lo, hi: u32, err: tape.Error) {
	arr_node := tape.NO_NODE
	if fr.in_group {
		if fr.group_hi - fr.group_lo == 1 && cx.doc.nodes[cx.group_pool[fr.group_lo]].kind == .Array {
			arr_node = cx.group_pool[fr.group_lo]
		} else {
			return fr.group_lo, fr.group_hi, nil
		}
	} else {
		node := cx.doc.nodes[fr.val_node]
		if node.kind == .Null { return 0, 0, nil }
		if node.kind != .Array { return 0, 0, refuse_typed(cx, fr, node.lo, .Expected_Array) }
		arr_node = fr.val_node
	}
	base := u32(len(cx.group_pool))
	for c, end := arr_node + 1, tape.node_after(cx.doc, arr_node); c < end; c = tape.node_after(cx.doc, c) {
		append(&cx.group_pool, c) or_return
	}
	return base, u32(len(cx.group_pool)), nil
}

@(private)
push_list_frames :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, lo, hi: u32, data: rawptr, elem_size: int, elem_ti: ^runtime.Type_Info, stack: ^[dynamic]Unmarshal_Frame) -> runtime.Allocator_Error {
	for idx := int(hi - lo) - 1; idx >= 0; idx -= 1 {
		cpath := push_path_node(cx, fr.path_idx, tape.Step(tape.Index(idx)))
		append(stack, Unmarshal_Frame{
			val_node = cx.group_pool[int(lo) + idx],
			dst = rawptr(uintptr(data) + uintptr(idx * elem_size)),
			ti = elem_ti, path_idx = cpath,
		}) or_return
	}
	return nil
}

@(private)
fill_dynamic_array :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Dynamic_Array, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	if info.elem_size == 0 { return tape.Bad_Option{"type"} }
	lo, hi := collect_list_elems(cx, fr) or_return
	n := int(hi - lo)
	raw := (^runtime.Raw_Dynamic_Array)(fr.dst)
	old_alloc := raw.allocator
	if raw.allocator.procedure == nil { raw.allocator = cx.caller }
	if n == 0 {
		raw.len = 0
		return nil
	}
	bytes := runtime.mem_alloc(n * info.elem_size, info.elem.align, work_alloc(cx)) or_return
	if raw.data != nil {
		append(&cx.deferred_frees, Deferred_Free{raw.data, raw.cap * info.elem_size, old_alloc if old_alloc.procedure != nil else cx.caller}) or_return
	}
	raw.data, raw.len, raw.cap = raw_data(bytes), n, n
	push_list_frames(cx, fr, lo, hi, raw.data, info.elem_size, info.elem, stack) or_return
	return nil
}

@(private)
fill_slice :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Slice, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	if info.elem_size == 0 { return tape.Bad_Option{"type"} }
	lo, hi := collect_list_elems(cx, fr) or_return
	n := int(hi - lo)
	raw := (^runtime.Raw_Slice)(fr.dst)
	if n == 0 {
		raw^ = {}
		return nil
	}
	bytes := runtime.mem_alloc(n * info.elem_size, info.elem.align, work_alloc(cx)) or_return
	raw.data, raw.len = raw_data(bytes), n
	push_list_frames(cx, fr, lo, hi, raw.data, info.elem_size, info.elem, stack) or_return
	return nil
}

@(private)
fill_fixed_array :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, elem_ti: ^runtime.Type_Info, elem_size, count: int, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	if elem_size == 0 { return tape.Bad_Option{"type"} }
	lo, hi := collect_list_elems(cx, fr) or_return
	n := int(hi - lo)
	if n > count { return refuse_typed(cx, fr, cx.doc.nodes[cx.group_pool[int(lo) + count]].lo, .Too_Many, tape.Step(tape.Index(count))) }
	if n < count {
		at := cx.doc.nodes[cx.group_pool[hi - 1]].lo if n > 0 else cx.doc.nodes[fr.val_node].lo
		return refuse_typed(cx, fr, at, .Too_Few)
	}
	push_list_frames(cx, fr, lo, hi, fr.dst, elem_size, elem_ti, stack) or_return
	return nil
}

@(private)
fill_map :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Map, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	v, ok := group_pick(cx, fr)
	if !ok { return nil }
	node := cx.doc.nodes[v]
	if node.kind == .Null { return nil }
	if node.kind != .Object { return refuse_typed(cx, fr, node.lo, .Expected_Object) }
	if runtime.type_info_base(info.key).id != string { return tape.Bad_Option{"map"} }

	Map_Occ :: struct { ei: u32, val: tape.Node_Index }
	Map_Entry :: struct { key_tok: tape.Token, key_str: string, count, lo: u32, dup_lo: u64, cpath: int }
	occs := make([dynamic]Map_Occ, 0, 8, cx.tmp) or_return
	defer delete(occs)
	entries := make([dynamic]Map_Entry, 0, 8, cx.tmp) or_return
	defer delete(entries)

	for k, end := v + 1, tape.node_after(cx.doc, v); k < end; {
		val := tape.node_after(cx.doc, k)
		ktok := cx.doc.nodes[k]
		kname := key_text(cx.doc.src, ktok)
		ei := -1
		for &e, idx in entries { if e.key_str == kname { ei = idx; break } }
		if ei < 0 {
			append(&entries, Map_Entry{key_tok = ktok, key_str = kname}) or_return
			ei = len(entries) - 1
		}
		e := &entries[ei]
		if e.count == 1 { e.dup_lo = ktok.lo }
		e.count += 1
		append(&occs, Map_Occ{u32(ei), val}) or_return
		k = tape.node_after(cx.doc, val)
	}

	val_is_list := can_be_list(info.value)
	for e in entries {
		if e.count > 1 && cx.opts.dups == .Refuse && !val_is_list { return tape.Fault{at = e.dup_lo, rules = &RULES, kind = .Duplicate_Key} }
	}
	if len(entries) == 0 { return nil }

	pool_base := len(cx.group_pool)
	resize(&cx.group_pool, pool_base + len(occs)) or_return
	cur := u32(pool_base)
	for &e in entries {
		e.lo = cur
		cur += e.count
		e.count = 0
	}
	for occ in occs {
		e := &entries[occ.ei]
		cx.group_pool[e.lo + e.count] = occ.val
		e.count += 1
	}

	zero := make([]u8, info.value.size, cx.tmp) or_return
	defer delete(zero, cx.tmp)

	raw := (^runtime.Raw_Map)(fr.dst)
	orig_alloc := raw.allocator if raw.allocator.procedure != nil else cx.caller
	wa := work_alloc(cx)
	raw.allocator = wa
	defer raw.allocator = orig_alloc

	for &e in entries {
		kstr, cloned := clone_key(cx, e.key_tok, wa) or_return
		_, _, just_inserted, merr := runtime.__dynamic_map_entry(raw, info.map_info, &kstr, raw_data(zero))
		if merr != nil {
			if cloned { delete(kstr, wa) }
			return runtime.Allocator_Error.Out_Of_Memory
		}
		if !just_inserted && cloned { delete(kstr, wa) }
		e.cpath = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(e.key_str)))
	}

	#reverse for e in entries {
		k := e.key_str
		h := info.map_info.key_hasher(&k, runtime.map_seed(raw^))
		slot := runtime.__dynamic_map_get(raw, info.map_info, h, &k)
		if slot == nil { return runtime.Allocator_Error.Out_Of_Memory }
		append(stack, Unmarshal_Frame{
			val_node = cx.group_pool[e.lo], group_lo = e.lo, group_hi = e.lo + e.count,
			dst = slot, ti = info.value, path_idx = e.cpath, in_group = true,
		}) or_return
	}
	return nil
}

@(private)
fill_pointer :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Pointer, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	if info.elem == nil { return tape.Bad_Option{"type"} }
	v, ok := group_pick(cx, fr)
	if !ok { return nil }
	single := !fr.in_group || fr.group_hi - fr.group_lo <= 1
	if cx.doc.nodes[v].kind == .Null && single && !has_attributes(cx.doc, v) {
		(^rawptr)(fr.dst)^ = nil
		return nil
	}
	p := (^rawptr)(fr.dst)^
	if p == nil {
		bytes := runtime.mem_alloc(info.elem.size, info.elem.align, work_alloc(cx)) or_return
		p = raw_data(bytes)
		(^rawptr)(fr.dst)^ = p
	}
	append(stack, Unmarshal_Frame{
		val_node = v, group_lo = fr.group_lo, group_hi = fr.group_hi,
		dst = p, ti = info.elem, path_idx = fr.path_idx, in_group = fr.in_group,
	}) or_return
	return nil
}

@(private)
fill_union :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Union, stack: ^[dynamic]Unmarshal_Frame) -> tape.Error {
	v, ok := group_pick(cx, fr)
	if !ok { return nil }
	single := !fr.in_group || fr.group_hi - fr.group_lo <= 1
	if cx.doc.nodes[v].kind == .Null && !info.no_nil && single && !has_attributes(cx.doc, v) {
		intrinsics.mem_zero(fr.dst, fr.ti.size)
		return nil
	}
	if len(info.variants) == 0 { return refuse_typed(cx, fr, cx.doc.nodes[v].lo, .No_Arm) }
	if len(info.variants) == 1 {
		set_union_tag(fr.dst, info, fr.ti.size, u64(0 if info.no_nil else 1))
		append(stack, Unmarshal_Frame{
			val_node = v, group_lo = fr.group_lo, group_hi = fr.group_hi,
			dst = fr.dst, ti = info.variants[0], path_idx = fr.path_idx, in_group = fr.in_group,
		}) or_return
		return nil
	}
	work := make([]u8, fr.ti.size, cx.tmp) or_return
	ta, ta_err := new(Trial_Alloc, cx.tmp)
	if ta_err != nil {
		delete(work, cx.tmp)
		return ta_err
	}
	ta^ = {backing = cx.alloc}
	ta.blocks.allocator = cx.tmp
	tr := Union_Trial {
		val_node = v, group_lo = fr.group_lo, group_hi = fr.group_hi, dst = fr.dst, ti = info, ti_size = fr.ti.size,
		path_idx = fr.path_idx, stack_base = len(stack), next_var = 1, path_len = len(cx.path_nodes),
		pool_len = len(cx.group_pool), work = work, alloc = ta, in_group = fr.in_group,
	}
	if _, aerr := append(&cx.trials, tr); aerr != nil {
		free_trial(cx, &tr)
		return aerr
	}
	if perr := push_union_variant(&cx.trials[len(cx.trials) - 1], 0, stack); perr != nil {
		popped := pop(&cx.trials)
		free_trial(cx, &popped)
		return perr
	}
	return nil
}

