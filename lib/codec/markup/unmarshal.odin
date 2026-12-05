package markup

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strconv"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Iterative zero-recursion typed unmarshaler for document-backed markup formats (XML, HTML5).
// WASM32-clean, zero `context.temp_allocator`, OOM-safe full destination/allocation rollback,
// and full `Budget` + `Options.scratch` support. Reuses prebuilt `typed.Unmarshal_Options.plan`
// (honoring `rename`, `using`, `Enum_Spelling.Int`) and falls back to struct tags (`cfg.tag`, `"stury"`).

@(private = "file")
BEFORE_ROOM :: 128

Unmarshal_Config :: struct {
	tag:               string,
	rules:             ^tape.Rules,
	ignore_attr_marks: tape.Fact_Marks,
	table_key:         proc "contextless" (src: []u8, t: tape.Token) -> string,
}

Doc_Builder :: proc(src: []u8, opts: tape.Options, scratch: runtime.Allocator, ctx: rawptr) -> (tape.Document, tape.Error)

// Validates options, sets up `Budget.memory` and `Options.scratch`, builds the temporary
// `tape.Document` in scratch via `build_doc`, and unmarshals it into `target` with full rollback on error.
unmarshal_doc :: proc(
	src: []u8, target: rawptr, T: typeid, format: ^tape.Format,
	read: typed.Unmarshal_Options, opts: tape.Options, cfg: Unmarshal_Config,
	build_doc: Doc_Builder, build_ctx: rawptr, caller: runtime.Allocator,
) -> tape.Error {
	if read.path != nil {
		clear(read.path)
		if read.path.allocator.procedure == nil { read.path.allocator = caller }
	}
	if e := tape.options_refused(format, opts); e != nil { return e }
	if target == nil { return tape.Bad_Option{"target"} }
	if opts.pieces != nil { return tape.Bad_Option{"pieces"} }
	if read.plan != nil && (read.plan.type != T || read.plan.tag != cfg.tag) { return tape.Bad_Option{"plan"} }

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
	doc, err := build_doc(src, build_opts, scratch_alloc, build_ctx)
	if err != nil { return hook.memory_budget_error(&rb.main, err) if opts.budget.memory != 0 else err }
	defer tape.destroy(&doc)
	if len(doc.nodes) == 0 { return nil }

	err = unmarshal_document(&doc, target, T, read, opts, cfg, caller, alloc, scratch_alloc)
	return hook.memory_budget_error(&rb.main, err) if err != nil && opts.budget.memory != 0 else err
}

// Unmarshals an already-built `doc` into `target` of type `T`.
unmarshal_document :: proc(
	doc: ^tape.Document, target: rawptr, T: typeid, read: typed.Unmarshal_Options, opts: tape.Options,
	cfg: Unmarshal_Config, caller, alloc, tmp: runtime.Allocator,
) -> (err: tape.Error) {
	ti := type_info_of(T)
	before_buf: [BEFORE_ROOM]u8 = ---
	before: []u8
	before_heap := false
	if ti.size > 0 {
		if ti.size <= BEFORE_ROOM {
			before = before_buf[:ti.size]
		} else {
			before = make([]u8, ti.size, tmp) or_return
			before_heap = true
		}
		intrinsics.mem_copy_non_overlapping(raw_data(before), target, ti.size)
	}
	defer if before_heap { delete(before, tmp) }

	cx := Doc_Cx{doc = doc, read = read, opts = opts, cfg = cfg, caller = caller, alloc = alloc, tmp = tmp, root_alloc = {backing = alloc}}
	cx.buf.allocator, cx.group_pool.allocator, cx.path_nodes.allocator = tmp, tmp, tmp
	cx.trials.allocator, cx.root_alloc.blocks.allocator, cx.deferred_frees.allocator = tmp, tmp, tmp
	cx.plans.allocator, cx.occs.allocator, cx.buckets.allocator = tmp, tmp, tmp
	defer {
		if err != nil {
			#reverse for &tr in cx.trials { rollback_blocks(tr.alloc); free_trial(&cx, &tr) }
			rollback_blocks(&cx.root_alloc)
			if len(before) > 0 { intrinsics.mem_copy_non_overlapping(target, raw_data(before), len(before)) }
		} else {
			for df in cx.deferred_frees { runtime.mem_free_with_size(df.ptr, df.size, df.alloc) }
		}
		for &sp in cx.plans { destroy_struct_plan(&sp, tmp) }
		delete(cx.plans); delete(cx.occs); delete(cx.buckets); delete(cx.deferred_frees)
		delete(cx.root_alloc.blocks); delete(cx.trials); delete(cx.path_nodes); delete(cx.group_pool); delete(cx.buf)
	}

	stack := make([dynamic]Doc_Frame, 0, 16, tmp) or_return
	defer delete(stack)
	append(&stack, Doc_Frame{val_node = tape.ROOT, dst = target, ti = ti, path_idx = -1}) or_return

	for len(stack) > 0 {
		fr := pop(&stack)
		step_err := step_doc(&cx, &fr, &stack)
		if step_err != nil {
			f, is_f := step_err.(tape.Fault)
			can_retry := is_f && f.kind == .Refused && typed.Typed_Refusal(f.detail) != .None && len(cx.trials) > 0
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
				release_group_range(&cx, popped.in_group, popped.group_lo, popped.group_len)
				free_trial(&cx, &popped)
				fr.path_idx = p_idx
				step_err = doc_refuse(&cx, &fr, cx.doc.nodes[v_idx].lo, .No_Arm)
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
					release_group_range(&cx, tr.in_group, tr.group_lo, tr.group_len)
					free_trial(&cx, &tr)
					return berr
				}
				clear(&tr.alloc.blocks)
			}
			release_group_range(&cx, tr.in_group, tr.group_lo, tr.group_len)
			free_trial(&cx, &tr)
		}
	}
	return nil
}

@(private = "file") Path_Node :: struct { parent: int, step: tape.Step }
@(private = "file") Trial_Block :: struct { ptr: rawptr, size, align: int }
@(private = "file") Deferred_Free :: struct { ptr: rawptr, size: int, alloc: runtime.Allocator }
@(private = "file") Trial_Alloc :: struct { backing: runtime.Allocator, blocks: [dynamic]Trial_Block }
@(private = "file") Member_Occ :: struct { bi: u32, val: tape.Node_Index }
@(private = "file") Seen_Fields :: struct { lo: u64, hi: []bool }
@(private = "file") Scalar_Kind :: enum u8 { None, String, Bool, I32, I64, U64, F64, Other }

@(private = "file")
Union_Trial :: struct {
	val_node:                                                    tape.Node_Index,
	group_lo, group_len:                                         u32,
	dst:                                                         rawptr,
	ti:                                                          ^runtime.Type_Info_Union,
	ti_size, path_idx, stack_base, next_var, path_len, pool_len: int,
	work:                                                        []u8,
	alloc:                                                       ^Trial_Alloc,
	in_group:                                                    bool,
}

@(private = "file")
Field_Bucket :: struct {
	field_idx: int,
	first:     tape.Node_Index,
	count, lo: u32,
	dup_lo:    u64,
	name:      string,
}

@(private = "file")
Field_Plan :: struct {
	name:                                          string,
	offset:                                        uintptr,
	ti:                                            ^runtime.Type_Info,
	size:                                          int,
	scalar_kind:                                   Scalar_Kind,
	required, is_text, is_list, is_string_slice:   bool,
}

@(private = "file")
Struct_Plan :: struct {
	tid:                                   typeid,
	fields:                                [dynamic]Field_Plan,
	owned_names:                           [dynamic]string,
	slots:                                 []i32,
	mask:                                  u32,
	text_field:                            i32,
	req_mask_lo:                           u64,
	has_required, has_text, has_multi_text: bool,
}

@(private = "file")
Doc_Cx :: struct {
	doc:                ^tape.Document,
	read:               typed.Unmarshal_Options,
	opts:               tape.Options,
	cfg:                Unmarshal_Config,
	caller, alloc, tmp: runtime.Allocator,
	last_plan_idx:      int,
	buf:                [dynamic]u8,
	group_pool:         [dynamic]tape.Node_Index,
	path_nodes:         [dynamic]Path_Node,
	trials:             [dynamic]Union_Trial,
	root_alloc:         Trial_Alloc,
	deferred_frees:     [dynamic]Deferred_Free,
	plans:              [dynamic]Struct_Plan,
	occs:               [dynamic]Member_Occ,
	buckets:            [dynamic]Field_Bucket,
}

@(private = "file")
Doc_Frame :: struct {
	val_node:            tape.Node_Index,
	group_lo, group_len: u32,
	dst:                 rawptr,
	ti:                  ^runtime.Type_Info,
	path_idx:            int,
	in_group:            bool,
}

@(private = "file")
reserve_grow :: #force_inline proc(arr: ^$D/[dynamic]$E, add: int) -> runtime.Allocator_Error {
	need := len(arr) + add
	return nil if need <= cap(arr) else reserve(arr, max(cap(arr) * 2, need, 16))
}

@(private = "file")
ensure_buf :: #force_inline proc(cx: ^Doc_Cx, room: int) -> runtime.Allocator_Error {
	if cap(cx.buf) < room { reserve(&cx.buf, max(cap(cx.buf) * 2, room, 64)) or_return }
	(^runtime.Raw_Dynamic_Array)(&cx.buf).len = cap(cx.buf)
	return nil
}

@(private = "file")
release_group_range :: #force_inline proc "contextless" (cx: ^Doc_Cx, in_group: bool, group_lo, group_len: u32) {
	if !in_group || group_len <= 1 || int(group_lo) + int(group_len) != len(cx.group_pool) { return }
	if len(cx.trials) > 0 && int(group_lo) < cx.trials[len(cx.trials) - 1].pool_len { return }
	(^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = int(group_lo)
}

@(private = "file")
release_group :: #force_inline proc "contextless" (cx: ^Doc_Cx, fr: ^Doc_Frame) {
	release_group_range(cx, fr.in_group, fr.group_lo, fr.group_len)
}

@(private = "file")
push_path_node :: proc(cx: ^Doc_Cx, parent: int, step: tape.Step) -> int {
	if cx.read.path == nil { return -1 }
	idx := len(cx.path_nodes)
	if _, err := append(&cx.path_nodes, Path_Node{parent, step}); err != nil { return -1 }
	return idx
}

@(private = "file")
work_alloc :: #force_inline proc "contextless" (cx: ^Doc_Cx) -> runtime.Allocator {
	ta := cx.trials[len(cx.trials) - 1].alloc if len(cx.trials) > 0 else &cx.root_alloc
	return runtime.Allocator{trial_alloc_proc, ta}
}

@(private = "file")
alloc_tracked :: #force_inline proc(cx: ^Doc_Cx, size, align: int, zeroed := true) -> ([]u8, runtime.Allocator_Error) {
	if size == 0 { return nil, nil }
	ta := cx.trials[len(cx.trials) - 1].alloc if len(cx.trials) > 0 else &cx.root_alloc
	res: []u8
	err: runtime.Allocator_Error
	if zeroed { res, err = runtime.mem_alloc(size, align, ta.backing) } else { res, err = runtime.mem_alloc_non_zeroed(size, align, ta.backing) }
	if err != nil { return nil, err }
	if _, perr := append(&ta.blocks, Trial_Block{raw_data(res), size, align}); perr != nil {
		runtime.mem_free_with_size(raw_data(res), size, ta.backing)
		return nil, .Out_Of_Memory
	}
	return res, nil
}

@(private = "file")
push_union_variant :: proc(tr: ^Union_Trial, vi: int, stack: ^[dynamic]Doc_Frame) -> runtime.Allocator_Error {
	intrinsics.mem_zero(raw_data(tr.work), tr.ti_size)
	set_union_tag(raw_data(tr.work), tr.ti, tr.ti_size, u64(vi) if tr.ti.no_nil else u64(vi + 1))
	append(stack, Doc_Frame{val_node = tr.val_node, group_lo = tr.group_lo, group_len = tr.group_len, dst = raw_data(tr.work), ti = tr.ti.variants[vi], path_idx = tr.path_idx, in_group = tr.in_group}) or_return
	return nil
}

@(private = "file")
group_pick :: #force_inline proc "contextless" (cx: ^Doc_Cx, fr: ^Doc_Frame) -> (tape.Node_Index, bool) {
	v := fr.val_node
	if fr.in_group {
		if fr.group_len == 0 { return 0, false }
		if fr.group_len > 1 {
			g := cx.group_pool[fr.group_lo:][:fr.group_len]
			v = g[len(g) - 1] if cx.opts.dups == .Last else g[0]
		}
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

@(private = "file")
has_attributes :: #force_inline proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> bool {
	if .Attribute not_in doc.present { return false }
	for af in tape.facts_of(doc, v) { if af.kind == .Attribute { return true } }
	return false
}

@(private = "file")
step_doc :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if fr.ti.id == typed.Raw || fr.ti.id == time.Time {
		v, ok := group_pick(cx, fr)
		release_group(cx, fr)
		return fill_scalar(cx, fr, v, fr.dst, fr.ti) if ok else nil
	}
	#partial switch info in runtime.type_info_base(fr.ti).variant {
	case ^runtime.Type_Info_Struct:           return fill_doc_struct(cx, fr, info, stack)
	case ^runtime.Type_Info_Dynamic_Array:    return fill_dynamic_array(cx, fr, info, stack)
	case ^runtime.Type_Info_Slice:            return fill_slice(cx, fr, info, stack)
	case ^runtime.Type_Info_Array:            return fill_fixed_array(cx, fr, info.elem, info.elem_size, info.count, stack)
	case ^runtime.Type_Info_Enumerated_Array:
		if info.is_sparse { return tape.Bad_Option{"type"} }
		return fill_fixed_array(cx, fr, info.elem, info.elem_size, info.count, stack)
	case ^runtime.Type_Info_Map:              return fill_doc_map(cx, fr, info, stack)
	case ^runtime.Type_Info_Pointer:          return fill_pointer(cx, fr, info, stack)
	case ^runtime.Type_Info_Union:            return fill_doc_union(cx, fr, info, stack)
	case ^runtime.Type_Info_Bit_Set:          return fill_doc_bit_set(cx, fr, info)
	}
	v, ok := group_pick(cx, fr)
	release_group(cx, fr)
	return fill_scalar(cx, fr, v, fr.dst, fr.ti) if ok else nil
}

@(private = "file")
fill_doc_struct :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Struct, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if info.soa_kind != .None || .raw_union in info.flags { return tape.Bad_Option{"type"} }
	v, ok := group_pick(cx, fr)
	release_group(cx, fr)
	if !ok { return nil }
	sp := get_struct_plan(cx, fr.ti, info) or_return
	nfields := len(sp.fields)
	node := cx.doc.nodes[v]
	seen: Seen_Fields
	if nfields > 64 { seen.hi = make([]bool, nfields - 64, cx.tmp) or_return }
	defer if seen.hi != nil { delete(seen.hi, cx.tmp) }

	if node.kind == .Null {
		if .Attribute in cx.doc.present { fill_struct_attributes(cx, fr, sp, v, &seen) or_return }
		return check_required_plan(cx, fr, sp, &seen, node.lo) if sp.has_required else nil
	}
	if node.kind != .Object {
		if node.kind > .Plain { return doc_refuse(cx, fr, node.lo, .Expected_Object) }
		has_attr := fill_struct_attributes(cx, fr, sp, v, &seen) or_return if .Attribute in cx.doc.present else false
		if sp.has_text {
			lo, hi := int(sp.text_field), int(sp.text_field) + 1
			if sp.has_multi_text { lo, hi = 0, nfields }
			for fi in lo ..< hi {
				fp := &sp.fields[fi]
				if !fp.is_text { continue }
				mark_seen(&seen, fi)
				if fp.scalar_kind != .None {
					if serr := fill_scalar_fast(cx, fr, node, rawptr(uintptr(fr.dst) + fp.offset), fp); serr != nil {
						fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
						return serr
					}
				} else {
					cpath := push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
					append(stack, Doc_Frame{val_node = v, group_len = 1, dst = rawptr(uintptr(fr.dst) + fp.offset), ti = fp.ti, path_idx = cpath, in_group = true}) or_return
				}
			}
		} else if !has_attr {
			return doc_refuse(cx, fr, node.lo, .Expected_Object)
		} else if cx.read.refuse_unknown {
			return doc_refuse(cx, fr, node.lo, .Unknown_Field, tape.Step(tape.Name(tape.TEXT_KEY)))
		}
		return check_required_plan(cx, fr, sp, &seen, node.lo + u64(node.n)) if sp.has_required else nil
	}

	if .Attribute in cx.doc.present { fill_struct_attributes(cx, fr, sp, v, &seen) or_return }

	// Fast path: when dups is neither `.Last` nor `.Refuse`, scalar child elements (`fi < 64`) decode in place
	// without touching `bmap`, `buckets`, `occs`, `group_pool`, or `stack`.
	direct_scalars := cx.opts.dups != .Last && cx.opts.dups != .Refuse
	direct_mask, bucketed_mask: u64
	bmap_init := false
	bmap_stack: [64]i32 = ---
	bmap: []i32
	defer if bmap_init && nfields > 64 { delete(bmap, cx.tmp) }

	nodes, src, held := cx.doc.nodes, cx.doc.src, .Held in cx.doc.flags
	for k, end := v + 1, tape.node_after(cx.doc, v); k < end; {
		val := tape.node_after(cx.doc, k)
		ktok := nodes[k]
		mname := string(src[ktok.lo:][:ktok.n]) if (!tape.text_decodes(ktok) && !held) else (read_key_slow(cx, &ktok) or_return)
		fi := plan_find_field(sp, mname)
		if fi < 0 {
			if cx.read.refuse_unknown { return doc_refuse(cx, fr, ktok.lo, .Unknown_Field, tape.Step(tape.Name(path_token_name(cx, ktok)))) }
			k = tape.node_after(cx.doc, val)
			continue
		}
		fp := &sp.fields[fi]
		if fi < 64 {
			bit := u64(1) << uint(fi)
			if direct_mask & bit != 0 { k = tape.node_after(cx.doc, val); continue }
			if direct_scalars && bucketed_mask & bit == 0 && fp.scalar_kind != .None && nodes[val].kind <= .Plain {
				direct_mask |= bit
				seen.lo |= bit
				if serr := fill_scalar_fast(cx, fr, nodes[val], rawptr(uintptr(fr.dst) + fp.offset), fp); serr != nil {
					fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
					return serr
				}
				k = val + 1
				continue
			}
			bucketed_mask |= bit
		}
		if !bmap_init {
			clear(&cx.occs); clear(&cx.buckets)
			bmap = bmap_stack[:nfields] if nfields <= 64 else (make([]i32, nfields, cx.tmp) or_return)
			for i in 0 ..< nfields { bmap[i] = -1 }
			bmap_init = true
		}
		mark_seen(&seen, fi)
		bi := bmap[fi]
		if bi < 0 {
			bi = i32(len(cx.buckets))
			bmap[fi] = bi
			append(&cx.buckets, Field_Bucket{field_idx = fi, first = val, name = fp.name}) or_return
		}
		b := &cx.buckets[bi]
		if b.count == 1 { b.dup_lo = ktok.lo }
		b.count += 1
		append(&cx.occs, Member_Occ{u32(bi), val}) or_return
		k = tape.node_after(cx.doc, val)
	}

	if sp.has_required && (nfields > 64 || (seen.lo & sp.req_mask_lo) != sp.req_mask_lo) {
		at := node.lo
		if cx.doc.format != nil && cx.doc.format.close_end != nil {
			if end_at, has_end := cx.doc.format.close_end(cx.doc, v); has_end { at = end_at }
		}
		check_required_plan(cx, fr, sp, &seen, at) or_return
	}
	if !bmap_init { return nil }
	if cx.opts.dups == .Refuse {
		for b in cx.buckets {
			if b.count > 1 && !sp.fields[b.field_idx].is_list {
				return tape.Fault{at = b.dup_lo, rules = cx.cfg.rules, kind = .Duplicate_Key}
			}
		}
	}
	if len(cx.occs) == 0 { return nil }
	if len(cx.buckets) == 1 {
		b := &cx.buckets[0]
		fp := &sp.fields[b.field_idx]
		if fp.is_string_slice && (b.count > 1 || nodes[b.first].kind != .Array) {
			return fill_string_slice_occs(cx, fr, fp, rawptr(uintptr(fr.dst) + fp.offset), cx.occs[:b.count])
		}
	}
	return push_struct_buckets(cx, fr, sp, stack)
}

@(private = "file")
push_struct_buckets :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	multi_total := 0
	for &b in cx.buckets { if b.count > 1 { multi_total += int(b.count) } }
	if multi_total > 0 {
		pool_base := len(cx.group_pool)
		reserve_grow(&cx.group_pool, multi_total) or_return
		(^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = pool_base + multi_total
		cur := u32(pool_base)
		#reverse for &b in cx.buckets {
			if b.count > 1 { b.lo, cur, b.count = cur, cur + b.count, 0 } else { b.lo = max(u32) }
		}
		for occ in cx.occs {
			b := &cx.buckets[occ.bi]
			if b.lo != max(u32) { cx.group_pool[b.lo + b.count] = occ.val; b.count += 1 }
		}
	}
	reserve_grow(stack, len(cx.buckets)) or_return
	#reverse for b in cx.buckets {
		fp := &sp.fields[b.field_idx]
		cpath := push_path_node(cx, fr.path_idx, tape.Step(tape.Name(b.name)))
		vnode := b.first if b.count == 1 else cx.group_pool[b.lo]
		glo := u32(0) if b.count == 1 else b.lo
		append(stack, Doc_Frame{val_node = vnode, group_lo = glo, group_len = b.count, dst = rawptr(uintptr(fr.dst) + fp.offset), ti = fp.ti, path_idx = cpath, in_group = true}) or_return
	}
	return nil
}

@(private = "file")
fill_string_slice_occs :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, fp: ^Field_Plan, dst: rawptr, occs: []Member_Occ) -> tape.Error {
	n := len(occs)
	raw := (^runtime.Raw_Slice)(dst)
	bytes := alloc_tracked(cx, n * size_of(string), align_of(string), zeroed = false) or_return
	raw.data, raw.len = raw_data(bytes), n
	elem_ti := runtime.type_info_base(fp.ti).variant.(^runtime.Type_Info_Slice).elem
	if bad, serr := fill_string_nodes(cx, fr, ([^]string)(raw.data)[:n], occs, elem_ti); serr != nil {
		parent := push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
		fr.path_idx = push_path_node(cx, parent, tape.Step(tape.Index(bad)))
		return serr
	}
	return nil
}

@(private = "file")
fill_string_nodes :: #force_inline proc(cx: ^Doc_Cx, fr: ^Doc_Frame, dsts: []string, items: []$E, elem_ti: ^runtime.Type_Info) -> (bad_idx: int, err: tape.Error) {
	nodes, src, held, borrow := cx.doc.nodes, cx.doc.src, .Held in cx.doc.flags, cx.read.borrow_strings
	for item, idx in items {
		when E == Member_Occ { tok := nodes[item.val] } else { tok := nodes[item] }
		if tok.kind == .Null { dsts[idx] = ""; continue }
		if (tok.kind == .Plain || tok.kind == .String || tok.kind == .Number) && !tape.text_decodes(tok) && !held {
			span := src[tok.lo:][:tok.n]
			if borrow || len(span) == 0 {
				dsts[idx] = string(span)
			} else {
				out, aerr := alloc_tracked(cx, len(span), 1, zeroed = false)
				if aerr != nil { return idx, aerr }
				intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(span), len(span))
				dsts[idx] = string(out)
			}
			continue
		}
		if serr := fill_token_scalar(cx, fr, tok, &dsts[idx], elem_ti); serr != nil { return idx, serr }
	}
	return -1, nil
}

@(private = "file", cold)
fill_attr_slow :: #force_no_inline proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, af: ^tape.Fact, seen: ^Seen_Fields) -> tape.Error {
	kt, vt := tape.attribute(cx.doc, af^)
	aname := string(cx.doc.src[kt.lo:][:kt.n]) if (!tape.text_decodes(kt) && .Held not_in cx.doc.flags) else (read_key_slow(cx, &kt) or_return)
	if fi := plan_find_field(sp, aname); fi >= 0 {
		mark_seen(seen, fi)
		fp := &sp.fields[fi]
		if fp.scalar_kind != .None {
			if serr := fill_scalar_fast(cx, fr, vt, rawptr(uintptr(fr.dst) + fp.offset), fp); serr != nil {
				fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
				return serr
			}
			return nil
		}
		child_fr := Doc_Frame{path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))}
		if serr := fill_attr_value(cx, &child_fr, vt, rawptr(uintptr(fr.dst) + fp.offset), fp.ti); serr != nil {
			fr.path_idx = child_fr.path_idx
			return serr
		}
		return nil
	}
	if cx.read.refuse_unknown && af.marks & cx.cfg.ignore_attr_marks == {} {
		return doc_refuse(cx, fr, af.lo, .Unknown_Field, tape.Step(tape.Name(path_token_name(cx, kt))))
	}
	return nil
}

// Hot attribute loop: splits standard quoted `name="val"` / `name='val'` attributes inline without
// calling `tape.attribute`, routing decoded/unquoted/boolean/DTD attributes to cold `fill_attr_slow`.
@(private = "file")
fill_struct_attributes :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, v: tape.Node_Index, seen: ^Seen_Fields) -> (has_attr: bool, err: tape.Error) {
	doc := cx.doc
	src := doc.src
	held := .Held in doc.flags
	for &af in tape.facts_of(doc, v) {
		if af.kind != .Attribute { continue }
		has_attr = true
		p, n := int(af.spelling), int(af.n)
		if !held && af.marks & {.Name_Decodes, .Decodes} == {} && p + 3 <= n {
			span := src[af.lo:][:n]
			q := span[p + 1]
			if span[p] == '=' && (q == '"' || q == '\'') && span[n - 1] == q {
				aname := string(span[:p])
				if fi := plan_find_field(sp, aname); fi >= 0 {
					mark_seen(seen, fi)
					vt := tape.Token{lo = af.lo + u64(p + 2), n = u32(n - p - 3), kind = .String}
					fp := &sp.fields[fi]
					if fp.scalar_kind != .None {
						if serr := fill_scalar_fast(cx, fr, vt, rawptr(uintptr(fr.dst) + fp.offset), fp); serr != nil {
							fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
							return has_attr, serr
						}
					} else {
						child_fr := Doc_Frame{path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))}
						if serr := fill_attr_value(cx, &child_fr, vt, rawptr(uintptr(fr.dst) + fp.offset), fp.ti); serr != nil {
							fr.path_idx = child_fr.path_idx
							return has_attr, serr
						}
					}
				} else if cx.read.refuse_unknown && af.marks & cx.cfg.ignore_attr_marks == {} {
					return has_attr, doc_refuse(cx, fr, af.lo, .Unknown_Field, tape.Step(tape.Name(aname)))
				}
				continue
			}
		}
		fill_attr_slow(cx, fr, sp, &af, seen) or_return
	}
	return has_attr, nil
}

@(private = "file")
fill_attr_value :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, tok: tape.Token, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	cur_dst, cur_ti := dst, ti
	seen: [32]^runtime.Type_Info = ---
	nseen := 0
	for {
		base := runtime.type_info_base(cur_ti)
		if u, is_u := base.variant.(^runtime.Type_Info_Union); is_u && len(u.variants) == 1 && !u.no_nil {
			for s in seen[:nseen] {
				if s == base { return tape.Bad_Option{"type"} }
			}
			if nseen >= len(seen) { return tape.Bad_Option{"type"} }
			seen[nseen] = base
			nseen += 1
			set_union_tag(cur_dst, u, cur_ti.size, 1)
			cur_ti = u.variants[0]
			continue
		}
		if ptr, is_p := base.variant.(^runtime.Type_Info_Pointer); is_p && ptr.elem != nil {
			for s in seen[:nseen] {
				if s == base { return tape.Bad_Option{"type"} }
			}
			if nseen >= len(seen) { return tape.Bad_Option{"type"} }
			seen[nseen] = base
			nseen += 1
			p := (^rawptr)(cur_dst)^
			if p == nil {
				bytes := alloc_tracked(cx, ptr.elem.size, ptr.elem.align) or_return
				p = raw_data(bytes)
				(^rawptr)(cur_dst)^ = p
			}
			cur_dst, cur_ti = p, ptr.elem
			continue
		}
		return fill_token_scalar(cx, fr, tok, cur_dst, cur_ti)
	}
}

@(private = "file")
collect_list_elems :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame) -> (elems: []tape.Node_Index, pool_restore: int, err: tape.Error) {
	pool_restore = -1
	arr_node := tape.NO_NODE
	if fr.in_group {
		if fr.group_len == 0 { return nil, -1, nil }
		if fr.group_len == 1 {
			if cx.doc.nodes[fr.val_node].kind == .Array { arr_node = fr.val_node } else { return ([^]tape.Node_Index)(&fr.val_node)[:1], -1, nil }
		} else {
			return cx.group_pool[fr.group_lo:][:fr.group_len], -1, nil
		}
	} else {
		node := cx.doc.nodes[fr.val_node]
		if node.kind == .Null { return nil, -1, nil }
		if node.kind != .Array { return nil, -1, doc_refuse(cx, fr, node.lo, .Expected_Array) }
		arr_node = fr.val_node
	}
	base := len(cx.group_pool)
	reserve_grow(&cx.group_pool, int(tape.child_count(cx.doc, arr_node, cx.doc.nodes[arr_node]))) or_return
	for c, end := arr_node + 1, tape.node_after(cx.doc, arr_node); c < end; c = tape.node_after(cx.doc, c) {
		append(&cx.group_pool, c) or_return
	}
	return cx.group_pool[base:], base, nil
}

@(private = "file")
push_list_frames :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, elems: []tape.Node_Index, data: rawptr, elem_size: int, elem_ti: ^runtime.Type_Info, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	sk := classify_scalar(elem_ti)
	if sk != .None {
		if sk == .String {
			if bad, serr := fill_string_nodes(cx, fr, ([^]string)(data)[:len(elems)], elems, elem_ti); serr != nil {
				fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Index(bad)))
				return serr
			}
			return nil
		}
		fp := Field_Plan{ti = elem_ti, size = elem_size, scalar_kind = sk}
		nodes := cx.doc.nodes
		for elem_node, idx in elems {
			if serr := fill_scalar_fast(cx, fr, nodes[elem_node], rawptr(uintptr(data) + uintptr(idx * elem_size)), &fp); serr != nil {
				fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Index(idx)))
				return serr
			}
		}
		return nil
	}
	reserve_grow(stack, len(elems)) or_return
	for idx := len(elems) - 1; idx >= 0; idx -= 1 {
		cpath := push_path_node(cx, fr.path_idx, tape.Step(tape.Index(idx)))
		append(stack, Doc_Frame{val_node = elems[idx], dst = rawptr(uintptr(data) + uintptr(idx * elem_size)), ti = elem_ti, path_idx = cpath}) or_return
	}
	return nil
}

@(private = "file")
fill_dynamic_array :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Dynamic_Array, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if info.elem_size == 0 { return tape.Bad_Option{"type"} }
	elems, pool_restore := collect_list_elems(cx, fr) or_return
	defer if pool_restore >= 0 { (^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = pool_restore } else { release_group(cx, fr) }
	raw := (^runtime.Raw_Dynamic_Array)(fr.dst)
	old_alloc := raw.allocator
	if raw.allocator.procedure == nil { raw.allocator = cx.caller }
	if len(elems) == 0 { raw.len = 0; return nil }
	bytes := alloc_tracked(cx, len(elems) * info.elem_size, info.elem.align) or_return
	if raw.data != nil {
		append(&cx.deferred_frees, Deferred_Free{raw.data, raw.cap * info.elem_size, old_alloc if old_alloc.procedure != nil else cx.caller}) or_return
	}
	raw.data, raw.len, raw.cap = raw_data(bytes), len(elems), len(elems)
	return push_list_frames(cx, fr, elems, raw.data, info.elem_size, info.elem, stack)
}

@(private = "file")
fill_slice :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Slice, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if info.elem_size == 0 { return tape.Bad_Option{"type"} }
	elems, pool_restore := collect_list_elems(cx, fr) or_return
	defer if pool_restore >= 0 { (^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = pool_restore } else { release_group(cx, fr) }
	raw := (^runtime.Raw_Slice)(fr.dst)
	if len(elems) == 0 { raw^ = {}; return nil }
	bytes := alloc_tracked(cx, len(elems) * info.elem_size, info.elem.align) or_return
	raw.data, raw.len = raw_data(bytes), len(elems)
	return push_list_frames(cx, fr, elems, raw.data, info.elem_size, info.elem, stack)
}

@(private = "file")
fill_fixed_array :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, elem_ti: ^runtime.Type_Info, elem_size, count: int, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if elem_size == 0 { return tape.Bad_Option{"type"} }
	elems, pool_restore := collect_list_elems(cx, fr) or_return
	defer if pool_restore >= 0 { (^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = pool_restore } else { release_group(cx, fr) }
	if len(elems) > count { return doc_refuse(cx, fr, cx.doc.nodes[elems[count]].lo, .Too_Many, tape.Step(tape.Index(count))) }
	if len(elems) < count {
		at := cx.doc.nodes[elems[len(elems) - 1]].lo if len(elems) > 0 else cx.doc.nodes[fr.val_node].lo
		return doc_refuse(cx, fr, at, .Too_Few)
	}
	return push_list_frames(cx, fr, elems, fr.dst, elem_size, elem_ti, stack)
}

@(private = "file")
fill_doc_map :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Map, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	v, ok := group_pick(cx, fr)
	release_group(cx, fr)
	if !ok { return nil }
	node := cx.doc.nodes[v]
	if node.kind == .Null { return nil }
	if node.kind != .Object { return doc_refuse(cx, fr, node.lo, .Expected_Object) }
	if runtime.type_info_base(info.key).id != string { return tape.Bad_Option{"map"} }

	Map_Entry :: struct { key_tok: tape.Token, key_str: string, first: tape.Node_Index, count, lo: u32, dup_lo: u64, cpath: int, owned_tmp: bool }
	occs := make([dynamic]Member_Occ, 0, 8, cx.tmp) or_return
	defer delete(occs)
	entries := make([dynamic]Map_Entry, 0, 8, cx.tmp) or_return
	defer { for e in entries { if e.owned_tmp { delete(e.key_str, cx.tmp) } }; delete(entries) }

	nodes, src, held := cx.doc.nodes, cx.doc.src, .Held in cx.doc.flags
	for k, end := v + 1, tape.node_after(cx.doc, v); k < end; {
		val := tape.node_after(cx.doc, k)
		ktok := nodes[k]
		kname, in_buf := read_stable_or_buf_key(cx, &ktok, src, held) or_return
		ei := -1
		for &e, idx in entries { if e.key_str == kname { ei = idx; break } }
		if ei < 0 {
			stored, owned := kname, false
			if in_buf && len(kname) > 0 {
				buf := make([]u8, len(kname), cx.tmp) or_return
				copy(buf, kname)
				stored, owned = string(buf), true
			}
			if _, aerr := append(&entries, Map_Entry{key_tok = ktok, key_str = stored, first = val, owned_tmp = owned}); aerr != nil {
				if owned { delete(stored, cx.tmp) }
				return aerr
			}
			ei = len(entries) - 1
		}
		e := &entries[ei]
		if e.count == 1 { e.dup_lo = ktok.lo }
		e.count += 1
		append(&occs, Member_Occ{u32(ei), val}) or_return
		k = tape.node_after(cx.doc, val)
	}

	val_is_list := can_be_list(info.value)
	for e in entries {
		if e.count > 1 && cx.opts.dups == .Refuse && !val_is_list { return tape.Fault{at = e.dup_lo, rules = cx.cfg.rules, kind = .Duplicate_Key} }
	}
	if len(entries) == 0 { return nil }

	multi_total := 0
	for &e in entries { if e.count > 1 { multi_total += int(e.count) } }
	if multi_total > 0 {
		pool_base := len(cx.group_pool)
		reserve_grow(&cx.group_pool, multi_total) or_return
		(^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = pool_base + multi_total
		cur := u32(pool_base)
		#reverse for &e in entries {
			if e.count > 1 { e.lo, cur, e.count = cur, cur + e.count, 0 } else { e.lo = max(u32) }
		}
		for occ in occs {
			e := &entries[occ.bi]
			if e.lo != max(u32) { cx.group_pool[e.lo + e.count] = occ.val; e.count += 1 }
		}
	}

	zero := make([]u8, info.value.size, cx.tmp) or_return
	defer delete(zero, cx.tmp)

	raw := (^runtime.Raw_Map)(fr.dst)
	orig_alloc := raw.allocator if raw.allocator.procedure != nil else cx.caller
	wa := work_alloc(cx)
	raw.allocator = wa
	defer raw.allocator = orig_alloc

	for &e in entries {
		kstr, cloned := clone_map_key(cx, e.key_str, e.owned_tmp, wa) or_return
		_, _, just_inserted, merr := runtime.__dynamic_map_entry(raw, info.map_info, &kstr, raw_data(zero))
		if merr != nil {
			if cloned { delete(kstr, wa) }
			return runtime.Allocator_Error.Out_Of_Memory
		}
		if !just_inserted && cloned { delete(kstr, wa) }
		e.cpath = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(path_token_name(cx, e.key_tok))))
	}

	reserve_grow(stack, len(entries)) or_return
	#reverse for e in entries {
		k := e.key_str
		slot := runtime.__dynamic_map_get(raw, info.map_info, info.map_info.key_hasher(&k, runtime.map_seed(raw^)), &k)
		if slot == nil { return runtime.Allocator_Error.Out_Of_Memory }
		vnode := e.first if e.count == 1 else cx.group_pool[e.lo]
		glo := u32(0) if e.count == 1 else e.lo
		append(stack, Doc_Frame{val_node = vnode, group_lo = glo, group_len = e.count, dst = slot, ti = info.value, path_idx = e.cpath, in_group = true}) or_return
	}
	return nil
}

@(private = "file")
fill_pointer :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Pointer, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if info.elem == nil { return tape.Bad_Option{"type"} }
	v, ok := group_pick(cx, fr)
	if !ok { release_group(cx, fr); return nil }
	single := !fr.in_group || fr.group_len <= 1
	if cx.doc.nodes[v].kind == .Null && single && !has_attributes(cx.doc, v) {
		release_group(cx, fr)
		(^rawptr)(fr.dst)^ = nil
		return nil
	}
	p := (^rawptr)(fr.dst)^
	if p == nil {
		bytes := alloc_tracked(cx, info.elem.size, info.elem.align) or_return
		p = raw_data(bytes)
		(^rawptr)(fr.dst)^ = p
	}
	append(stack, Doc_Frame{val_node = v, group_lo = fr.group_lo, group_len = fr.group_len, dst = p, ti = info.elem, path_idx = fr.path_idx, in_group = fr.in_group}) or_return
	return nil
}

@(private = "file")
fill_doc_union :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Union, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	v, ok := group_pick(cx, fr)
	if !ok { release_group(cx, fr); return nil }
	single := !fr.in_group || fr.group_len <= 1
	if cx.doc.nodes[v].kind == .Null && !info.no_nil && single && !has_attributes(cx.doc, v) {
		release_group(cx, fr)
		intrinsics.mem_zero(fr.dst, fr.ti.size)
		return nil
	}
	if len(info.variants) == 0 { release_group(cx, fr); return doc_refuse(cx, fr, cx.doc.nodes[v].lo, .No_Arm) }
	if len(info.variants) == 1 {
		set_union_tag(fr.dst, info, fr.ti.size, u64(0 if info.no_nil else 1))
		append(stack, Doc_Frame{val_node = v, group_lo = fr.group_lo, group_len = fr.group_len, dst = fr.dst, ti = info.variants[0], path_idx = fr.path_idx, in_group = fr.in_group}) or_return
		return nil
	}
	work := make([]u8, fr.ti.size, cx.tmp) or_return
	ta, ta_err := new(Trial_Alloc, cx.tmp)
	if ta_err != nil { delete(work, cx.tmp); return ta_err }
	ta^ = {backing = cx.alloc}
	ta.blocks.allocator = cx.tmp
	tr := Union_Trial {
		val_node = v, group_lo = fr.group_lo, group_len = fr.group_len, dst = fr.dst, ti = info, ti_size = fr.ti.size,
		path_idx = fr.path_idx, stack_base = len(stack), next_var = 1, path_len = len(cx.path_nodes),
		pool_len = len(cx.group_pool), work = work, alloc = ta, in_group = fr.in_group,
	}
	if _, aerr := append(&cx.trials, tr); aerr != nil { free_trial(cx, &tr); return aerr }
	if perr := push_union_variant(&cx.trials[len(cx.trials) - 1], 0, stack); perr != nil {
		popped := pop(&cx.trials)
		free_trial(cx, &popped)
		return perr
	}
	return nil
}

// ---------------------------------------------------------------------------
// Struct plan cache (reuses prebuilt `read.plan` when present) & field lookup
// ---------------------------------------------------------------------------

@(private = "file")
classify_scalar :: proc "contextless" (ti: ^runtime.Type_Info) -> Scalar_Kind {
	if ti.id == typed.Raw { return .None }
	if ti.id == time.Time { return .Other }
	base := runtime.type_info_base(ti)
	#partial switch info in base.variant {
	case ^runtime.Type_Info_String:  return .String if (!info.is_cstring && info.encoding == .UTF_8) else .Other
	case ^runtime.Type_Info_Boolean: return .Bool if base.size == 1 else .Other
	case ^runtime.Type_Info_Integer:
		if info.endianness == .Platform || info.endianness == (.Little if ODIN_ENDIAN == .Little else .Big) {
			if info.signed {
				if base.size == 4 { return .I32 }
				if base.size == 8 { return .I64 }
			} else if base.size == 8 {
				return .U64
			}
		}
		return .Other
	case ^runtime.Type_Info_Float: return .F64 if (info.endianness == .Platform && base.size == 8) else .Other
	case ^runtime.Type_Info_Enum:  return .Other
	}
	return .None
}

@(private = "file")
is_string_slice :: #force_inline proc "contextless" (ti: ^runtime.Type_Info) -> bool {
	sl, ok := runtime.type_info_base(ti).variant.(^runtime.Type_Info_Slice)
	if !ok || sl.elem.id == typed.Raw { return false }
	sb, sok := runtime.type_info_base(sl.elem).variant.(^runtime.Type_Info_String)
	return sok && !sb.is_cstring && sb.encoding == .UTF_8
}

@(private = "file")
fnv1a_32 :: #force_inline proc "contextless" (s: string) -> u32 #no_bounds_check {
	h := u32(2166136261)
	b := raw_data(s)
	for i in 0 ..< len(s) { h = (h ~ u32(b[i])) * 16777619 }
	return h
}

@(private = "file")
add_field_plan :: #force_inline proc "contextless" (sp: ^Struct_Plan, fields: []Field_Plan, count: ^int, name: string, offset: uintptr, fti: ^runtime.Type_Info, req: bool) {
	idx := count^
	is_txt := name == tape.TEXT_KEY || name == "$text"
	if is_txt {
		if sp.has_text { sp.has_multi_text = true } else { sp.text_field = i32(idx) }
		sp.has_text = true
	}
	if req {
		sp.has_required = true
		if idx < 64 { sp.req_mask_lo |= u64(1) << uint(idx) }
	}
	fields[idx] = {
		name = name, offset = offset, ti = fti, size = fti.size,
		scalar_kind = classify_scalar(fti), required = req,
		is_text = is_txt, is_list = can_be_list(fti), is_string_slice = is_string_slice(fti),
	}
	count^ = idx + 1
}

@(private = "file")
destroy_struct_plan :: proc(sp: ^Struct_Plan, tmp: runtime.Allocator) {
	for s in sp.owned_names { delete(s, tmp) }
	delete(sp.owned_names)
	delete(sp.fields)
	delete(sp.slots, tmp)
}

@(private = "file")
get_struct_plan :: proc(cx: ^Doc_Cx, ti: ^runtime.Type_Info, info: ^runtime.Type_Info_Struct) -> (plan: ^Struct_Plan, err: runtime.Allocator_Error) {
	if cx.last_plan_idx < len(cx.plans) && cx.plans[cx.last_plan_idx].tid == ti.id { return &cx.plans[cx.last_plan_idx], nil }
	for &sp, idx in cx.plans {
		if sp.tid == ti.id { cx.last_plan_idx = idx; return &sp, nil }
	}

	sp := Struct_Plan{tid = ti.id, text_field = -1}
	count := 0
	if cursor, found := typed.plan_find_struct(cx.read.plan, ti.id); found {
		fields_dyn, ferr := make([dynamic]Field_Plan, cursor.count, cursor.count, cx.tmp)
		if ferr != nil { return nil, ferr }
		for i in 0 ..< cursor.count {
			f := typed.plan_struct_field(cursor, i)
			add_field_plan(&sp, fields_dyn[:], &count, f.name, f.offset, type_info_of(f.type), f.required)
		}
		sp.fields = fields_dyn
	} else {
		fields_dyn, ferr := make([dynamic]Field_Plan, 0, int(info.field_count), cx.tmp)
		if ferr != nil { return nil, ferr }
		sp.fields = fields_dyn
		if gerr := gather_struct_fields(cx, &sp, &sp.fields, info, 0); gerr != nil {
			destroy_struct_plan(&sp, cx.tmp)
			return nil, gerr
		}
		count = len(sp.fields)
	}

	if count > 8 {
		cap_slots := 16
		for cap_slots < count * 2 { cap_slots <<= 1 }
		slots, serr := make([]i32, cap_slots, cx.tmp)
		if serr != nil {
			destroy_struct_plan(&sp, cx.tmp)
			return nil, serr
		}
		mask := u32(cap_slots - 1)
		for i in 0 ..< cap_slots { slots[i] = -1 }
		for &fp, fi in sp.fields {
			s := fnv1a_32(fp.name) & mask
			for {
				cur := slots[s]
				if cur < 0 { slots[s] = i32(fi); break }
				if sp.fields[cur].name == fp.name { break }
				s = (s + 1) & mask
			}
		}
		sp.slots, sp.mask = slots, mask
	}
	if _, aerr := append(&cx.plans, sp); aerr != nil {
		destroy_struct_plan(&sp, cx.tmp)
		return nil, aerr
	}
	cx.last_plan_idx = len(cx.plans) - 1
	return &cx.plans[cx.last_plan_idx], nil
}

@(private = "file")
plan_find_field :: #force_inline proc "contextless" (sp: ^Struct_Plan, name: string) -> int #no_bounds_check {
	if sp.has_text && len(name) == 5 && raw_data(name)[0] == '#' && name == tape.TEXT_KEY { return int(sp.text_field) }
	if len(sp.slots) == 0 {
		n := len(name)
		if n == 0 { return -1 }
		c0 := raw_data(name)[0]
		for &fp, i in sp.fields {
			if len(fp.name) == n && raw_data(fp.name)[0] == c0 && fp.name == name { return i }
		}
		return -1
	}
	mask := sp.mask
	slot := fnv1a_32(name) & mask
	for {
		idx := sp.slots[slot]
		if idx < 0 { return -1 }
		if sp.fields[idx].name == name { return int(idx) }
		slot = (slot + 1) & mask
	}
}

// ---------------------------------------------------------------------------
// Fast scalar decoders, bit sets, token readers, and rollback helpers
// ---------------------------------------------------------------------------

@(private = "file")
write_size :: #force_inline proc "contextless" (at: uintptr, v: u64, size: int) {
	switch size {
	case 1: (^u8)(at)^ = u8(v)
	case 2: (^u16)(at)^ = u16(v)
	case 4: (^u32)(at)^ = u32(v)
	case 8: (^u64)(at)^ = v
	}
}

@(private = "file")
parse_i64_fast :: #force_inline proc "contextless" (s: []u8) -> (i64, bool) #no_bounds_check {
	n := len(s)
	if n == 0 { return 0, false }
	p := raw_data(s)
	neg, i := false, 0
	if p[0] == '-' {
		neg, i = true, 1
		if n == 1 { return 0, false }
	}
	digits := n - i
	if digits > 18 { return 0, false }
	c0 := p[i]
	if c0 == '0' { return 0, digits == 1 }
	if c0 < '1' || c0 > '9' { return 0, false }
	acc := u64(c0 - '0')
	for j := i + 1; j < n; j += 1 {
		d := p[j] - '0'
		if d >= 10 { return 0, false }
		acc = acc * 10 + u64(d)
	}
	return -i64(acc) if neg else i64(acc), true
}

@(private = "file")
parse_u64_fast :: #force_inline proc "contextless" (s: []u8) -> (u64, bool) #no_bounds_check {
	n := len(s)
	if n == 0 || n > 19 { return 0, false }
	p := raw_data(s)
	c0 := p[0]
	if c0 == '0' { return 0, n == 1 }
	if c0 < '1' || c0 > '9' { return 0, false }
	acc := u64(c0 - '0')
	for j := 1; j < n; j += 1 {
		d := p[j] - '0'
		if d >= 10 { return 0, false }
		acc = acc * 10 + u64(d)
	}
	return acc, true
}

@(private = "file")
fill_scalar_fast :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, tok: tape.Token, dst: rawptr, fp: ^Field_Plan) -> tape.Error {
	if tok.kind == .Null { intrinsics.mem_zero(dst, fp.size); return nil }
	raw_ok := !tape.text_decodes(tok) && .Held not_in cx.doc.flags
	switch fp.scalar_kind {
	case .String:
		if tok.kind == .String || tok.kind == .Plain || tok.kind == .Number {
			if raw_ok {
				span := cx.doc.src[tok.lo:][:tok.n]
				if cx.read.borrow_strings || len(span) == 0 { (^string)(dst)^ = string(span); return nil }
				out := alloc_tracked(cx, len(span), 1, zeroed = false) or_return
				intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(span), len(span))
				(^string)(dst)^ = string(out)
				return nil
			}
			(^string)(dst)^ = clone_token(cx, tok) or_return
			return nil
		}
	case .Bool:
		if raw_ok {
			s := cx.doc.src[tok.lo:][:tok.n]
			if len(s) == 4 && s[0] == 't' && s[1] == 'r' && s[2] == 'u' && s[3] == 'e' { (^bool)(dst)^ = true; return nil }
			if len(s) == 5 && s[0] == 'f' && s[1] == 'a' && s[2] == 'l' && s[3] == 's' && s[4] == 'e' { (^bool)(dst)^ = false; return nil }
		}
	case .I32:
		if raw_ok {
			if v, ok := parse_i64_fast(cx.doc.src[tok.lo:][:tok.n]); ok && v >= i64(min(i32)) && v <= i64(max(i32)) {
				(^i32)(dst)^ = i32(v)
				return nil
			}
		}
	case .I64:
		if raw_ok {
			if v, ok := parse_i64_fast(cx.doc.src[tok.lo:][:tok.n]); ok { (^i64)(dst)^ = v; return nil }
		}
	case .U64:
		if raw_ok {
			if v, ok := parse_u64_fast(cx.doc.src[tok.lo:][:tok.n]); ok { (^u64)(dst)^ = v; return nil }
		}
	case .F64:
		if raw_ok && tok.n > 0 {
			if num, ok := spell.number_strict(cx.doc.src, tok.lo, tok.lo + u64(tok.n)); ok {
				#partial switch num.kind {
				case .Float:
					fv := transmute(f64)num.bits
					if !math.is_nan(fv) && !math.is_inf(fv) { (^f64)(dst)^ = fv; return nil }
				case .Int:
					fv := f64(i64(num.bits))
					if num.bits == 0 && cx.doc.src[tok.lo] == '-' { fv = -fv }
					(^f64)(dst)^ = fv
					return nil
				case .Uint:
					(^f64)(dst)^ = f64(num.bits)
					return nil
				}
			}
		}
	case .Other, .None:
	}
	return fill_token_scalar(cx, fr, tok, dst, fp.ti)
}

@(private = "file")
mark_seen :: #force_inline proc "contextless" (s: ^Seen_Fields, idx: int) {
	if idx < 64 { s.lo |= u64(1) << uint(idx) } else if idx - 64 < len(s.hi) { s.hi[idx - 64] = true }
}

@(private = "file")
is_seen :: #force_inline proc "contextless" (s: ^Seen_Fields, idx: int) -> bool {
	return (s.lo & (u64(1) << uint(idx))) != 0 if idx < 64 else (idx - 64 < len(s.hi) && s.hi[idx - 64])
}

@(private = "file")
check_required_plan :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, seen: ^Seen_Fields, at: u64) -> tape.Error {
	if !sp.has_required || (len(sp.fields) <= 64 && (seen.lo & sp.req_mask_lo) == sp.req_mask_lo) { return nil }
	for &fp, fi in sp.fields {
		if fp.required && !is_seen(seen, fi) { return doc_refuse(cx, fr, at, .Missing_Field, tape.Step(tape.Name(fp.name))) }
	}
	return nil
}

@(private = "file")
fill_doc_bit_set :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Bit_Set) -> tape.Error {
	elems, pool_restore := collect_list_elems(cx, fr) or_return
	defer if pool_restore >= 0 { (^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = pool_restore } else { release_group(cx, fr) }
	intrinsics.mem_zero(fr.dst, fr.ti.size)
	einfo, is_enum := runtime.type_info_base(info.elem).variant.(^runtime.Type_Info_Enum)
	enum_int := cx.read.plan != nil && cx.read.plan.options.enums == .Int
	count := info.upper - info.lower + 1
	for elem_node, idx in elems {
		tok := cx.doc.nodes[elem_node]
		step := tape.Step(tape.Index(idx))
		val: i64
		if is_enum && !enum_int {
			if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Name, step) }
			s := read_token_tmp(cx, tok) or_return
			found := false
			for ename, ei in einfo.names { if ename == s { val, found = i64(einfo.values[ei]), true; break } }
			if !found { return doc_refuse(cx, fr, tok.lo, .Not_A_Member, step) }
		} else if is_enum {
			if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Integer, step) }
			s := read_token_tmp(cx, tok) or_return
			n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
			if !ok || n.kind == .Float { return doc_refuse(cx, fr, tok.lo, .Expected_Integer, step) }
			bi, has_bi := runtime.type_info_base(einfo.base).variant.(^runtime.Type_Info_Integer)
			ev, found := typed.enum_lookup_by_number(einfo, has_bi && bi.signed, n)
			if !found { return doc_refuse(cx, fr, tok.lo, .Not_A_Member, step) }
			val = i64(ev)
		} else {
			if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Integer, step) }
			s := read_token_tmp(cx, tok) or_return
			n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
			if !ok || n.kind == .Float { return doc_refuse(cx, fr, tok.lo, .Expected_Integer, step) }
			if n.kind != .Int { return doc_refuse(cx, fr, tok.lo, .Below_Minimum if len(s) > 0 && s[0] == '-' else .Above_Maximum, step) }
			val = i64(n.bits)
		}
		bit := val - info.lower
		if bit < 0 { return doc_refuse(cx, fr, tok.lo, .Below_Minimum, step) }
		if bit >= count { return doc_refuse(cx, fr, tok.lo, .Above_Maximum, step) }
		(^u8)(uintptr(fr.dst) + uintptr(bit / 8))^ |= 1 << uint(bit % 8)
	}
	return nil
}

@(private = "file")
fill_scalar :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, v: tape.Node_Index, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	node := cx.doc.nodes[v]
	if ti.id == typed.Raw {
		lo, hi := node.lo, node.lo + u64(node.n)
		if node.kind > .Plain {
			hi = lo
			if cx.doc.format != nil && cx.doc.format.close_end != nil {
				if end, ok := cx.doc.format.close_end(cx.doc, v); ok { hi = end }
			}
		}
		return store_raw_span(cx, dst, lo, hi)
	}
	return fill_token_scalar(cx, fr, node, dst, ti)
}

@(private = "file")
store_raw_span :: proc(cx: ^Doc_Cx, dst: rawptr, lo, hi: u64) -> tape.Error {
	if lo >= hi { (^string)(dst)^ = ""; return nil }
	span := cx.doc.src[lo:hi]
	if cx.read.borrow_strings { (^string)(dst)^ = string(span); return nil }
	out := alloc_tracked(cx, len(span), 1, zeroed = false) or_return
	intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(span), len(span))
	(^string)(dst)^ = string(out)
	return nil
}

@(private = "file")
fill_token_scalar :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, tok: tape.Token, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	if ti.id == typed.Raw { return store_raw_span(cx, dst, tok.lo, tok.lo + u64(tok.n)) }
	if tok.kind == .Null { intrinsics.mem_zero(dst, ti.size); return nil }
	if ti.id == time.Time {
		#partial switch tok.kind {
		case .Number:
			if cx.doc.format != nil && cx.doc.format.number != nil {
				n := cx.doc.format.number(cx.doc.src, tok)
				#partial switch n.kind {
				case .Int:
					nsec, past := intrinsics.overflow_mul(i64(n.bits), 1_000_000_000)
					if past { return doc_refuse(cx, fr, tok.lo, .Out_Of_Range) }
					(^time.Time)(dst)^ = {_nsec = nsec}
					return nil
				case .Float:
					nsec := transmute(f64)n.bits * 1e9
					if !(abs(nsec) < f64(max(i64))) { return doc_refuse(cx, fr, tok.lo, .Out_Of_Range) }
					(^time.Time)(dst)^ = {_nsec = i64(nsec)}
					return nil
				}
				return doc_refuse(cx, fr, tok.lo, .Out_Of_Range)
			}
			fallthrough
		case .String, .Plain:
			s := read_token_tmp(cx, tok) or_return
			nsec, spelled, in_range := spell.date_time_nsec(s, false)
			if !spelled { return doc_refuse(cx, fr, tok.lo, .Bad_Date_Time) }
			if !in_range { return doc_refuse(cx, fr, tok.lo, .Out_Of_Range) }
			(^time.Time)(dst)^ = {_nsec = nsec}
			return nil
		case:
			return doc_refuse(cx, fr, tok.lo, .Expected_Date_Time)
		}
	}
	base := runtime.type_info_base(ti)
	#partial switch info in base.variant {
	case ^runtime.Type_Info_String:
		if info.is_cstring || info.encoding != .UTF_8 { return tape.Bad_Option{"type"} }
		if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_String) }
		if tok.kind == .True || tok.kind == .False {
			w := "true" if tok.kind == .True else "false"
			if cx.read.borrow_strings { (^string)(dst)^ = w } else {
				out := alloc_tracked(cx, len(w), 1, zeroed = false) or_return
				intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(w), len(w))
				(^string)(dst)^ = string(out)
			}
		} else {
			(^string)(dst)^ = clone_token(cx, tok) or_return
		}
		return nil
	case ^runtime.Type_Info_Boolean:
		if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Bool) }
		s := read_token_tmp(cx, tok) or_return
		val := tok.kind == .True || s == "true"
		if !val && tok.kind != .False && s != "false" { return doc_refuse(cx, fr, tok.lo, .Expected_Bool) }
		if base.size != 1 && base.size != 2 && base.size != 4 && base.size != 8 { return tape.Bad_Option{"type"} }
		write_size(uintptr(dst), 1 if val else 0, base.size)
		return nil
	case ^runtime.Type_Info_Integer:
		return fill_integer_token(cx, fr, tok, dst, info, base.size)
	case ^runtime.Type_Info_Float:
		if info.endianness != .Platform { return tape.Bad_Option{"type"} }
		if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Number) }
		s := read_token_tmp(cx, tok) or_return
		n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
		if !ok { return doc_refuse(cx, fr, tok.lo, .Expected_Number) }
		minus := len(s) > 0 && s[0] == '-'
		fv: f64
		switch n.kind {
		case .Int:   fv = f64(i64(n.bits)); if n.bits == 0 && minus { fv = -fv }
		case .Uint:  fv = f64(n.bits)
		case .Float: fv = transmute(f64)n.bits
		case .Wide:
			parsed, pok := strconv.parse_f64(s)
			if !pok || math.is_nan(parsed) || math.is_inf(parsed) { return doc_refuse(cx, fr, tok.lo, .Below_Minimum if minus else .Above_Maximum) }
			fv = parsed
		}
		if math.is_nan(fv) { return doc_refuse(cx, fr, tok.lo, .Expected_Number) }
		if math.is_inf(fv) { return doc_refuse(cx, fr, tok.lo, .Below_Minimum if fv < 0 else .Above_Maximum) }
		switch base.size {
		case 4:
			v32 := f32(fv)
			if n.kind == .Int && n.bits != 0 {
				v32 = f32(i64(n.bits))
			} else if n.kind == .Uint {
				v32 = f32(n.bits)
			}
			if (n.kind == .Float || n.kind == .Wide) && typed.f32_double_rounds(fv) {
				if parsed, pok := strconv.parse_f32(s); pok || abs(parsed) > max(f32) {
					v32 = parsed
				}
			}
			if math.is_inf(f64(v32)) { return doc_refuse(cx, fr, tok.lo, .Below_Minimum if v32 < 0 else .Above_Maximum) }
			(^f32)(dst)^ = v32
		case 8: (^f64)(dst)^ = fv
		case:   return tape.Bad_Option{"type"}
		}
		return nil
	case ^runtime.Type_Info_Enum:
		if cx.read.plan != nil && cx.read.plan.options.enums == .Int {
			if bi, ok := runtime.type_info_base(info.base).variant.(^runtime.Type_Info_Integer); ok {
				if bi.endianness != .Platform && bi.endianness != (.Little if ODIN_ENDIAN == .Little else .Big) { return tape.Bad_Option{"type"} }
				if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Integer) }
				s := read_token_tmp(cx, tok) or_return
				n, nok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
				if !nok || n.kind == .Float { return doc_refuse(cx, fr, tok.lo, .Expected_Integer) }
				ev, found := typed.enum_lookup_by_number(info, bi.signed, n)
				if !found { return doc_refuse(cx, fr, tok.lo, .Not_A_Member) }
				if base.size != 1 && base.size != 2 && base.size != 4 && base.size != 8 { return tape.Bad_Option{"type"} }
				write_size(uintptr(dst), ev, base.size)
				return nil
			}
		}
		if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Name) }
		s := read_token_tmp(cx, tok) or_return
		for name, i in info.names {
			if name == s {
				if base.size != 1 && base.size != 2 && base.size != 4 && base.size != 8 { return tape.Bad_Option{"type"} }
				write_size(uintptr(dst), u64(info.values[i]), base.size)
				return nil
			}
		}
		return doc_refuse(cx, fr, tok.lo, .Not_A_Member)
	}
	return tape.Bad_Option{"type"}
}

@(private = "file")
fill_integer_token :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, tok: tape.Token, dst: rawptr, info: ^runtime.Type_Info_Integer, size: int) -> tape.Error {
	if info.endianness != .Platform && info.endianness != (.Little if ODIN_ENDIAN == .Little else .Big) { return tape.Bad_Option{"type"} }
	if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Integer) }
	s := read_token_tmp(cx, tok) or_return
	n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
	if !ok || n.kind == .Float { return doc_refuse(cx, fr, tok.lo, .Expected_Integer) }
	if n.kind == .Wide {
		if !is_int_digits(s) { return doc_refuse(cx, fr, tok.lo, .Expected_Integer) }
		return doc_refuse(cx, fr, tok.lo, .Below_Minimum if len(s) > 0 && s[0] == '-' else .Above_Maximum)
	}
	if n.kind == .Uint {
		if !info.signed && size == 8 { (^u64)(dst)^ = n.bits; return nil }
		return doc_refuse(cx, fr, tok.lo, .Above_Maximum)
	}
	if size != 1 && size != 2 && size != 4 && size != 8 { return tape.Bad_Option{"type"} }
	iv := i64(n.bits)
	if info.signed {
		lo_lim := i64(min(i8)) if size == 1 else i64(min(i16)) if size == 2 else i64(min(i32)) if size == 4 else min(i64)
		hi_lim := i64(max(i8)) if size == 1 else i64(max(i16)) if size == 2 else i64(max(i32)) if size == 4 else max(i64)
		if iv < lo_lim { return doc_refuse(cx, fr, tok.lo, .Below_Minimum) }
		if iv > hi_lim { return doc_refuse(cx, fr, tok.lo, .Above_Maximum) }
	} else {
		if iv < 0 { return doc_refuse(cx, fr, tok.lo, .Below_Minimum) }
		hi_lim := u64(max(u8)) if size == 1 else u64(max(u16)) if size == 2 else u64(max(u32)) if size == 4 else max(u64)
		if u64(iv) > hi_lim { return doc_refuse(cx, fr, tok.lo, .Above_Maximum) }
	}
	write_size(uintptr(dst), n.bits, size)
	return nil
}

@(private = "file")
is_int_digits :: proc "contextless" (s: string) -> bool {
	t := s[1:] if len(s) > 0 && s[0] == '-' else s
	if len(t) == 0 { return false }
	for c in transmute([]u8)t { if c < '0' || c > '9' { return false } }
	return true
}

@(private = "file")
read_stable_or_buf_key :: proc(cx: ^Doc_Cx, ktok: ^tape.Token, src: []u8, held: bool) -> (s: string, in_buf: bool, err: runtime.Allocator_Error) {
	if !tape.text_decodes(ktok^) && !held { return string(src[ktok.lo:][:ktok.n]), false, nil }
	if tape.is_text_key(ktok^) { return tape.TEXT_KEY, false, nil }
	if !held && cx.cfg.table_key != nil {
		if fx := cx.cfg.table_key(src, ktok^); len(fx) > 0 { return fx, false, nil }
	}
	decoded := read_key_slow(cx, ktok) or_return
	return decoded, true, nil
}

@(private = "file", cold)
read_key_slow :: #force_no_inline proc(cx: ^Doc_Cx, tok: ^tape.Token) -> (res: string, err: runtime.Allocator_Error) {
	t := tok^
	if tape.is_text_key(t) { return tape.TEXT_KEY, nil }
	if .Held not_in cx.doc.flags && cx.cfg.table_key != nil {
		if fx := cx.cfg.table_key(cx.doc.src, t); len(fx) > 0 { return fx, nil }
	}
	ensure_buf(cx, max(tape.text_room(cx.doc, t), int(t.n), 64)) or_return
	s, ok := tape.node_text(cx.doc, t, cx.buf[:])
	return s if ok else "", nil
}

@(private = "file")
path_token_name :: proc "contextless" (cx: ^Doc_Cx, tok: tape.Token) -> string {
	if tape.is_text_key(tok) { return tape.TEXT_KEY }
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags && tok.n > 0 { return string(cx.doc.src[tok.lo:][:tok.n]) }
	if cx.cfg.table_key != nil {
		if fx := cx.cfg.table_key(cx.doc.src, tok); len(fx) > 0 { return fx }
	}
	return string(cx.doc.src[tok.lo:][:tok.n])
}

@(private = "file")
read_token_tmp :: proc(cx: ^Doc_Cx, tok: tape.Token) -> (res: string, err: runtime.Allocator_Error) {
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags { return string(cx.doc.src[tok.lo:][:tok.n]), nil }
	t := tok
	if t.role == .Key { return read_key_slow(cx, &t) }
	ensure_buf(cx, max(tape.text_room(cx.doc, t), int(t.n), 64)) or_return
	s, ok := tape.node_text(cx.doc, t, cx.buf[:])
	return s if ok else "", nil
}

@(private = "file")
clone_map_key :: proc(cx: ^Doc_Cx, key_str: string, owned_tmp: bool, alloc: runtime.Allocator) -> (s: string, cloned: bool, err: runtime.Allocator_Error) {
	if len(key_str) == 0 { return "", false, nil }
	if cx.read.borrow_strings && !owned_tmp && .Held not_in cx.doc.flags { return key_str, false, nil }
	out := runtime.mem_alloc_non_zeroed(len(key_str), 1, alloc) or_return
	intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(key_str), len(key_str))
	return string(out), true, nil
}

@(private = "file")
clone_token :: proc(cx: ^Doc_Cx, tok: tape.Token) -> (cloned: string, err: runtime.Allocator_Error) {
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags {
		span := cx.doc.src[tok.lo:][:tok.n]
		if cx.read.borrow_strings || len(span) == 0 { return string(span), nil }
		out := alloc_tracked(cx, len(span), 1, zeroed = false) or_return
		intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(span), len(span))
		return string(out), nil
	}
	room := max(tape.text_room(cx.doc, tok), int(tok.n))
	if room == 0 { return "", nil }
	ensure_buf(cx, room) or_return
	s, ok := tape.node_text(cx.doc, tok, cx.buf[:])
	if !ok || len(s) == 0 { return "", nil }
	if cx.read.borrow_strings && .Held not_in cx.doc.flags && s == string(cx.doc.src[tok.lo:][:tok.n]) {
		return string(cx.doc.src[tok.lo:][:tok.n]), nil
	}
	out := alloc_tracked(cx, len(s), 1, zeroed = false) or_return
	intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(s), len(s))
	return string(out), nil
}

@(private = "file")
can_be_list :: proc "contextless" (ti: ^runtime.Type_Info) -> bool {
	work: [32]^runtime.Type_Info = ---
	seen: [32]^runtime.Type_Info = ---
	work[0] = ti
	n, nseen := 1, 0
	for n > 0 {
		n -= 1
		base := runtime.type_info_base(work[n])
		#partial switch v in base.variant {
		case ^runtime.Type_Info_Dynamic_Array, ^runtime.Type_Info_Slice, ^runtime.Type_Info_Array, ^runtime.Type_Info_Enumerated_Array, ^runtime.Type_Info_Bit_Set:
			return true
		case ^runtime.Type_Info_Pointer:
			if v.elem == nil { continue }
			dup := false
			for s in seen[:nseen] {
				if s == base { dup = true; break }
			}
			if dup || nseen >= len(seen) { continue }
			seen[nseen] = base
			nseen += 1
			if n < len(work) { work[n] = v.elem; n += 1 }
		case ^runtime.Type_Info_Union:
			dup := false
			for s in seen[:nseen] {
				if s == base { dup = true; break }
			}
			if dup || nseen >= len(seen) { continue }
			seen[nseen] = base
			nseen += 1
			for arm in v.variants {
				if n < len(work) { work[n] = arm; n += 1 }
			}
		}
	}
	return false
}

@(private = "file")
gather_struct_fields :: proc(cx: ^Doc_Cx, sp: ^Struct_Plan, out: ^[dynamic]Field_Plan, info: ^runtime.Type_Info_Struct, base: uintptr) -> runtime.Allocator_Error {
	for i in 0 ..< int(info.field_count) {
		fname, ftag, fti, foff := info.names[i], info.tags[i], info.types[i], base + info.offsets[i]
		if inner, ok := typed.using_embedded_struct(info, i); ok {
			if parsed, pok := typed.tag_parse(ftag, cx.cfg.tag); pok && parsed.skip { continue }
			gather_struct_fields(cx, sp, out, inner, foff) or_return
			continue
		}
		if fname == "_" { continue }
		name, req, skip := struct_field_name(cx, sp, info, i, cx.cfg.tag) or_return
		if !skip {
			idx := len(out)
			append(out, Field_Plan{}) or_return
			cnt := idx
			add_field_plan(sp, out[:], &cnt, name, foff, fti, req)
		}
	}
	return nil
}

@(private = "file")
struct_field_name :: proc(cx: ^Doc_Cx, sp: ^Struct_Plan, info: ^runtime.Type_Info_Struct, idx: int, tag_key: string) -> (name: string, required: bool, skip: bool, err: runtime.Allocator_Error) {
	parsed, ok := typed.tag_parse(info.tags[idx], tag_key)
	if !ok { return info.names[idx], false, false, nil }
	if parsed.skip { return "", false, true, nil }
	if len(parsed.head) == 0 { return info.names[idx], parsed.required, false, nil }
	if !parsed.escaped { return parsed.head, parsed.required, false, nil }
	buf := make([]u8, len(parsed.head), cx.tmp) or_return
	n := 0
	for k := 0; k < len(parsed.head); k += 1 {
		if parsed.head[k] == '\\' && k + 1 < len(parsed.head) { k += 1 }
		buf[n] = parsed.head[k]
		n += 1
	}
	if sp.owned_names.allocator.procedure == nil { sp.owned_names.allocator = cx.tmp }
	if _, aerr := append(&sp.owned_names, string(buf)); aerr != nil {
		delete(buf, cx.tmp)
		return "", false, false, aerr
	}
	return string(buf[:n]), parsed.required, false, nil
}

@(private = "file")
trial_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	ta := (^Trial_Alloc)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		res, err := ta.backing.procedure(ta.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err != nil { return nil, err }
		if size > 0 {
			if _, perr := append(&ta.blocks, Trial_Block{raw_data(res), size, alignment}); perr != nil {
				_, _ = ta.backing.procedure(ta.backing.data, .Free, 0, 0, raw_data(res), size, loc)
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

@(private = "file")
rollback_blocks :: proc(ta: ^Trial_Alloc) {
	if ta == nil { return }
	#reverse for b in ta.blocks { runtime.mem_free_with_size(b.ptr, b.size, ta.backing) }
	clear(&ta.blocks)
}

@(private = "file")
free_trial :: proc(cx: ^Doc_Cx, tr: ^Union_Trial) {
	if tr.alloc != nil { delete(tr.alloc.blocks); free(tr.alloc, cx.tmp); tr.alloc = nil }
	if tr.work != nil { delete(tr.work, cx.tmp); tr.work = nil }
}

@(private = "file")
set_union_tag :: #force_inline proc "contextless" (dst: rawptr, info: ^runtime.Type_Info_Union, ti_size: int, tag_val: u64) {
	if info.tag_type != nil && info.tag_offset < uintptr(ti_size) {
		write_size(uintptr(dst) + info.tag_offset, tag_val, info.tag_type.size)
	}
}

@(private = "file")
doc_refuse :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, at: u64, detail: typed.Typed_Refusal, step: Maybe(tape.Step) = nil) -> tape.Error {
	if s, ok := step.?; ok { fr.path_idx = push_path_node(cx, fr.path_idx, s) }
	return tape.Fault{at = at, rules = &typed.RULES, kind = .Refused, detail = u8(detail)}
}
