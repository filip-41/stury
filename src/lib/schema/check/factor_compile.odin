// Factored held-object compilation (`factor_of`) and shared factor initialization helpers.
package check

import "base:runtime"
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
	n := u8(len(fb.parts))
	f.ops = ops_slice
	f.uneval_false = uneval_false
	f.all_parts = ~u64(0) if n == 64 else (u64(1) << n) - 1
	f.monotone = ops_monotone(f.ops)
	f.part_meta, f.no_emit_mask = finalize_part_meta(b, arena, fb.parts[:])
	if b.err.kind != .None { return nil }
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
			if op.kind == .If {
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
	if !fb.ok || root_op < 0 || len(fb.parts) == 0 {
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
		if b.err.kind != .None { return nil }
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
	merge_factor_keys :: proc(fb: ^Factor_Build, list: ^[dynamic]Factor_Keys, leaf, record: i32, bit: u64) {
		for &fk in list^ {
			if fk.record == record && (record >= 0 || fk.leaf == leaf) {
				fk.parts |= bit
				return
			}
		}
		fb_append(fb, list, Factor_Keys{leaf = leaf, record = record, parts = bit})
	}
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
				merge_factor_keys(&fb, &keys_list, 0, krec, bit)
			} else {
				kl := node_leaf(b, d, pt.keys_node, arena)
				b.scope = sv
				if b.err.kind != .None { return nil }
				if kl > 0 { merge_factor_keys(&fb, &keys_list, kl, -1, bit) }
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
					want_mask: u64
					for wnm, j in dep.required {
						wants[j] = name_to_idx[wnm]
						if len(names) <= 64 { want_mask |= u64(1) << uint(wants[j]) }
					}
					fb_append(&fb, &dep_req_list, Factor_Dep_Required{trigger = name_to_idx[dep.name], wants = wants, parts = bit, keyword = kw, want_mask = want_mask})
				}
			}
		}
	}
	req_list := make([dynamic]Factor_Required, b.tables)
	for mask, idx in req_masks {
		if mask != 0 {
			fb_append(&fb, &req_list, Factor_Required{member = i32(idx), parts = mask})
			if len(names) <= 64 { f.required_mask |= u64(1) << uint(idx) }
		}
	}
	if len(names) <= 64 && f.required_mask != 0 {
		rp, rperr := make([]u64, len(names), arena)
		if rperr != nil {
			refuse_plan(b, .No_Memory)
			return nil
		}
		copy(rp, req_masks)
		f.req_parts = rp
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
		pp: []u64
		if len(names) <= 64 {
			pperr: runtime.Allocator_Error
			pp, pperr = make([]u64, len(names), arena)
			if pperr != nil {
				refuse_plan(b, .No_Memory)
				return nil
			}
		}
		for pr, i in fb.presence {
			idx := name_to_idx[pr.name]
			pres[i] = {member = idx, part = pr.part}
			if pp != nil {
				pp[idx] |= u64(1) << pr.part
				f.presence_mask |= u64(1) << uint(idx)
			}
		}
		f.presence = pres
		f.pres_parts = pp
	}

	mi, mi_ok := build_member_index(&fb, name_to_idx, len(names))
	if !mi_ok { return nil }

	re_scratch: regex.Scratch
	has_pats := len(f.patterns) > 0
	if has_pats {
		re_err: regex.Error
		re_scratch, re_err = regex.scratch_make(b.tables)
		if re_err.kind != .None {
			refuse_plan(b, .No_Memory)
			return nil
		}
	}
	defer if has_pats { regex.scratch_destroy(&re_scratch) }

	for nm, idx in names {
		pat_mask := u8(0)
		if has_pats {
			for re, pi in f.patterns {
				found, serr := regex.search(re, nm, 0, nil, &re_scratch)
				if serr.kind != .None {
					refuse_plan(b, .No_Memory)
					return nil
				}
				if found { pat_mask |= u8(1) << uint(pi) }
			}
		}
		fm, ok := build_factor_member(&fb, &mi, nm, idx, pat_mask, false)
		if !ok { return nil }
		rec_idx := int(block_at) + idx
		b.records[rec_idx] = Record{word = NO_KEY, meta = u32(rec_idx), kind = .Checked}
		b.meta[rec_idx] = Meta{name = nm, block = -1}
		b.uses[rec_idx] = Use{member = fm}
	}
	if !has_pats {
		fm, ok := build_factor_member(&fb, &mi, "", -1, 0, true)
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
			fm, ok := build_factor_member(&fb, &mi, "", -1, u8(c), true)
			if !ok { return nil }
			cls_slice[c] = fm
		}
		f.classes = cls_slice
	}
	return f
}

@(private = "file")
site_alloc_copy :: proc(b: ^Builder, arena: runtime.Allocator, base: []tape.Step, extra_len: int) -> ([]tape.Step, bool) {
	out, err := make([]tape.Step, len(base) + extra_len, arena)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return nil, false
	}
	copy(out, base)
	return out, true
}

@(private)
site_concat :: proc(b: ^Builder, arena: runtime.Allocator, base: []tape.Step, extra: ..tape.Step) -> []tape.Step {
	if len(base) == 0 && len(extra) == 0 { return nil }
	out, ok := site_alloc_copy(b, arena, base, len(extra))
	if !ok { return nil }
	copy(out[len(base):], extra)
	return out
}

@(private)
site_with_words :: proc(b: ^Builder, arena: runtime.Allocator, base: []tape.Step, words: []string) -> []tape.Step {
	if len(words) == 0 { return base if len(base) > 0 else nil }
	out, ok := site_alloc_copy(b, arena, base, len(words))
	if !ok { return nil }
	for w, i in words {
		out[len(base) + i] = tape.Name(w)
	}
	return out
}

@(private = "file")
finalize_part_meta :: proc(b: ^Builder, arena: runtime.Allocator, parts: []Part_Info) -> (meta: []Part_Meta, no_emit: u64) {
	m, err := make([]Part_Meta, len(parts), arena)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return nil, 0
	}
	for pt, i in parts {
		m[i] = {site = pt.site, fail_leaf = pt.fail_leaf, const_kind = pt.const_kind, uneval_kw = pt.uneval_kw}
		if pt.is_const || pt.is_presence || pt.fail_leaf > 0 || pt.uneval_kw != "" { no_emit |= u64(1) << uint(i) }
	}
	return m, no_emit
}
