// Factored held-object circuit, member, and discriminator table compiler.
package check

import "base:runtime"
import "core:slice"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
merge_factor_count :: proc(b: ^Builder, list: ^[dynamic]Factor_Count, lo, hi, bit: u64) {
	for &c in list^ {
		if c.min_n == lo && c.max_n == hi {
			c.parts |= bit
			return
		}
	}
	push_checked(b, list, Factor_Count{min_n = lo, max_n = hi, parts = bit})
}

// A factor build takes the lists the last one left in `b.factor_lists`, as builds do not nest, and they stay on the
// caller's allocator until the compile ends, as each factor keeps copies of them.
@(private)
new_factor_build :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator) -> Factor_Build {
	fb := b.factor_lists
	if fb.b == nil {
		a := b.p.allocator
		fb.parts = make([dynamic]Part_Info, a)
		fb.ops = make([dynamic]Factor_Op, a)
		fb.patterns = make([dynamic]string, a)
		fb.pat_re = make([dynamic]^regex.Regex, a)
		fb.closings = make([dynamic]Factor_Closing, a)
		fb.presence = make([dynamic]Presence_Build, a)
		fb.contains = make([dynamic]Contains_Build, a)
	}
	clear(&fb.parts)
	clear(&fb.ops)
	clear(&fb.patterns)
	clear(&fb.pat_re)
	clear(&fb.closings)
	clear(&fb.presence)
	clear(&fb.contains)
	reset_member_lists(b)
	fb.b, fb.d, fb.arena, fb.tables, fb.root_attrs, fb.root_cm, fb.spine_unique, fb.ok = b, d, arena, b.tables, 0, 0, false, true
	return fb
}

@(private)
factor_lists_destroy :: proc(fb: ^Factor_Build) {
	delete(fb.parts)
	delete(fb.ops)
	delete(fb.patterns)
	delete(fb.pat_re)
	delete(fb.closings)
	delete(fb.presence)
	delete(fb.contains)
	fb^ = {}
}

@(private)
spine_count_leaf :: proc(b: ^Builder, arena: runtime.Allocator, r: rules.Rules, is_array: bool) -> i32 {
	cnt := rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1}
	if is_array {
		cnt.rules = {min_items = r.min_items, max_items = r.max_items}
	} else {
		cnt.rules = {min_members = r.min_members, max_members = r.max_members}
	}
	return checked_leaf(b, &cnt, arena)
}

@(private = "file")
ops_always_active :: proc "contextless" (ops: []Factor_Op, op_idx: i16) -> u64 #no_bounds_check {
	op := ops[op_idx]
	#partial switch op.kind {
	case .Part:
		return u64(1) << op.bit
	case .All:
		acc := u64(0)
		for i in 0 ..< op.count {
			acc |= ops_always_active(ops, op.first + i)
		}
		return acc
	}
	return 0
}

@(private)
compile_uneval_closing :: proc(
	fb: ^Factor_Build,
	u_node: rules.Node_Index,
	root_op: i16,
	site_prefix: []tape.Step,
	is_root: bool,
	$is_array: bool,
) -> (res_op: i16, is_false_root: bool, ok: bool) {
	b, d := fb.b, fb.d
	saved_scope := b.scope
	defer b.scope = saved_scope
	words := make([dynamic]string, b.member)
	u_end := resolve_end(b, d, fb.arena, u_node, &words)
	if u_end == rules.NONE {
		fb.ok = false
		return -1, false, false
	}
	u_kw := "unevaluatedItems" if is_array else "unevaluatedProperties"
	base := site_concat(b, fb.arena, site_prefix, tape.Name(u_kw))
	u_site := site_with_words(b, fb.arena, base, words[:])
	if b.err.kind != .None {
		fb.ok = false
		return -1, false, false
	}
	un := &d.nodes[u_end]
	if un.kinds == {} {
		if is_root { return root_op, true, true }
		c_bit := u8(len(fb.parts))
		p := empty_part(u_site)
		p.uneval_kw, p.max_members, p.eval_all = u_kw, max(u64), true
		c_op := add_part_op(fb, p)
		if c_op < 0 { return -1, false, false }
		fb_append(fb, &fb.closings, Factor_Closing{part = c_bit, is_false = true, root_op = root_op, record = -1, site = u_site})
		pair := [2]i16{root_op, c_op}
		return emit_group_op(fb, .All, pair[:], site_prefix), false, fb.ok
	}
	if judges_nothing(b, d, u_end) {
		if is_root { return root_op, false, true }
		p := empty_part(u_site)
		p.max_members, p.eval_all = max(u64), true
		c_op := add_part_op(fb, p)
		if c_op < 0 { return -1, false, false }
		pair := [2]i16{root_op, c_op}
		return emit_group_op(fb, .All, pair[:], site_prefix), false, fb.ok
	}
	is_plain_leaf := !holds(b, d, u_end) && un.object < 0 && un.array < 0 && un.attributes == 0 && un.rules.min_members == 0 && un.rules.max_members == nil && un.rules.min_items == 0 && un.rules.max_items == nil
	leaf_id := i32(0)
	rec_id := i32(-1)
	if is_plain_leaf {
		leaf_id = node_leaf(b, d, u_end, fb.arena)
		if b.err.kind != .None {
			fb.ok = false
			return -1, false, false
		}
		if leaf_id == 0 {
			if is_root { return root_op, false, true }
			p := empty_part(u_site)
			p.max_members, p.eval_all = max(u64), true
			c_op := add_part_op(fb, p)
			if c_op < 0 { return -1, false, false }
			pair := [2]i16{root_op, c_op}
			return emit_group_op(fb, .All, pair[:], site_prefix), false, fb.ok
		}
	} else {
		rec_id = arm_record(b, d, fb.arena, u_end, nil)
		if b.err.kind != .None {
			fb.ok = false
			return -1, false, false
		}
	}
	if is_root {
		fb_append(fb, &fb.closings, Factor_Closing{part = CLOSING_ROOT, is_false = false, root_op = 0, leaf = leaf_id, record = rec_id, site = u_site})
		return root_op, false, fb.ok
	}
	c_bit := u8(len(fb.parts))
	p := empty_part(u_site)
	p.uneval_kw, p.max_members, p.eval_all = u_kw, max(u64), true
	c_op := add_part_op(fb, p)
	if c_op < 0 { return -1, false, false }
	fb_append(fb, &fb.closings, Factor_Closing{part = c_bit, is_false = false, root_op = root_op, leaf = leaf_id, record = rec_id, site = u_site})
	pair := [2]i16{root_op, c_op}
	return emit_group_op(fb, .All, pair[:], site_prefix), false, fb.ok
}

@(private)
factor_init_common :: proc(fb: ^Factor_Build, root_op: i16, uneval_false: bool) -> ^Factor {
	b, arena := fb.b, fb.arena
	ops_slice := ops_flatten(fb, root_op)
	if len(ops_slice) == 0 { return nil }
	f, ferr := new(Factor, arena)
	if ferr != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	f.n = u8(len(fb.parts))
	f.ops = ops_slice
	f.uneval_false = uneval_false
	f.all_parts = ~u64(0) if f.n == 64 else (u64(1) << f.n) - 1
	f.monotone = ops_monotone(f.ops)
	f.part_meta, f.no_emit_mask = finalize_part_meta(b, arena, fb.parts[:])
	below_choices := parts_below_choices(f.ops, 0, false)
	f.no_emit_mask |= below_choices
	if len(fb.closings) > 0 {
		cl, clerr := make([]Factor_Closing, len(fb.closings), arena)
		if clerr != nil {
			refuse_plan(b, .No_Memory)
			return nil
		}
		copy(cl, fb.closings[:])
		for &c in cl {
			c.always_eval = ops_always_active(f.ops, c.root_op)
			c.can_emit = c.part == CLOSING_ROOT || (below_choices & (u64(1) << c.part)) == 0
			if c.part != CLOSING_ROOT { f.replay_parts |= u64(1) << c.part }
			if c.is_false {
				f.has_false_closings = true
			} else {
				f.has_schema_closings = true
			}
		}
		f.closings = cl
	}
	for pt, pi in fb.parts {
		if pt.add_uneval { f.replay_parts |= u64(1) << uint(pi) }
	}
	f.direct_errors = ops_conjunctive_only(f.ops) && !f.has_false_closings
	f.need_key_name = f.direct_errors || f.has_schema_closings
	f.has_replay_op = f.replay_parts != 0
	if !f.has_replay_op {
		for op in f.ops {
			if op.is_dep {
				f.has_replay_op = true
				break
			}
		}
	}
	return f
}

// Compiles held node `node` into an object `Factor`, or returns nil if ineligible.
@(private)
factor_of :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, node: rules.Node_Index) -> ^Factor {
	if b.err.kind != .None || node == rules.NONE { return nil }
	n := &d.nodes[node]
	if .Object not_in n.kinds || n.rules.unique { return nil }

	at := [2]i32{i32(node), b.scope}
	if at in b.overflowing { return nil }
	fb := new_factor_build(b, d, arena)
	defer b.factor_lists = fb

	root_op := gather_container(&fb, node, 0, nil, false)
	if !fb.ok || root_op < 0 || len(fb.parts) == 0 || len(fb.patterns) > MAX_FACTOR_PATTERNS {
		if !fb.ok && len(fb.parts) == MAX_FACTOR_PARTS { put_checked(b, &b.overflowing, at, true) }
		return nil
	}

	uneval_false := false
	if up, has := n.unevaluated_properties.?; has {
		ok_u: bool
		root_op, uneval_false, ok_u = compile_uneval_closing(&fb, up, root_op, nil, true, false)
		if !ok_u { return nil }
	}

	r_outer := n.rules
	has_spine := r_outer.min_members > 0 || r_outer.max_members != nil
	has_const_part := false
	for pt in fb.parts {
		if pt.is_const {
			has_const_part = true
			break
		}
	}
	if len(fb.parts) == 1 && ops_monotone(fb.ops[:]) && len(fb.patterns) == 0 && !uneval_false && len(fb.closings) == 0 && !has_const_part && !has_spine && fb.parts[0].keys_node == rules.NONE {
		return nil
	}

	f := factor_init_common(&fb, root_op, uneval_false)
	if f == nil { return nil }

	name_to_idx := make(map[string]i32, 16, b.tables)
	names := make([dynamic]string, b.tables)
	add_name :: proc(b: ^Builder, arena: runtime.Allocator, name_to_idx: ^map[string]i32, names: ^[dynamic]string, nm: string) -> i32 {
		if idx, exists := name_to_idx[nm]; exists { return idx }
		idx := i32(len(names))
		cloned := clone_str(b, arena, nm)
		if _, err := append(names, cloned); err != nil {
			refuse_plan(b, .No_Memory)
			return 0
		}
		_, slot, _, merr := map_entry(name_to_idx, cloned)
		if merr != nil {
			refuse_plan(b, .No_Memory)
			return 0
		}
		slot^ = idx
		return idx
	}
	for pt in fb.parts {
		if pt.is_presence {
			add_name(b, arena, &name_to_idx, &names, pt.presence_name)
			continue
		}
		if pt.is_const {
			for mv in pt.const_vals {
				add_name(b, arena, &name_to_idx, &names, mv.key)
			}
		}
		if pt.obj >= 0 {
			o := &d.objects[pt.obj]
			for m in o.members {
				add_name(b, arena, &name_to_idx, &names, m.name)
			}
			for dep in o.dependents {
				if len(dep.required) > 0 {
					add_name(b, arena, &name_to_idx, &names, dep.name)
					for w in dep.required {
						add_name(b, arena, &name_to_idx, &names, w)
					}
				}
			}
		}
	}

	if b.err.kind != .None { return nil }
	block_at, _ := block_of(b, len(names) + 1, {})
	if block_at < 0 { return nil }
	end_at := int(block_at) + len(names)
	if !put_checked(b, &b.ends, block_at, i32(end_at)) { return nil }
	never(b, end_at)
	f.block, f.members = block_at, i32(len(names))

	if len(fb.pat_re) > 0 {
		pats, perr := make([]^regex.Regex, len(fb.pat_re), arena)
		if perr != nil {
			refuse_plan(b, .No_Memory)
			return nil
		}
		copy(pats, fb.pat_re[:])
		f.patterns = pats
	}
	if has_spine {
		f.spine_leaf = spine_count_leaf(b, arena, r_outer, false)
	}
	if fb.root_attrs > 0 {
		f.attrs = compile_attr_block(b, d, arena, fb.root_attrs - 1)
		if b.err.kind != .None { return nil }
	}
	f.cm = fb.root_cm

	req_masks, req_err := make([]u64, len(names), b.tables)
	if req_err != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	counts_list := make([dynamic]Factor_Count, b.tables)
	dep_req_list := make([dynamic]Factor_Dep_Required, b.tables)
	keys_list := make([dynamic]Factor_Keys, b.tables)
	for pt, pi in fb.parts {
		bit := u64(1) << uint(pi)
		if pt.is_presence { continue }
		if pt.eval_all && !pt.no_eval { f.eval_all |= bit }
		if pt.min_members > 0 || pt.max_members < max(u64) {
			merge_factor_count(b, &counts_list, pt.min_members, pt.max_members, bit)
		}
		for mv in pt.const_vals {
			req_masks[name_to_idx[mv.key]] |= bit
		}
		if pt.keys_node != rules.NONE {
			sv := b.scope
			b.scope = pt.keys_scope
			if pt.keys_holds {
				ksite := [1]tape.Step{tape.Name("propertyNames")}
				krec := arm_record(b, d, arena, pt.keys_node, ksite[:])
				b.scope = sv
				if b.err.kind != .None { return nil }
				merged_k := false
				for &fk in keys_list {
					if fk.record == krec {
						fk.parts |= bit
						merged_k = true
						break
					}
				}
				if !merged_k {
					fb_append(&fb, &keys_list, Factor_Keys{record = krec, parts = bit})
				}
			} else {
				kl := node_leaf(b, d, pt.keys_node, arena)
				b.scope = sv
				if b.err.kind != .None { return nil }
				if kl > 0 {
					merged_k := false
					for &fk in keys_list {
						if fk.leaf == kl && fk.record < 0 {
							fk.parts |= bit
							merged_k = true
							break
						}
					}
					if !merged_k {
						fb_append(&fb, &keys_list, Factor_Keys{leaf = kl, record = -1, parts = bit})
					}
				}
			}
		}
		if pt.obj >= 0 {
			o := &d.objects[pt.obj]
			for m in o.members {
				if m.required { req_masks[name_to_idx[m.name]] |= bit }
			}
			kw := "dependencies" if o.dependencies else "dependentRequired"
			for dep in o.dependents {
				if len(dep.required) > 0 {
					wants, werr := make([]i32, len(dep.required), arena)
					if werr != nil {
						refuse_plan(b, .No_Memory)
						return nil
					}
					for wnm, j in dep.required {
						wants[j] = name_to_idx[wnm]
					}
					fb_append(&fb, &dep_req_list, Factor_Dep_Required{trigger = name_to_idx[dep.name], wants = wants, parts = bit, keyword = kw})
				}
			}
		}
	}
	req_list := make([dynamic]Factor_Required, b.tables)
	for mask, idx in req_masks {
		if mask != 0 {
			fb_append(&fb, &req_list, Factor_Required{member = i32(idx), parts = mask})
		}
	}
	for &fk in keys_list {
		if fk.record >= 0 {
			ms, merr := make([]Member_Site, 1, arena)
			if merr != nil {
				refuse_plan(b, .No_Memory)
				return nil
			}
			ms[0] = {parts = fk.parts}
			fk.sites = ms
		}
	}
	f.required = clone_slice(b, req_list[:], arena)
	f.dep_required = clone_slice(b, dep_req_list[:], arena)
	f.keys = clone_slice(b, keys_list[:], arena)
	f.counts = clone_slice(b, counts_list[:], arena)

	if len(fb.presence) > 0 {
		pres, prerr := make([]Factor_Presence, len(fb.presence), arena)
		if prerr != nil {
			refuse_plan(b, .No_Memory)
			return nil
		}
		for pr, i in fb.presence {
			pres[i] = {member = name_to_idx[pr.name], part = pr.part}
		}
		f.presence = pres
	}

	re_scratch, re_err := regex.scratch_make(b.tables)
	if re_err.kind != .None { return nil }
	defer regex.scratch_destroy(&re_scratch)

	for nm, idx in names {
		pat_mask := u8(0)
		for re, pi in f.patterns {
			found, serr := regex.search(re, nm, 0, nil, &re_scratch)
			if serr.kind != .None { return nil }
			if found { pat_mask |= u8(1) << uint(pi) }
		}
		fm, ok := build_factor_member(&fb, nm, pat_mask, false)
		if !ok { return nil }
		rec_idx := int(block_at) + idx
		b.records[rec_idx] = Record{word = NO_KEY, meta = u32(rec_idx), kind = .Checked}
		b.meta[rec_idx] = Meta{name = nm, block = -1}
		b.uses[rec_idx] = Use{member = fm}
	}
	if len(f.patterns) == 0 {
		fm, ok := build_factor_member(&fb, "", 0, true)
		if !ok { return nil }
		f.class0 = fm
	} else {
		n_cls := 1 << uint(len(f.patterns))
		cls_slice, cerr := make([]^Factor_Member, n_cls, arena)
		if cerr != nil {
			refuse_plan(b, .No_Memory)
			return nil
		}
		for c in 0 ..< n_cls {
			fm, ok := build_factor_member(&fb, "", u8(c), true)
			if !ok { return nil }
			cls_slice[c] = fm
		}
		f.class0 = cls_slice[0]
		f.classes = cls_slice
	}
	return f
}

@(private)
site_concat :: proc(b: ^Builder, scratch: runtime.Allocator, base: []tape.Step, extra: ..tape.Step) -> []tape.Step {
	if len(base) == 0 && len(extra) == 0 { return nil }
	out, err := make([]tape.Step, len(base) + len(extra), scratch)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	copy(out, base)
	copy(out[len(base):], extra)
	return out
}

@(private)
site_with_words :: proc(b: ^Builder, arena: runtime.Allocator, base: []tape.Step, words: []string) -> []tape.Step {
	if len(words) == 0 { return base if len(base) > 0 else nil }
	out, err := make([]tape.Step, len(base) + len(words), arena)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	copy(out, base)
	for w, i in words {
		out[len(base) + i] = tape.Name(w)
	}
	return out
}

@(private)
finalize_part_meta :: proc(b: ^Builder, arena: runtime.Allocator, parts: []Part_Info) -> (meta: []Part_Meta, no_emit: u64) {
	m, err := make([]Part_Meta, len(parts), arena)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return nil, 0
	}
	for pt, i in parts {
		ne := pt.is_const || pt.is_presence || pt.fail_leaf > 0 || pt.uneval_kw != ""
		m[i] = {site = pt.site, fail_leaf = pt.fail_leaf, const_kind = pt.const_kind, uneval_kw = pt.uneval_kw, no_emit = ne}
		if ne { no_emit |= u64(1) << uint(i) }
	}
	return m, no_emit
}

// Unified recursive circuit gatherer for both object (`is_array = false`) and array (`is_array = true`) factoring.
@(private)
gather_container :: proc(fb: ^Factor_Build, node: rules.Node_Index, depth: int, site_prefix: []tape.Step, $is_array: bool) -> i16 {
	if !fb.ok || depth > MAX_GATHER_DEPTH {
		fb.ok = false
		return -1
	}
	if node == rules.NONE { return add_trivial_part(fb, site_prefix) }
	b, d := fb.b, fb.d
	saved_scope := b.scope
	defer b.scope = saved_scope
	words := make([dynamic]string, b.member)
	end_node := resolve_end(b, d, fb.arena, node, &words)
	site := site_with_words(b, fb.arena, site_prefix, words[:])
	if end_node == rules.NONE { return add_trivial_part(fb, site) }
	n := &d.nodes[end_node]
	want_kind := rules.Kind.Array if is_array else rules.Kind.Object
	if want_kind not_in n.kinds { return add_fail_part(fb, end_node, site) }
	if n.attributes > 0 {
		if is_array || depth > 0 || (fb.root_attrs != 0 && fb.root_attrs != n.attributes) {
			fb.ok = false
			return -1
		}
		fb.root_attrs = n.attributes
	}
	when !is_array {
		if len(b.obj_cms) > 0 && n.object >= 0 {
			if !factor_check_obj_cm(fb, n.object, depth) { return -1 }
		}
	}
	when is_array {
		if n.array >= 0 && len(d.arrays[n.array].keys) > 0 {
			fb.ok = false
			return -1
		}
	} else {
		if n.rules.unique {
			fb.ok = false
			return -1
		}
	}
	uneval_node := n.unevaluated_items if is_array else n.unevaluated_properties
	has_part_uneval := uneval_node != nil && depth > 0

	children := make([dynamic]i16, b.member)
	if n.const_of != nil {
		cand_op := gather_const_container(fb, n, site, is_array)
		if !fb.ok { return -1 }
		fb_append(fb, &children, cand_op)
	}
	if n.has_enum {
		enum_op := gather_enum_container(fb, n, site, is_array)
		if !fb.ok { return -1 }
		fb_append(fb, &children, enum_op)
	}

	r_merged := n.rules

	when is_array {
		if depth == 0 && r_merged.unique { fb.spine_unique = true }
		has_own := (n.array >= 0 && (len(d.arrays[n.array].prefix) > 0 || d.arrays[n.array].items != rules.NONE)) || (depth > 0 && (r_merged.min_items > 0 || r_merged.max_items != nil || r_merged.unique))
		if has_own {
			p := empty_part(site)
			p.arr, p.scope = n.array, b.scope
			p.min_members = r_merged.min_items if depth > 0 else 0
			p.max_members = (r_merged.max_items.? or_else max(u64)) if depth > 0 else max(u64)
			p.unique_items = depth > 0 && r_merged.unique
			p.add_uneval = n.array >= 0 && b.unevaluated[{1, n.array}]
			op_idx := add_part_op(fb, p)
			if op_idx < 0 { return -1 }
			fb_append(fb, &children, op_idx)
		}
		if n.array >= 0 {
			a := &d.arrays[n.array]
			if c, has_c := a.contains.?; has_c {
				csite := [1]tape.Step{tape.Name("contains")}
				p := empty_part(site)
				p.max_members, p.is_contains = max(u64), true
				c_bit := u8(len(fb.parts))
				op_idx := add_part_op(fb, p)
				if op_idx < 0 { return -1 }
				fb_append(fb, &fb.contains, Contains_Build{record = arm_record(b, d, fb.arena, c, csite[:]), min_c = a.min_contains.? or_else 1, max_c = a.max_contains.? or_else max(u64), evals = a.evaluates_contains, part = c_bit})
				fb_append(fb, &children, op_idx)
			}
		}
	} else {
		has_own := depth > 0 && (r_merged.min_members > 0 || r_merged.max_members != nil)
		keys_node := rules.Node_Index(rules.NONE)
		keys_scope := b.scope
		keys_holds := false
		if n.object >= 0 {
			o := &d.objects[n.object]
			if o.keys != rules.NONE {
				sv_ks := b.scope
				k_end := resolve_end(b, d, fb.arena, o.keys)
				k_scope := b.scope
				k_j_nothing := k_end != rules.NONE && judges_nothing(b, d, k_end)
				k_holds := k_end != rules.NONE && !k_j_nothing && holds(b, d, k_end)
				b.scope = sv_ks
				if k_end == rules.NONE {
					fb.ok = false
					return -1
				}
				if !k_j_nothing {
					if k_holds {
						keys_node, keys_scope, keys_holds, has_own = o.keys, sv_ks, true, true
					} else {
						keys_node, keys_scope, has_own = k_end, k_scope, true
					}
				}
			}
			for dep in o.dependents {
				if len(dep.required) > 0 {
					has_own = true
					break
				}
			}
			if len(o.members) > 0 || len(o.patterns) > 0 || o.additional != rules.NONE { has_own = true }
			for p in o.patterns {
				if !slice.contains(fb.patterns[:], p.expression) {
					if len(fb.patterns) >= MAX_FACTOR_PATTERNS {
						fb.ok = false
						return -1
					}
					re, rerr := rules.program_of(&b.programs, p.expression, fb.arena, fb.tables, automaton = false)
					if rerr.kind != .None {
						fb.ok = false
						return -1
					}
					fb_append(fb, &fb.patterns, p.expression)
					fb_append(fb, &fb.pat_re, re)
				}
			}
		}
		if has_own {
			pi := empty_part(site)
			pi.obj, pi.scope = n.object, b.scope
			pi.min_members = r_merged.min_members if depth > 0 else 0
			pi.max_members = (r_merged.max_members.? or_else max(u64)) if depth > 0 else max(u64)
			pi.keys_node, pi.keys_scope, pi.keys_holds = keys_node, keys_scope, keys_holds
			if n.object >= 0 {
				o := &d.objects[n.object]
				pi.add_uneval = b.unevaluated[{0, n.object}]
				if o.additional != rules.NONE {
					pi.eval_all = true
					add_end := resolve_end_ro(b, d, fb.arena, o.additional)
					if add_end != rules.NONE && d.nodes[add_end].kinds == {} {
						pi.add_false = true
					} else {
						pi.add_node = o.additional
					}
				}
			}
			op_idx := add_part_op(fb, pi)
			if op_idx < 0 { return -1 }
			fb_append(fb, &children, op_idx)
		}
		if n.object >= 0 {
			o := &d.objects[n.object]
			kw := "dependencies" if o.dependencies else "dependentSchemas"
			for dep in o.dependents {
				dn, has := dep.node.?
				if !has { continue }
				p_bit := u8(len(fb.parts))
				p := empty_part(site)
				p.is_presence, p.presence_name = true, dep.name
				cond_op := add_part_op(fb, p)
				if cond_op < 0 { return -1 }
				fb_append(fb, &fb.presence, Presence_Build{name = dep.name, part = p_bit})
				then_op := gather_container(fb, dn, depth + 1, site_concat(b, fb.arena, site, tape.Name(kw), tape.Name(clone_str(b, fb.arena, dep.name))), false)
				if !fb.ok { return -1 }
				if_op := i16(len(fb.ops))
				fb_append(fb, &fb.ops, Factor_Op{kind = .If, is_dep = true, first = cond_op, count = then_op, else_op = -1})
				fb_append(fb, &children, if_op)
			}
		}
	}

	if r, has := n.ref.?; has {
		sv := b.scope
		enter_scope(b, d, fb.arena, r)
		sub := gather_container(fb, r, depth + 1, site_concat(b, fb.arena, site, tape.Name(rules.ref_keyword(n))), is_array)
		b.scope = sv
		if !fb.ok { return -1 }
		fb_append(fb, &children, sub)
	}
	if dr, has := n.dynamic_ref.?; has {
		target := dynamic_target(b, d, n, dr)
		sv := b.scope
		enter_scope(b, d, fb.arena, target)
		sub := gather_container(fb, target, depth + 1, site_concat(b, fb.arena, site, tape.Name(rules.dynamic_keyword(n))), is_array)
		b.scope = sv
		if !fb.ok { return -1 }
		fb_append(fb, &children, sub)
	}
	for a, idx in n.all_of {
		sub := gather_container(fb, a, depth + 1, site_concat(b, fb.arena, site, tape.Name("allOf"), tape.Index(idx)), is_array)
		if !fb.ok { return -1 }
		fb_append(fb, &children, sub)
	}
	for grp in ([2]struct { kind: Factor_Op_Kind, kw: string, list: []rules.Node_Index }{{.Any, "anyOf", n.any_of}, {.One, "oneOf", n.one_of}}) {
		if len(grp.list) == 0 { continue }
		arms := make([dynamic]i16, b.member)
		for a, idx in grp.list {
			sub := gather_container(fb, a, depth + 1, site_concat(b, fb.arena, site, tape.Name(grp.kw), tape.Index(idx)), is_array)
			if !fb.ok { return -1 }
			fb_append(fb, &arms, sub)
		}
		fb_append(fb, &children, emit_group_op(fb, grp.kind, arms[:], site))
	}
	if nt, has := n.not.?; has {
		sub := gather_container(fb, nt, depth + 1, site_concat(b, fb.arena, site, tape.Name("not")), is_array)
		if !fb.ok { return -1 }
		op_idx := i16(len(fb.ops))
		fb_append(fb, &fb.ops, Factor_Op{kind = .Not, first = sub, site = site})
		fb_append(fb, &children, op_idx)
	}
	if test, has := n.cond.test.?; has {
		test_op := gather_container(fb, test, depth + 1, site_concat(b, fb.arena, site, tape.Name("if")), is_array)
		then_op := gather_container(fb, n.cond.then.?, depth + 1, site_concat(b, fb.arena, site, tape.Name("then")), is_array) if n.cond.then != nil else -1
		else_op := gather_container(fb, n.cond.other.?, depth + 1, site_concat(b, fb.arena, site, tape.Name("else")), is_array) if n.cond.other != nil else -1
		if !fb.ok { return -1 }
		op_idx := i16(len(fb.ops))
		fb_append(fb, &fb.ops, Factor_Op{kind = .If, first = test_op, count = then_op, else_op = else_op, site = site})
		fb_append(fb, &children, op_idx)
	}

	if len(children) == 0 { return add_trivial_part(fb, site) }
	res := children[0] if len(children) == 1 else emit_group_op(fb, .All, children[:], site)

	if has_part_uneval {
		ok_u: bool
		res, _, ok_u = compile_uneval_closing(fb, uneval_node.?, res, site, false, is_array)
		if !ok_u { return -1 }
	}
	return res
}

@(private = "file", cold)
factor_check_obj_cm :: #force_no_inline proc(fb: ^Factor_Build, obj: i32, depth: int) -> bool {
	if cm_ref, has_cm := fb.b.obj_cms[obj]; has_cm {
		if depth > 0 || (fb.root_cm != 0 && fb.root_cm != cm_ref) {
			fb.ok = false
			return false
		}
		fb.root_cm = cm_ref
	}
	return true
}

// A failed allocation refuses the plan with `No_Memory`, so every later use of the list sees `fb.ok` clear.
@(private)
fb_append :: proc(fb: ^Factor_Build, list: ^[dynamic]$T, v: T) {
	if !push_checked(fb.b, list, v) { fb.ok = false }
}

@(private = "file")
empty_part :: #force_inline proc "contextless" (site: []tape.Step) -> Part_Info {
	return {obj = -1, arr = -1, site = site, add_node = rules.NONE, keys_node = rules.NONE}
}

@(private = "file")
add_part_op :: proc(fb: ^Factor_Build, part: Part_Info, is_enum := false) -> i16 {
	if len(fb.parts) >= MAX_FACTOR_PARTS {
		fb.ok = false
		return -1
	}
	bit := u8(len(fb.parts))
	fb_append(fb, &fb.parts, part)
	op_idx := i16(len(fb.ops))
	fb_append(fb, &fb.ops, Factor_Op{kind = .Part, bit = bit, is_enum = is_enum})
	return op_idx if fb.ok else -1
}

@(private = "file")
const_len :: proc "contextless" (v: rules.Value) -> int {
	#partial switch x in v {
	case []rules.Value:        return len(x)
	case []rules.Member_Value: return len(x)
	}
	return 0
}

@(private)
gather_const_container :: proc(fb: ^Factor_Build, n: ^rules.Node, site: []tape.Step, $is_array: bool) -> i16 {
	b := fb.b
	c := n.const_of.?
	want: rules.Value_Kind = .Array if is_array else .Object
	if rules.value_kind(c) != want { return add_const_fail_part(fb, .Const, site) }
	if const_len(c) > MAX_FACTOR_CONST_LEN { fb.ok = false; return -1 }
	cloned := clone_value(b, c, fb.tables, fb.tables)
	if b.err.kind != .None {
		fb.ok = false
		return -1
	}
	part := empty_part(site)
	part.scope, part.const_kind, part.no_eval, part.is_const = b.scope, .Const, true, true
	when is_array {
		av, ok := cloned.([]rules.Value)
		if !ok { fb.ok = false; return -1 }
		part.min_members, part.max_members, part.const_arr = u64(len(av)), u64(len(av)), av
	} else {
		mv, ok := cloned.([]rules.Member_Value)
		if !ok { fb.ok = false; return -1 }
		part.min_members, part.max_members, part.const_vals = u64(len(mv)), u64(len(mv)), mv
	}
	return add_part_op(fb, part)
}

@(private)
gather_enum_container :: proc(fb: ^Factor_Build, n: ^rules.Node, site: []tape.Step, $is_array: bool) -> i16 {
	b := fb.b
	want: rules.Value_Kind = .Array if is_array else .Object
	Elem :: []rules.Value when is_array else []rules.Member_Value
	cands := make([dynamic]Elem, fb.tables)
	for ev in n.enum_of {
		if rules.value_kind(ev) != want { continue }
		if len(cands) >= MAX_ENUM_CANDIDATES || const_len(ev) > MAX_FACTOR_CONST_LEN { fb.ok = false; return -1 }
		cloned := clone_value(b, ev, fb.tables, fb.tables)
		if b.err.kind != .None { fb.ok = false; return -1 }
		if v, ok := cloned.(Elem); ok { fb_append(fb, &cands, v) }
	}
	if len(cands) == 0 { return add_const_fail_part(fb, .Enum, site) }
	mask := u64(0)
	for v in cands {
		if len(fb.parts) >= MAX_FACTOR_PARTS { fb.ok = false; return -1 }
		bit := u8(len(fb.parts))
		part := empty_part(site)
		part.scope, part.const_kind, part.min_members, part.max_members, part.no_eval, part.is_const = b.scope, .Enum, u64(len(v)), u64(len(v)), true, true
		when is_array { part.const_arr = v } else { part.const_vals = v }
		fb_append(fb, &fb.parts, part)
		mask |= u64(1) << bit
	}
	op_idx := i16(len(fb.ops))
	fb_append(fb, &fb.ops, Factor_Op{kind = .Any_Mask, mask = mask, is_enum = true, site = site})
	return op_idx
}

@(private)
add_const_fail_part :: proc(fb: ^Factor_Build, ck: Part_Const_Kind, site: []tape.Step) -> i16 {
	p := empty_part(site)
	p.const_kind, p.no_eval, p.min_members = ck, true, max(u64)
	return add_part_op(fb, p, is_enum = (ck == .Enum))
}

@(private)
add_trivial_part :: proc(fb: ^Factor_Build, site: []tape.Step) -> i16 {
	p := empty_part(site)
	p.max_members = max(u64)
	return add_part_op(fb, p)
}

@(private)
add_fail_part :: proc(fb: ^Factor_Build, end_node: rules.Node_Index, site: []tape.Step) -> i16 {
	fl := i32(0)
	if end_node != rules.NONE {
		fl = node_leaf(fb.b, fb.d, end_node, fb.arena, strip = true)
		if fb.b.err.kind != .None { fb.ok = false; return -1 }
	}
	p := empty_part(site)
	p.fail_leaf, p.min_members = fl, max(u64)
	return add_part_op(fb, p)
}

@(private)
emit_group_op :: proc(fb: ^Factor_Build, kind: Factor_Op_Kind, children: []i16, site: []tape.Step) -> i16 {
	if !fb.ok { return -1 }
	if kind == .Any || kind == .One {
		all_parts := true
		mask := u64(0)
		for ch in children {
			op := fb.ops[ch]
			bit := u64(1) << op.bit
			if op.kind != .Part || op.is_enum || (mask & bit) != 0 {
				all_parts = false
				break
			}
			mask |= bit
		}
		if all_parts {
			op_idx := i16(len(fb.ops))
			fb_append(fb, &fb.ops, Factor_Op{kind = .Any_Mask if kind == .Any else .One_Mask, mask = mask, site = site})
			return op_idx if fb.ok else -1
		}
	}
	start := i16(len(fb.ops))
	for ch in children {
		fb_append(fb, &fb.ops, fb.ops[ch])
	}
	op_idx := i16(len(fb.ops))
	fb_append(fb, &fb.ops, Factor_Op{kind = kind, first = start, count = i16(len(children)), site = site})
	return op_idx if fb.ok else -1
}

@(private)
ops_flatten :: proc(fb: ^Factor_Build, root_op: i16) -> []Factor_Op {
	if root_op < 0 || int(root_op) >= len(fb.ops) { return nil }
	out, err := make([]Factor_Op, len(fb.ops) + 1, fb.arena)
	if err != nil {
		refuse_plan(fb.b, .No_Memory)
		return nil
	}
	shift_op :: proc(op: Factor_Op) -> Factor_Op {
		res := op
		#partial switch res.kind {
		case .All, .Any, .One, .Not:
			res.first += 1
		case .If:
			res.first += 1
			if res.count >= 0 { res.count += 1 }
			if res.else_op >= 0 { res.else_op += 1 }
		}
		return res
	}
	out[0] = shift_op(fb.ops[root_op])
	for op, i in fb.ops {
		out[i + 1] = shift_op(op)
	}
	for &cl in fb.closings {
		if cl.part != CLOSING_ROOT { cl.root_op += 1 }
	}
	return out
}

@(private)
ops_monotone :: proc "contextless" (ops: []Factor_Op) -> bool {
	for op in ops {
		if op.kind == .Not || op.kind == .If { return false }
	}
	return true
}

@(private)
ops_conjunctive_only :: proc "contextless" (ops: []Factor_Op) -> bool {
	for op in ops {
		if op.kind != .Part && op.kind != .All { return false }
	}
	return true
}

@(private = "file")
Disc_Entry :: struct {
	key:  string,
	part: u8,
}

@(private)
Factored_Constraint :: struct {
	node:     rules.Node_Index,
	part:     u8,
	scope:    i32,
	k_step:   tape.Step,
	k_arg:    string,
	elem_idx: int,
}

@(private = "file")
build_factor_member :: proc(fb: ^Factor_Build, name: string, pat_mask: u8, unnamed: bool) -> (^Factor_Member, bool) {
	d := fb.d
	fm, err := new(Factor_Member, fb.arena)
	if err != nil {
		refuse_plan(fb.b, .No_Memory)
		return nil, false
	}
	reset_member_lists(fb.b)
	cons := make([dynamic]Factored_Constraint, fb.b.member)
	refuse_sites := make([dynamic]Member_Site, fb.b.member)

	for pt, pi in fb.parts {
		bit := u64(1) << uint(pi)
		if pt.is_presence || pt.is_contains { continue }
		if !unnamed && pt.is_const {
			for mv in pt.const_vals {
				if mv.key == name {
					c_node := const_member_node(fb.b, d, fb.arena, fb.tables, mv.value)
					if c_node == rules.NONE { return nil, false }
					fb_append(fb, &cons, Factored_Constraint{node = c_node, part = u8(pi), scope = pt.scope, k_step = tape.Name("properties"), k_arg = name, elem_idx = -1})
				}
			}
			continue
		}
		if pt.obj < 0 { continue }
		o := &d.objects[pt.obj]
		matched := false
		if !unnamed {
			for m in o.members {
				if m.name == name && !m.only_required {
					matched = true
					if !pt.no_eval { fm.evals |= bit }
					fb_append(fb, &cons, Factored_Constraint{node = m.node, part = u8(pi), scope = pt.scope, k_step = tape.Name("properties"), k_arg = name, elem_idx = -1})
				}
			}
		}
		for p in o.patterns {
			pidx := -1
			for expr, k in fb.patterns {
				if expr == p.expression {
					pidx = k
					break
				}
			}
			if pidx >= 0 && (pat_mask & (u8(1) << uint(pidx))) != 0 {
				matched = true
				if !pt.no_eval { fm.evals |= bit }
				fb_append(fb, &cons, Factored_Constraint{node = p.node, part = u8(pi), scope = pt.scope, k_step = tape.Name("patternProperties"), k_arg = p.expression, elem_idx = -1})
			}
		}
		if !matched {
			add_kw := "unevaluatedProperties" if pt.add_uneval else "additionalProperties"
			if pt.add_false {
				fm.refuse |= bit
				add_site := UNEVALUATED_PROPERTIES[:] if pt.add_uneval else ADDITIONAL[:]
				fb_append(fb, &refuse_sites, Member_Site{parts = bit, site = add_site})
			} else if pt.add_node != rules.NONE {
				if !pt.no_eval { fm.evals |= bit }
				fb_append(fb, &cons, Factored_Constraint{node = pt.add_node, part = u8(pi), scope = pt.scope, k_step = tape.Name(add_kw), elem_idx = -1})
			}
		}
	}
	return compile_member_constraints(fb, fm, cons[:], refuse_sites[:])
}

@(private = "file")
constraint_site :: proc(b: ^Builder, arena: runtime.Allocator, c: Factored_Constraint, words: []string) -> []tape.Step {
	has_arg := len(c.k_arg) > 0 || c.elem_idx >= 0
	out, err := make([]tape.Step, 1 + len(words) + (1 if has_arg else 0), arena)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	out[0] = c.k_step
	at := 1
	if len(c.k_arg) > 0 {
		out[at] = tape.Name(clone_str(b, arena, c.k_arg))
		at += 1
	} else if c.elem_idx >= 0 {
		out[at] = tape.Index(c.elem_idx)
		at += 1
	}
	for w, i in words {
		out[at + i] = tape.Name(w)
	}
	return out
}

@(private = "file")
append_member_site :: proc(b: ^Builder, list: ^[dynamic]Member_Site, bit: u64, site: []tape.Step) {
	for &ms in list^ {
		if tape.steps_equal(ms.site, site) {
			ms.parts |= bit
			return
		}
	}
	push_checked(b, list, Member_Site{parts = bit, site = site})
}

@(private)
compile_member_constraints :: proc(fb: ^Factor_Build, fm: ^Factor_Member, cons: []Factored_Constraint, pre_refuse_sites: []Member_Site = nil) -> (^Factor_Member, bool) {
	b, d, arena, tables := fb.b, fb.d, fb.arena, fb.tables
	if len(cons) == 0 && len(pre_refuse_sites) == 0 { return fm, true }
	ref_sites := make([dynamic]Member_Site, b.member)
	for rs in pre_refuse_sites {
		append_member_site(b, &ref_sites, rs.parts, rs.site)
	}
	disc_entries := make([dynamic]Disc_Entry, b.member)
	disc_parts := u64(0)
	table_leaf_list := make([dynamic]Factor_Leaf, b.member)
	Leaf_Build :: struct {
		leaf:  i32,
		parts: u64,
		sites: [dynamic]Member_Site,
	}
	leaf_list := make([dynamic]Leaf_Build, b.member)
	Resolved_Cons :: struct {
		end_node: rules.Node_Index,
		part:     u8,
		scope:    i32,
		site:     []tape.Step,
		is_keys:  bool,
	}
	res_cons := make([dynamic]Resolved_Cons, b.member)

	for c in cons {
		bit := u64(1) << c.part
		if (fm.refuse & bit) != 0 { continue }
		saved_sc := b.scope
		b.scope = c.scope
		words := make([dynamic]string, b.member)
		end_node := resolve_end(b, d, arena, c.node, &words)
		eff_scope := b.scope
		b.scope = saved_sc
		if end_node == rules.NONE { continue }
		c_site := constraint_site(b, arena, c, words[:])
		if b.err.kind != .None { return nil, false }
		cn := &d.nodes[end_node]
		if cn.kinds == {} {
			fm.refuse |= bit
			append_member_site(b, &ref_sites, bit, c_site)
			continue
		}
		b.scope = eff_scope
		if judges_nothing(b, d, end_node) {
			b.scope = saved_sc
			continue
		}
		is_plain_leaf := !holds(b, d, end_node) && cn.object < 0 && cn.array < 0 && cn.attributes == 0
		if is_plain_leaf {
			leaf_id := node_leaf(b, d, end_node, arena)
			b.scope = saved_sc
			if b.err.kind != .None { return nil, false }
			if leaf_id == 0 { continue }
			l := &b.leaves[leaf_id - 1]
			is_disc := l.has_enum && !l.minimum.set && !l.maximum.set && !l.multiple_of.set && l.pattern == nil && l.formats == {} && l.min_length == 0 && l.max_length == max(u64) && l.min_items == 0 && l.max_items == max(u64) && l.min_members == 0 && l.max_members == max(u64) && !l.integer_spelled && (disc_parts & bit) == 0 && enum_keys_fit_kinds(l)
			if is_disc && len(l.enum_keys) > 0 {
				disc_parts |= bit
				for k in l.enum_keys {
					fb_append(fb, &disc_entries, Disc_Entry{key = k, part = c.part})
				}
				ms, merr := make([]Member_Site, 1, arena)
				if merr != nil {
					refuse_plan(b, .No_Memory)
					return nil, false
				}
				ms[0] = {parts = bit, site = c_site}
				fb_append(fb, &table_leaf_list, Factor_Leaf{leaf = leaf_id, parts = bit, sites = ms})
				continue
			}
			merged_leaf := false
			for &fl in leaf_list {
				if fl.leaf == leaf_id {
					fl.parts |= bit
					append_member_site(b, &fl.sites, bit, c_site)
					merged_leaf = true
					break
				}
			}
			if !merged_leaf {
				slist := make([dynamic]Member_Site, b.member)
				fb_append(fb, &slist, Member_Site{parts = bit, site = c_site})
				fb_append(fb, &leaf_list, Leaf_Build{leaf = leaf_id, parts = bit, sites = slist})
			}
			continue
		}
		keys_only := is_keys_only_node(b, d, arena, end_node)
		b.scope = saved_sc
		fb_append(fb, &res_cons, Resolved_Cons{end_node = end_node, part = c.part, scope = eff_scope, site = c_site, is_keys = keys_only})
	}

	if len(ref_sites) > 0 { fm.refuse_sites = clone_slice(b, ref_sites[:], arena) }
	if len(table_leaf_list) > 0 {
		tl, tlerr := make([]Factor_Leaf, len(table_leaf_list), arena)
		if tlerr != nil {
			refuse_plan(b, .No_Memory)
			return nil, false
		}
		copy(tl, table_leaf_list[:])
		fm.table_leaves = tl
	}

	Choice_Node :: struct {
		node:  rules.Node_Index,
		scope: i32,
		parts: u64,
		sites: [dynamic]Member_Site,
	}
	choice_nodes := make([dynamic]Choice_Node, b.member)
	add_choice_node :: proc(fb: ^Factor_Build, list: ^[dynamic]Choice_Node, node: rules.Node_Index, scope: i32, bit: u64, site: []tape.Step) {
		for &ch in list^ {
			if ch.node == node && ch.scope == scope {
				ch.parts |= bit
				append_member_site(fb.b, &ch.sites, bit, site)
				return
			}
		}
		sl := make([dynamic]Member_Site, fb.b.member)
		fb_append(fb, &sl, Member_Site{parts = bit, site = site})
		fb_append(fb, list, Choice_Node{node = node, scope = scope, parts = bit, sites = sl})
	}

	for p in 0 ..< len(fb.parts) {
		bit := u64(1) << uint(p)
		val_idx, val_n, key_idx, key_n := -1, 0, -1, 0
		for rc, ri in res_cons {
			if int(rc.part) != p { continue }
			if rc.is_keys {
				key_idx, key_n = ri, key_n + 1
			} else {
				val_idx, val_n = ri, val_n + 1
			}
		}
		if val_n == 1 && key_n == 1 {
			vc, kc := res_cons[val_idx], res_cons[key_idx]
			vn, kn := &d.nodes[vc.end_node], &d.nodes[kc.end_node]
			sv_h := b.scope
			b.scope = vc.scope
			v_holds := holds(b, d, vc.end_node)
			b.scope = sv_h
			if !v_holds && vc.scope == kc.scope && .Object in vn.kinds && !vn.has_enum && vn.const_of == nil && vn.unevaluated_properties == nil && vn.unevaluated_items == nil && (vn.object < 0 || d.objects[vn.object].keys == rules.NONE) && (len(d.anchors) == 0 || vn.resource == kn.resource) {
				new_o := d.objects[vn.object] if vn.object >= 0 else rules.Object{additional = rules.NONE, keys = rules.NONE}
				new_o.keys = d.objects[kn.object].keys
				new_o_idx := i32(len(d.objects))
				new_vn := vn^
				new_vn.object = new_o_idx
				new_v_idx := rules.Node_Index(len(d.nodes))
				if !push_checked(b, &d.objects, new_o) || !push_checked(b, &d.nodes, new_vn) { return nil, false }
				ks, kserr := make([]tape.Step, len(kc.site) + 1, arena)
				if kserr != nil {
					refuse_plan(b, .No_Memory)
					return nil, false
				}
				copy(ks, kc.site)
				ks[len(kc.site)] = tape.Name("propertyNames")
				if !put_checked(b, &b.keys_sites, new_v_idx, ks) { return nil, false }
				add_choice_node(fb, &choice_nodes, new_v_idx, vc.scope, bit, vc.site)
				continue
			}
		}
		for rc in res_cons {
			if int(rc.part) == p {
				add_choice_node(fb, &choice_nodes, rc.end_node, rc.scope, bit, rc.site)
			}
		}
	}

	if len(disc_entries) > 0 {
		fm.table = build_factor_table(b, arena, tables, disc_entries[:], disc_parts)
	}
	if len(leaf_list) > 0 {
		leaves, lerr := make([]Factor_Leaf, len(leaf_list), arena)
		if lerr != nil {
			refuse_plan(b, .No_Memory)
			return nil, false
		}
		for fl, i in leaf_list {
			leaves[i] = {leaf = fl.leaf, parts = fl.parts, sites = clone_slice(b, fl.sites[:], arena)}
		}
		fm.leaves = leaves
	}
	if len(choice_nodes) > 0 {
		choices, cerr := make([]Factor_Choice, len(choice_nodes), arena)
		if cerr != nil {
			refuse_plan(b, .No_Memory)
			return nil, false
		}
		saved_sc := b.scope
		for ch, i in choice_nodes {
			b.scope = ch.scope
			rec := arm_record(b, d, arena, ch.node, nil)
			if b.err.kind != .None {
				b.scope = saved_sc
				return nil, false
			}
			choices[i] = {record = rec, parts = ch.parts, sites = clone_slice(b, ch.sites[:], arena)}
		}
		b.scope = saved_sc
		fm.choices = choices
	}
	return fm, true
}

@(private = "file")
is_keys_only_node :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, end_node: rules.Node_Index) -> bool {
	if holds(b, d, end_node) { return false }
	n := &d.nodes[end_node]
	if n.kinds != rules.EVERY_KIND || n.rules != {} || n.has_enum || n.const_of != nil || n.array >= 0 || n.object < 0 || n.attributes > 0 {
		return false
	}
	o := &d.objects[n.object]
	if len(o.members) > 0 || len(o.patterns) > 0 || o.additional != rules.NONE || len(o.dependents) > 0 || o.keys == rules.NONE {
		return false
	}
	sv := b.scope
	k_end := resolve_end(b, d, arena, o.keys)
	k_ok := k_end != rules.NONE && !holds(b, d, k_end)
	b.scope = sv
	return k_ok
}

@(private)
const_member_node :: proc(b: ^Builder, d: ^rules.Description, arena, tables: runtime.Allocator, val: rules.Value) -> rules.Node_Index {
	k := rules.value_kind(val)
	idx := rules.Node_Index(len(d.nodes))
	if k != .Array && k != .Object {
		ev, err := make([]rules.Value, 1, tables)
		if err != nil {
			refuse_plan(b, .No_Memory)
			return rules.NONE
		}
		ev[0] = val
		n := rules.Node{kinds = rules.EVERY_KIND, has_enum = true, enum_of = ev, array = -1, object = -1}
		return idx if push_checked(b, &d.nodes, n) else rules.NONE
	}
	n := rules.Node{kinds = rules.EVERY_KIND, const_of = val, array = -1, object = -1}
	return idx if push_checked(b, &d.nodes, n) else rules.NONE
}

@(private = "file")
enum_keys_fit_kinds :: proc "contextless" (l: ^rules.Leaf) -> bool {
	if l.kinds == rules.EVERY_KIND { return true }
	for k in l.enum_keys {
		if len(k) == 0 { return false }
		switch k[0] {
		case 's':      if .String not_in l.kinds { return false }
		case 'b':      if .Bytes not_in l.kinds { return false }
		case 't', 'f': if .Bool not_in l.kinds { return false }
		case 'z':      if .Null not_in l.kinds { return false }
		case 'n':      if .Number not_in l.kinds { return false }
		case:          return false
		}
	}
	return true
}

@(private = "file")
build_factor_table :: proc(b: ^Builder, arena, tables: runtime.Allocator, entries: []Disc_Entry, all_parts: u64) -> ^Factor_Table {
	uniq := make([dynamic]string, b.member)
	for e in entries {
		if !slice.contains(uniq[:], e.key) && !push_checked(b, &uniq, e.key) { return nil }
	}
	rules.enum_sort(uniq[:])
	keys, kerr := make([]string, len(uniq), arena)
	parts, perr := make([]u64, len(uniq), arena)
	tbl, terr := new(Factor_Table, arena)
	if kerr != nil || perr != nil || terr != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	copy(keys, uniq[:])
	for e in entries {
		for k, i in keys {
			if k == e.key {
				parts[i] |= u64(1) << e.part
				break
			}
		}
	}
	tbl^ = {keys = keys, parts = parts, all = all_parts}
	return tbl
}


// The parts below a choice under `ops[op_idx]`, every part below it when `in_choice`. A `not` and the condition of an
// `if` count as choices, as the errors of their parts are never the instance's.
@(private = "file")
parts_below_choices :: proc "contextless" (ops: []Factor_Op, op_idx: i16, in_choice: bool) -> (parts: u64) #no_bounds_check {
	op := ops[op_idx]
	#partial switch op.kind {
	case .Part:                return u64(1) << op.bit if in_choice else 0
	case .Any_Mask, .One_Mask: return op.mask
	case .Not:                 return parts_below_choices(ops, op.first, true)
	case .If:
		parts = parts_below_choices(ops, op.first, true)
		if op.count >= 0 { parts |= parts_below_choices(ops, op.count, in_choice) }
		if op.else_op >= 0 { parts |= parts_below_choices(ops, op.else_op, in_choice) }
		return
	}
	for i in 0 ..< op.count { parts |= parts_below_choices(ops, op.first + i, in_choice || op.kind != .All) }
	return
}

