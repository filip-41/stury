package markup

import "base:intrinsics"
import "base:runtime"
import "core:time"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Typed unmarshaler for document-backed markup formats (XML, HTML5), using an explicit stack
// and rolling back destination writes on error. Reuses prebuilt `typed.Unmarshal_Options.plan`
// when given, otherwise reads struct tags (`cfg.tag`, `"stury"`).

@(private = "file")
BEFORE_ROOM :: 128

Unmarshal_Config :: struct {
	tag:               string,
	rules:             ^tape.Rules,
	ignore_attr_marks: tape.Fact_Marks,
	table_key:         proc "contextless" (src: []u8, t: tape.Token) -> string,
}

// Validates options, sets up `Budget.memory` and `Options.scratch`, builds the temporary
// `tape.Document` in scratch via `build_fn`, and unmarshals it into `target` with full rollback on error.
unmarshal_doc :: proc(
	src: []u8, target: rawptr, T: typeid, format: ^tape.Format,
	read: typed.Unmarshal_Options, opts: tape.Options, cfg: Unmarshal_Config,
	spec: $S, $build_fn: proc(src: []u8, spec: S, opts: tape.Options, scratch: runtime.Allocator) -> (tape.Document, tape.Error),
	caller: runtime.Allocator,
) -> tape.Error {
	rb: hook.Read_Budget
	alloc, scratch_alloc, build_opts, err := unmarshal_doc_begin(&rb, T, format, target, read, opts, cfg, caller)
	if err != nil { return err }
	doc, berr := build_fn(src, spec, build_opts, scratch_alloc)
	if berr != nil { return unmarshal_doc_err(&rb, opts, berr) }
	defer tape.destroy(&doc)
	if len(doc.nodes) == 0 { return nil }
	err = unmarshal_document(&doc, target, T, read, opts, cfg, caller, alloc, scratch_alloc)
	return unmarshal_doc_err(&rb, opts, err) if err != nil else nil
}

@(private = "file")
unmarshal_doc_begin :: proc(
	rb: ^hook.Read_Budget, T: typeid, format: ^tape.Format, target: rawptr,
	read: typed.Unmarshal_Options, opts: tape.Options, cfg: Unmarshal_Config, caller: runtime.Allocator,
) -> (alloc, scratch: runtime.Allocator, build_opts: tape.Options, err: tape.Error) {
	if read.path != nil {
		clear(read.path)
		if read.path.allocator.procedure == nil { read.path.allocator = caller }
	}
	if e := tape.options_refused(format, opts); e != nil { return {}, {}, {}, e }
	if target == nil { return {}, {}, {}, tape.Bad_Option{"target"} }
	if opts.pieces != nil { return {}, {}, {}, tape.Bad_Option{"pieces"} }
	if read.plan != nil && (read.plan.type != T || read.plan.tag != cfg.tag) { return {}, {}, {}, tape.Bad_Option{"plan"} }
	alloc, scratch = hook.read_budget(rb, opts, caller)
	build_opts = opts
	build_opts.scratch = scratch
	if build_opts.dups == .Refuse { build_opts.dups = .Group }
	return alloc, scratch, build_opts, nil
}

@(private = "file")
unmarshal_doc_err :: #force_inline proc(rb: ^hook.Read_Budget, opts: tape.Options, err: tape.Error) -> tape.Error {
	return hook.memory_budget_error(&rb.main, err) if opts.budget.memory != 0 else err
}

// Unmarshals an already-built `doc` into `target` of type `T`.
@(private)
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
	if .Owns_Src in doc.flags { cx.read.borrow_strings = false }
	cx.buf.allocator, cx.group_pool.allocator, cx.path_nodes.allocator = tmp, tmp, tmp
	cx.trials.allocator, cx.root_alloc.blocks.allocator, cx.deferred_frees.allocator = tmp, tmp, tmp
	cx.plans.allocator, cx.occs.allocator, cx.buckets.allocator = tmp, tmp, tmp
	cx.held_pointees.allocator = tmp
	defer {
		if err != nil {
			#reverse for &tr in cx.trials { rollback_blocks(tr.alloc); free_trial(&cx, &tr) }
			rollback_blocks(&cx.root_alloc)
			#reverse for &hp in cx.held_pointees { intrinsics.mem_copy_non_overlapping(hp.ptr, raw_data(hp.bytes), len(hp.bytes)) }
			if len(before) > 0 { intrinsics.mem_copy_non_overlapping(target, raw_data(before), len(before)) }
		} else {
			for df in cx.deferred_frees {
				if df.map_info != nil {
					_ = typed.raw_map_free(df.raw_map, df.map_info)
				} else {
					runtime.mem_free_with_size(df.ptr, df.size, df.alloc)
				}
			}
		}
		for &hp in cx.held_pointees { delete(hp.bytes, tmp) }
		delete(cx.held_pointees)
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
						if _, aerr := append(cx.read.path, cx.path_nodes[cur].step); aerr != nil { break }
					}
					p := cx.read.path^[:]
					for i, j := 0, len(p) - 1; i < j; i, j = i + 1, j - 1 { p[i], p[j] = p[j], p[i] }
					owns_src := .Owns_Src in cx.doc.flags && len(cx.doc.src) > 0
					for &step in p {
						nm, is_name := step.(tape.Name)
						if !is_name || len(nm) == 0 { continue }
						ptr := raw_data(string(nm))
						if owns_src && in_range(ptr, raw_data(cx.doc.src), len(cx.doc.src)) {
							step = tape.Name("")
							continue
						}
						scrub: for &sp in cx.plans {
							for on in sp.owned_names {
								if in_range(ptr, raw_data(on), len(on)) { step = tape.Name(""); break scrub }
							}
						}
					}
				}
				return step_err
			}
		}
		for len(cx.trials) > 0 && len(stack) == cx.trials[len(cx.trials) - 1].stack_base {
			tr := pop(&cx.trials)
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
			intrinsics.mem_copy_non_overlapping(tr.dst, raw_data(tr.work), tr.ti_size)
			release_group_range(&cx, tr.in_group, tr.group_lo, tr.group_len)
			free_trial(&cx, &tr)
		}
	}
	return nil
}

@(private = "file")
in_range :: #force_inline proc "contextless" (p, base: rawptr, n: int) -> bool {
	return n > 0 && uintptr(p) - uintptr(base) < uintptr(n)
}

@(private = "file") Held_Pointee :: struct { ptr: rawptr, bytes: []u8 }
@(private) Path_Node :: struct { parent: int, step: tape.Step }
@(private) Trial_Block :: struct { ptr: rawptr, size, align: int }
@(private) Trial_Alloc :: struct { backing: runtime.Allocator, blocks: [dynamic]Trial_Block }
@(private) Member_Occ :: struct { bi: u32, val: tape.Node_Index }
@(private) Seen_Fields :: struct { lo: u64, hi: []bool }

@(private)
Deferred_Free :: struct {
	ptr:      rawptr,
	size:     int,
	alloc:    runtime.Allocator,
	raw_map:  runtime.Raw_Map,
	map_info: ^runtime.Map_Info,
}

@(private)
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

@(private)
Field_Bucket :: struct {
	field_idx: int,
	first:     tape.Node_Index,
	count, lo: u32,
	dup_lo:    u64,
	name:      string,
}

@(private)
Doc_Cx :: struct {
	doc:                ^tape.Document,
	read:               typed.Unmarshal_Options,
	opts:               tape.Options,
	cfg:                Unmarshal_Config,
	caller, alloc, tmp: runtime.Allocator,
	last_plan_idx:      int,
	fact_cursor:        int,
	bad_text:           bool,
	buf:                [dynamic]u8,
	group_pool:         [dynamic]tape.Node_Index,
	path_nodes:         [dynamic]Path_Node,
	trials:             [dynamic]Union_Trial,
	root_alloc:         Trial_Alloc,
	deferred_frees:     [dynamic]Deferred_Free,
	plans:              [dynamic]Struct_Plan,
	occs:               [dynamic]Member_Occ,
	buckets:            [dynamic]Field_Bucket,
	held_pointees:      [dynamic]Held_Pointee,
}

@(private)
Doc_Frame :: struct {
	val_node:            tape.Node_Index,
	group_lo, group_len: u32,
	dst:                 rawptr,
	ti:                  ^runtime.Type_Info,
	path_idx:            int,
	in_group:            bool,
}

@(private = "file")
step_doc :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if fr.ti.id == typed.Raw || fr.ti.id == time.Time {
		v, ok := group_take(cx, fr)
		return fill_scalar(cx, fr, v, fr.dst, fr.ti) if ok else nil
	}
	#partial switch info in runtime.type_info_base(fr.ti).variant {
	case ^runtime.Type_Info_Struct:           return fill_doc_struct(cx, fr, info, stack)
	case ^runtime.Type_Info_Dynamic_Array:    return fill_alloc_list(cx, fr, info.elem, info.elem_size, true, stack)
	case ^runtime.Type_Info_Slice:            return fill_alloc_list(cx, fr, info.elem, info.elem_size, false, stack)
	case ^runtime.Type_Info_Array:            return fill_fixed_array(cx, fr, info.elem, info.elem_size, info.count, stack)
	case ^runtime.Type_Info_Enumerated_Array:
		if info.is_sparse { return tape.Bad_Option{"type"} }
		return fill_fixed_array(cx, fr, info.elem, info.elem_size, info.count, stack)
	case ^runtime.Type_Info_Map:              return fill_doc_map(cx, fr, info, stack)
	case ^runtime.Type_Info_Pointer:          return fill_pointer(cx, fr, info, stack)
	case ^runtime.Type_Info_Union:            return fill_doc_union(cx, fr, info, stack)
	case ^runtime.Type_Info_Bit_Set:          return fill_doc_bit_set(cx, fr, info)
	}
	v, ok := group_take(cx, fr)
	return fill_scalar(cx, fr, v, fr.dst, fr.ti) if ok else nil
}

@(private = "file")
hold_pointee :: proc(cx: ^Doc_Cx, p: rawptr, size: int) -> runtime.Allocator_Error {
	if size == 0 { return nil }
	for hp in cx.held_pointees {
		if hp.ptr == p { return nil }
	}
	bytes := make([]u8, size, cx.tmp) or_return
	intrinsics.mem_copy_non_overlapping(raw_data(bytes), p, size)
	if _, aerr := append(&cx.held_pointees, Held_Pointee{ptr = p, bytes = bytes}); aerr != nil {
		delete(bytes, cx.tmp)
		return aerr
	}
	return nil
}

@(private)
ensure_pointer :: proc(cx: ^Doc_Cx, dst: rawptr, elem: ^runtime.Type_Info) -> (p: rawptr, err: runtime.Allocator_Error) {
	p = (^rawptr)(dst)^
	if p != nil {
		hold_pointee(cx, p, elem.size) or_return
		return p, nil
	}
	bytes := alloc_tracked(cx, elem.size, elem.align) or_return
	p = raw_data(bytes)
	(^rawptr)(dst)^ = p
	return p, nil
}

@(private = "file")
fill_pointer :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Pointer, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if info.elem == nil { return tape.Bad_Option{"type"} }
	v, ok := group_pick(cx, fr)
	if !ok { release_group(cx, fr); return nil }
	single := !fr.in_group || fr.group_len <= 1
	if cx.doc.nodes[v].kind == .Null && single && !has_attributes(cx, v) {
		release_group(cx, fr)
		(^rawptr)(fr.dst)^ = nil
		return nil
	}
	p := ensure_pointer(cx, fr.dst, info.elem) or_return
	append(stack, Doc_Frame{val_node = v, group_lo = fr.group_lo, group_len = fr.group_len, dst = p, ti = info.elem, path_idx = fr.path_idx, in_group = fr.in_group}) or_return
	return nil
}

@(private = "file")
fill_doc_union :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Union, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	v, ok := group_pick(cx, fr)
	if !ok { release_group(cx, fr); return nil }
	single := !fr.in_group || fr.group_len <= 1
	if cx.doc.nodes[v].kind == .Null && !info.no_nil && single && !has_attributes(cx, v) {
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

@(private = "file")
push_union_variant :: proc(tr: ^Union_Trial, vi: int, stack: ^[dynamic]Doc_Frame) -> runtime.Allocator_Error {
	intrinsics.mem_zero(raw_data(tr.work), tr.ti_size)
	set_union_tag(raw_data(tr.work), tr.ti, tr.ti_size, u64(vi) if tr.ti.no_nil else u64(vi + 1))
	append(stack, Doc_Frame{val_node = tr.val_node, group_lo = tr.group_lo, group_len = tr.group_len, dst = raw_data(tr.work), ti = tr.ti.variants[vi], path_idx = tr.path_idx, in_group = tr.in_group}) or_return
	return nil
}

@(private)
reserve_grow :: #force_inline proc(arr: ^$D/[dynamic]$E, add: int) -> runtime.Allocator_Error {
	need := len(arr) + add
	return nil if need <= cap(arr) else reserve(arr, max(cap(arr) * 2, need, 16))
}

@(private)
ensure_buf :: #force_inline proc(cx: ^Doc_Cx, room: int) -> runtime.Allocator_Error {
	if cap(cx.buf) < room { reserve(&cx.buf, max(cap(cx.buf) * 2, room, 64)) or_return }
	(^runtime.Raw_Dynamic_Array)(&cx.buf).len = cap(cx.buf)
	return nil
}

@(private)
release_group_range :: #force_inline proc "contextless" (cx: ^Doc_Cx, in_group: bool, group_lo, group_len: u32) {
	if !in_group || group_len <= 1 || u64(group_lo) + u64(group_len) != u64(len(cx.group_pool)) { return }
	if len(cx.trials) > 0 && int(group_lo) < cx.trials[len(cx.trials) - 1].pool_len { return }
	(^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = int(group_lo)
}

@(private)
release_group :: #force_inline proc "contextless" (cx: ^Doc_Cx, fr: ^Doc_Frame) {
	release_group_range(cx, fr.in_group, fr.group_lo, fr.group_len)
}

@(private)
group_take :: #force_inline proc "contextless" (cx: ^Doc_Cx, fr: ^Doc_Frame) -> (tape.Node_Index, bool) {
	v, ok := group_pick(cx, fr)
	release_group(cx, fr)
	return v, ok
}

@(private)
push_path_node :: proc(cx: ^Doc_Cx, parent: int, step: tape.Step) -> int {
	if cx.read.path == nil { return -1 }
	idx := len(cx.path_nodes)
	if _, err := append(&cx.path_nodes, Path_Node{parent, step}); err != nil { return -1 }
	return idx
}

@(private)
work_alloc :: #force_inline proc "contextless" (cx: ^Doc_Cx) -> runtime.Allocator {
	ta := cx.trials[len(cx.trials) - 1].alloc if len(cx.trials) > 0 else &cx.root_alloc
	return runtime.Allocator{trial_alloc_proc, ta}
}

@(private)
alloc_tracked :: #force_inline proc(cx: ^Doc_Cx, size, align: int, zeroed := true) -> ([]u8, runtime.Allocator_Error) {
	if size == 0 { return nil, nil }
	ta := cx.trials[len(cx.trials) - 1].alloc if len(cx.trials) > 0 else &cx.root_alloc
	res: []u8
	err: runtime.Allocator_Error
	if zeroed { res, err = runtime.mem_alloc(size, align, ta.backing) } else { res, err = runtime.mem_alloc_non_zeroed(size, align, ta.backing) }
	if err != nil { return nil, err }
	if _, perr := append(&ta.blocks, Trial_Block{raw_data(res), size, align}); perr != nil {
		_, _ = ta.backing.procedure(ta.backing.data, .Free, 0, align, raw_data(res), size)
		return nil, .Out_Of_Memory
	}
	return res, nil
}

@(private)
alloc_elem_bytes :: #force_inline proc(cx: ^Doc_Cx, count, elem_size, elem_align: int, zeroed := true) -> ([]u8, runtime.Allocator_Error) {
	if count == 0 { return nil, nil }
	if elem_size <= 0 || count > max(int) / elem_size { return nil, .Out_Of_Memory }
	return alloc_tracked(cx, count * elem_size, elem_align, zeroed)
}

@(private)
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

@(private, cold)
facts_of_seek :: #force_no_inline proc "contextless" (cx: ^Doc_Cx, v: tape.Node_Index) -> []tape.Fact #no_bounds_check {
	facts := cx.doc.facts
	lo := tape.facts_from(facts, v)
	hi := lo
	for hi < len(facts) && facts[hi].node == v { hi += 1 }
	cx.fact_cursor = hi
	return facts[lo:hi]
}

// Monotonic O(1) fact lookup in preorder; falls back to `facts_of_seek` on skips or union retries.
@(private)
facts_of_fast :: #force_inline proc "contextless" (cx: ^Doc_Cx, v: tape.Node_Index) -> []tape.Fact #no_bounds_check {
	facts := cx.doc.facts
	n := len(facts)
	c := cx.fact_cursor
	if c < n {
		cn := facts[c].node
		if cn == v {
			hi := c + 1
			for hi < n && facts[hi].node == v { hi += 1 }
			cx.fact_cursor = hi
			return facts[c:hi]
		}
		if cn > v && (c == 0 || facts[c - 1].node < v) { return nil }
	} else if n == 0 || facts[n - 1].node < v {
		return nil
	}
	return facts_of_seek(cx, v)
}

@(private = "file")
has_attributes :: #force_inline proc "contextless" (cx: ^Doc_Cx, v: tape.Node_Index) -> bool {
	if .Attribute not_in cx.doc.present { return false }
	for af in facts_of_fast(cx, v) { if af.kind == .Attribute { return true } }
	return false
}

@(private)
seen_type_add :: #force_inline proc "contextless" (seen: []^runtime.Type_Info, nseen: ^int, t: ^runtime.Type_Info) -> bool {
	for s in seen[:nseen^] {
		if s == t { return false }
	}
	if nseen^ >= len(seen) { return false }
	seen[nseen^] = t
	nseen^ += 1
	return true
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
				_, _ = ta.backing.procedure(ta.backing.data, .Free, 0, alignment, raw_data(res), size, loc)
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
				if old_memory == nil { _, _ = ta.backing.procedure(ta.backing.data, .Free, 0, alignment, raw_data(res), size, loc) }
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
	#reverse for b in ta.blocks { _, _ = ta.backing.procedure(ta.backing.data, .Free, 0, b.align, b.ptr, b.size) }
	clear(&ta.blocks)
}

@(private = "file")
free_trial :: proc(cx: ^Doc_Cx, tr: ^Union_Trial) {
	if tr.alloc != nil { delete(tr.alloc.blocks); free(tr.alloc, cx.tmp); tr.alloc = nil }
	if tr.work != nil { delete(tr.work, cx.tmp); tr.work = nil }
}

@(private)
set_union_tag :: #force_inline proc "contextless" (dst: rawptr, info: ^runtime.Type_Info_Union, ti_size: int, tag_val: u64) {
	if info.tag_type != nil && info.tag_offset < uintptr(ti_size) {
		typed.write_size(uintptr(dst) + info.tag_offset, tag_val, info.tag_type.size)
	}
}

@(private)
doc_refuse :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, at: u64, detail: typed.Typed_Refusal, step: Maybe(tape.Step) = nil) -> tape.Error {
	if s, ok := step.?; ok { fr.path_idx = push_path_node(cx, fr.path_idx, s) }
	return tape.Fault{at = at, rules = &typed.RULES, kind = .Refused, detail = u8(detail)}
}
