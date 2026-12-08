// Factored held-container circuit gathering (`gather_container`), closing compilation, and op flattening.
package check

import "base:runtime"
import "core:slice"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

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
	clear(&b.resolve_words)
	u_end := resolve_end(b, d, fb.arena, u_node, &b.resolve_words)
	if u_end == rules.NONE {
		fb.ok = false
		return -1, false, false
	}
	u_kw := "unevaluatedItems" if is_array else "unevaluatedProperties"
	base := site_concat(b, fb.arena, site_prefix, tape.Name(u_kw))
	u_site := site_with_words(b, fb.arena, base, b.resolve_words[:])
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
	clear(&b.resolve_words)
	end_node := resolve_end(b, d, fb.arena, node, &b.resolve_words)
	site := site_with_words(b, fb.arena, site_prefix, b.resolve_words[:])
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
add_const_fail_part :: proc(fb: ^Factor_Build, ck: Part_Const_Kind, site: []tape.Step) -> i16 {
	p := empty_part(site)
	p.const_kind, p.no_eval, p.min_members = ck, true, max(u64)
	return add_part_op(fb, p, is_enum = (ck == .Enum))
}

@(private = "file")
add_trivial_part :: proc(fb: ^Factor_Build, site: []tape.Step) -> i16 {
	p := empty_part(site)
	p.max_members = max(u64)
	return add_part_op(fb, p)
}

@(private = "file")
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

@(private = "file")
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

@(private)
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

// The parts below a choice under `ops[op_idx]`, every part below it when `in_choice`. A `not` and the condition of an
// `if` count as choices, as the errors of their parts are never the instance's.
@(private)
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
