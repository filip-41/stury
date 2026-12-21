// The change walk: the keywords that differ between two descriptions walked in step, each with its effect on what
// the schema takes.
package schema

import "base:runtime"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/base/regex"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
Walk_Op_Kind :: enum u8 { Visit, Push_Step, Pop_Step, Unvisit, Object_Shared, Object_Removed, Object_Added, Object_Tail, Attr_Shared, Attr_Removed, Attr_Added }

// A `Push_Step` or `Pop_Step` with no `step` enters or leaves an arm, which names itself in `via`.
@(private = "file")
Walk_Op :: struct {
	kind:       Walk_Op_Kind,
	x, y:       rules.Node_Index,
	idx, other: i32,
	step:       Maybe(tape.Step),
	via:        string,
}

@(private = "file")
Walk :: struct {
	old, new:  ^Side,
	forward:   Prover,
	backward:  Prover,
	out:       [dynamic]Change,
	path:      [dynamic]tape.Step,
	visited:   map[[2]rules.Node_Index]struct{},
	ops:       [dynamic]Walk_Op,
	allocator: runtime.Allocator,
	scratch:   runtime.Allocator,
	steps:         int,
	truncated:     bool,
	oom:           bool,
	has_xml_order: bool,
	via:           [dynamic]string,
}

@(private = "file")
MAX_WALK :: 20_000

@(private = "file", rodata)
EMPTY_OBJECT := rules.Object{additional = rules.NONE, keys = rules.NONE}

@(private = "file", rodata)
EMPTY_ARRAY := rules.Array{items = rules.NONE}

@(private = "file")
object_at :: proc "contextless" (d: ^rules.Description, idx: rules.Node_Index) -> ^rules.Object {
	return &d.objects[idx] if idx >= 0 else &EMPTY_OBJECT
}

@(private)
changes_of :: proc(old, new: ^Side, allocator, scratch, backing: runtime.Allocator) -> ([]Change, bool, runtime.Allocator_Error) {
	w := Walk {
		old       = old,
		new       = new,
		forward   = prover_of(old, new, scratch, backing),
		backward  = prover_of(new, old, scratch, backing),
		out       = make([dynamic]Change, allocator),
		visited   = make(map[[2]rules.Node_Index]struct{}, 32, scratch),
		path      = make([dynamic]tape.Step, scratch),
		via       = make([dynamic]string, scratch),
		ops           = make([dynamic]Walk_Op, 0, 32, scratch),
		allocator     = allocator,
		scratch       = scratch,
		has_xml_order = desc_has_xml_order(old.d) || desc_has_xml_order(new.d),
	}
	defer {
		prover_destroy(&w.forward)
		prover_destroy(&w.backward)
	}
	sql_ext_changed(&w)
	append(&w.ops, Walk_Op{kind = .Visit, x = old.d.root, y = new.d.root})
	for len(w.ops) > 0 && !w.oom {
		op := pop(&w.ops)
		switch op.kind {
		case .Push_Step:
			if step, has := op.step.?; has { append(&w.path, step) }
			if op.via != "" { append(&w.via, op.via) }
		case .Pop_Step:
			if op.via != "" { pop(&w.via) }
			if op.step != nil { pop(&w.path) }
		case .Unvisit:
			delete_key(&w.visited, [2]rules.Node_Index{op.x, op.y})
		case .Visit:
			visit_nodes(&w, op.x, op.y)
		case .Object_Shared, .Object_Removed, .Object_Added:
			walk_member_op(&w, op, false)
		case .Object_Tail:
			a, b := object_at(w.old.d, op.x), object_at(w.new.d, op.y)
			if !same_node(&w.forward, a.keys, b.keys) {
				emit(&w, "propertyNames", "set" if a.keys != rules.NONE else "", "set" if b.keys != rules.NONE else "", relation(&w, nodes_or_none(a.keys, w.scratch), nodes_or_none(b.keys, w.scratch)))
			}
			ba, bb: [24]u8 = ---, ---
			if len(a.patterns) + len(b.patterns) > 0 && !same_patterns_eq(&w.forward, a.patterns, b.patterns) {
				eff: Effect = .Narrows if len(a.patterns) == 0 else (.Widens if len(b.patterns) == 0 else .Unknown)
				emit_numbers(&w, "patternProperties", strconv.write_int(ba[:], i64(len(a.patterns)), 10), strconv.write_int(bb[:], i64(len(b.patterns)), 10), eff)
			}
			if len(a.dependents) + len(b.dependents) > 0 {
				a_req, b_req, a_sch, b_sch, req_diff, sch_diff := compare_dependents(&w.forward, a.dependents, b.dependents)
				if req_diff {
					eff: Effect = .Narrows if a_req == 0 else (.Widens if b_req == 0 else .Unknown)
					emit_numbers(&w, "dependentRequired", strconv.write_int(ba[:], i64(a_req), 10), strconv.write_int(bb[:], i64(b_req), 10), eff)
				}
				if sch_diff {
					eff: Effect = .Narrows if a_sch == 0 else (.Widens if b_sch == 0 else .Unknown)
					emit_numbers(&w, "dependentSchemas", strconv.write_int(ba[:], i64(a_sch), 10), strconv.write_int(bb[:], i64(b_sch), 10), eff)
				}
			}
			if w.has_xml_order { xml_order_changed(&w, i32(op.x), i32(op.y)) }
		case .Attr_Shared, .Attr_Removed, .Attr_Added:
			walk_member_op(&w, op, true)
		}
	}
	if w.oom { return nil, false, .Out_Of_Memory }
	return w.out[:], w.truncated || w.forward.exhausted || w.backward.exhausted, nil
}

@(private = "file")
compare_dependents :: proc(p: ^Prover, a, b: []rules.Dependent) -> (a_req, b_req, a_sch, b_sch: int, req_diff, sch_diff: bool) {
	for d in a { if d.node != nil { a_sch += 1 } else { a_req += 1 } }
	for d in b { if d.node != nil { b_sch += 1 } else { b_req += 1 } }
	req_diff = a_req != b_req
	sch_diff = a_sch != b_sch
	if !req_diff {
		for ia, ib := 0, 0; !req_diff; ia, ib = ia + 1, ib + 1 {
			for ia < len(a) && a[ia].node != nil { ia += 1 }
			for ib < len(b) && b[ib].node != nil { ib += 1 }
			if ia >= len(a) || ib >= len(b) { break }
			req_diff = a[ia].name != b[ib].name || !slice.equal(a[ia].required, b[ib].required)
		}
	}
	if !sch_diff {
		for ia, ib := 0, 0; !sch_diff; ia, ib = ia + 1, ib + 1 {
			for ia < len(a) && a[ia].node == nil { ia += 1 }
			for ib < len(b) && b[ib].node == nil { ib += 1 }
			if ia >= len(a) || ib >= len(b) { break }
			sch_diff = a[ia].name != b[ib].name || !slice.equal(a[ia].required, b[ib].required) || !same_node(p, a[ia].node.?, b[ib].node.?)
		}
	}
	return
}

@(private = "file")
walk_member_op :: proc(w: ^Walk, op: Walk_Op, is_attr: bool) {
	a, b := object_at(w.old.d, op.x), object_at(w.new.d, op.y)
	kw := "attributes" if is_attr else "properties"
	#partial switch op.kind {
	case .Object_Shared, .Attr_Shared:
		m, n := a.members[op.idx], b.members[op.other]
		st := tape.Name(strings.concatenate({"@", m.name}, w.scratch) if is_attr else m.name)
		append(&w.path, st)
		if m.required != n.required {
			emit(w, "required", "required" if m.required else "optional", "required" if n.required else "optional", .Narrows if n.required else .Widens)
		}
		pop(&w.path)
		mark := len(w.ops)
		queue_step(w, st, m.node, n.node)
		slice.reverse(w.ops[mark:])
	case .Object_Removed, .Attr_Removed, .Object_Added, .Attr_Added:
		added := op.kind == .Object_Added || op.kind == .Attr_Added
		m := b.members[op.idx] if added else a.members[op.idx]
		st := tape.Name(strings.concatenate({"@", m.name}, w.scratch) if is_attr else m.name)
		append(&w.path, st)
		if !m.only_required {
			other_obj := a if added else b
			lhs, rhs := other_obj.additional, m.node
			if !added { lhs, rhs = m.node, other_obj.additional }
			effect := relation(w, nodes_or_none(lhs, w.scratch), nodes_or_none(rhs, w.scratch)) if len(other_obj.patterns) == 0 else Effect.Unknown
			emit(w, kw, "" if added else "defined", "defined" if added else "", effect)
		}
		if m.required {
			emit(w, "required", "" if added else "required", "required" if added else "", .Narrows if added else .Widens)
		}
		pop(&w.path)
	}
}

// The SQL DDL key facts of `d`, when it carries them. A missing extension
// reads as no keys, so DDL-vs-other comparisons report keys added/removed.
@(private = "file")
desc_sql_ext :: proc "contextless" (d: ^rules.Description) -> (rules.Sql_Table_Ext, bool) {
	if d == nil { return {}, false }
	ext, is_sql := d.ext.(rules.Sql_Table_Ext)
	return ext, is_sql
}

@(private = "file")
desc_has_sql_ext :: proc "contextless" (d: ^rules.Description) -> bool {
	_, is_sql := desc_sql_ext(d)
	return is_sql
}

// Lower-case ASCII copy of `s` in `a`, so SQL identifier spelling case alone
// is not a schema change.
@(private = "file")
sql_fold_ident :: proc(s: string, a: runtime.Allocator) -> string {
	out, err := strings.clone(s, a)
	if err != nil || len(out) < len(s) { return s }
	b := transmute([]u8)out
	for i in 0 ..< len(b) {
		if b[i] >= 'A' && b[i] <= 'Z' { b[i] += 32 }
	}
	return out
}

@(private = "file")
sql_cols_text :: proc(w: ^Walk, cols: []string) -> string {
	parts := make([dynamic]string, w.scratch)
	for c in cols {
		append(&parts, sql_fold_ident(c, w.scratch))
	}
	return strings.join(parts[:], ",", w.scratch)
}

@(private = "file")
sql_group_texts :: proc(w: ^Walk, groups: [][]string) -> []string {
	parts := make([dynamic]string, w.scratch)
	for grp in groups {
		append(&parts, sql_cols_text(w, grp))
	}
	return parts[:]
}

@(private = "file")
sql_sorted_unique :: proc(w: ^Walk, texts: []string) -> []string {
	if len(texts) == 0 { return nil }
	sorted, _ := slice.clone(texts, w.scratch)
	base_sort.ordered(sorted)
	return slice.unique(sorted)
}

@(private = "file", rodata)
SQL_CMP_SYM := [rules.Sql_Cmp_Op]string {
	.Eq  = " = ",
	.Neq = " != ",
	.Lt  = " < ",
	.Lte = " <= ",
	.Gt  = " > ",
	.Gte = " >= ",
}

@(private = "file")
sql_check_texts :: proc(w: ^Walk, checks: []rules.Sql_Check) -> []string {
	parts := make([dynamic]string, w.scratch)
	for c in checks {
		append(&parts, strings.concatenate({sql_fold_ident(c.lhs, w.scratch), SQL_CMP_SYM[c.op], sql_fold_ident(c.rhs, w.scratch)}, w.scratch))
	}
	return parts[:]
}

@(private = "file")
sql_fk_texts :: proc(w: ^Walk, fks: []rules.Sql_Foreign_Key) -> []string {
	parts := make([dynamic]string, w.scratch)
	for fk in fks {
		suffix := " MATCH FULL" if fk.match_full else ""
		text := strings.concatenate({
			sql_cols_text(w, fk.columns), "->", sql_fold_ident(fk.ref_table, w.scratch), "(",
			sql_cols_text(w, fk.ref_columns), ")", suffix,
		}, w.scratch)
		append(&parts, text)
	}
	return parts[:]
}

@(private = "file")
sql_key_effect :: proc(old_empty, new_empty: bool) -> Effect {
	if old_empty {
		return .Narrows
	}
	if new_empty {
		return .Widens
	}
	return .Both
}

@(private = "file")
sql_sorted_subset :: proc "contextless" (a, b: []string) -> bool {
	j := 0
	for x in a {
		for j < len(b) && b[j] < x { j += 1 }
		if j == len(b) || b[j] != x { return false }
	}
	return true
}

// The effect of a key/check-group set change, by set inclusion (group order and
// identifier case already folded away in the sorted unique texts).
@(private = "file")
sql_set_effect :: proc "contextless" (old_sorted, new_sorted: []string) -> Effect {
	if sql_sorted_subset(old_sorted, new_sorted) { return .Narrows }
	if sql_sorted_subset(new_sorted, old_sorted) { return .Widens }
	return .Both
}

@(private = "file")
emit_sql_group_diff :: proc(w: ^Walk, keyword: string, old_texts, new_texts: []string) {
	old_s := sql_sorted_unique(w, old_texts)
	new_s := sql_sorted_unique(w, new_texts)
	old_j := strings.join(old_s, ";", w.scratch) if len(old_s) > 0 else ""
	new_j := strings.join(new_s, ";", w.scratch) if len(new_s) > 0 else ""
	if old_j != new_j {
		emit(w, keyword, old_j, new_j, sql_set_effect(old_s, new_s))
	}
}

// Primary-key, UNIQUE, foreign-key, and CHECK changes between two SQL DDL tables.
@(private = "file")
sql_ext_changed :: proc(w: ^Walk) {
	old_ext, old_sql := desc_sql_ext(w.old.d)
	new_ext, new_sql := desc_sql_ext(w.new.d)
	if !old_sql && !new_sql { return }
	old_pk := sql_cols_text(w, old_ext.primary_key)
	new_pk := sql_cols_text(w, new_ext.primary_key)
	if old_pk != new_pk {
		emit(w, "primaryKey", old_pk, new_pk, sql_key_effect(old_pk == "", new_pk == ""))
	}
	emit_sql_group_diff(w, "uniqueKeys", sql_group_texts(w, old_ext.unique_columns), sql_group_texts(w, new_ext.unique_columns))
	emit_sql_group_diff(w, "foreignKey", sql_fk_texts(w, old_ext.foreign_keys), sql_fk_texts(w, new_ext.foreign_keys))
	emit_sql_group_diff(w, "checks", sql_check_texts(w, old_ext.checks), sql_check_texts(w, new_ext.checks))
	if old_ext.uncompiled_checks != new_ext.uncompiled_checks {
		ba, bb: [24]u8 = ---, ---
		emit(w, "checks", strconv.write_int(ba[:], i64(old_ext.uncompiled_checks), 10), strconv.write_int(bb[:], i64(new_ext.uncompiled_checks), 10), .Unknown)
	}
}

@(private = "file")
clone_opt_str :: proc(w: ^Walk, s: string) -> string {
	if s == "" { return "" }
	cp, err := strings.clone(s, w.allocator)
	if err != nil { w.oom = true }
	return cp
}

@(private = "file")
emit :: proc(w: ^Walk, keyword, old, new: string, effect: Effect) {
	ov: Maybe(rules.Value) = rules.Value(clone_opt_str(w, old)) if old != "" else nil
	nv: Maybe(rules.Value) = rules.Value(clone_opt_str(w, new)) if new != "" else nil
	emit_values(w, keyword, ov, nv, effect)
}

@(private = "file")
emit_numbers :: proc(w: ^Walk, keyword, old, new: string, effect: Effect) {
	ov: Maybe(rules.Value) = rules.Value(rules.Number_Text{text = clone_opt_str(w, old)}) if old != "" else nil
	nv: Maybe(rules.Value) = rules.Value(rules.Number_Text{text = clone_opt_str(w, new)}) if new != "" else nil
	emit_values(w, keyword, ov, nv, effect)
}

// Inside a `oneOf` arm a change can widen one arm and so refuse what two arms took, so its effect is unknown.
@(private = "file")
emit_values :: proc(w: ^Walk, keyword: string, old, new: Maybe(rules.Value), effect: Effect) {
	if w.oom { return }
	told := Effect.Unknown if w.forward.exhausted || w.backward.exhausted || slice.contains(w.via[:], "oneOf") else effect
	named := keyword
	if len(w.via) > 0 {
		named = strings.join({strings.join(w.via[:], "/", w.scratch), keyword}, "/", w.scratch)
	}
	path_cp, perr := tape.clone_steps(w.path[:], w.allocator)
	if perr != nil { w.oom = true; return }
	kw_cp, kerr := strings.clone(named, w.allocator)
	if kerr != nil { w.oom = true; return }
	if _, err := append(&w.out, Change{path = path_cp, keyword = kw_cp, old = old, new = new, effect = told}); err != nil {
		w.oom = true
	}
}

@(private = "file")
relation :: proc(w: ^Walk, x, y: []rules.Node_Index) -> Effect {
	widens := included(&w.forward, x, y, 0)
	narrows := included(&w.backward, y, x, 0)
	if widens && narrows { return .None }
	if widens { return .Widens }
	if narrows { return .Narrows }
	return .Unknown
}

@(private = "file")
queue_step :: proc(w: ^Walk, step: Maybe(tape.Step), x, y: rules.Node_Index, via := "") {
	append(&w.ops, Walk_Op{kind = .Push_Step, step = step, via = via})
	append(&w.ops, Walk_Op{kind = .Visit, x = x, y = y})
	append(&w.ops, Walk_Op{kind = .Pop_Step, step = step, via = via})
}

@(private = "file")
visit_nodes :: proc(w: ^Walk, x, y: rules.Node_Index) {
	if x == rules.NONE || y == rules.NONE {
		if x != y {
			emit(w, "schema", "any" if x == rules.NONE else "restricted", "any" if y == rules.NONE else "restricted", relation(w, nodes_or_none(x, w.scratch), nodes_or_none(y, w.scratch)))
		}
		return
	}
	w.steps += 1
	if w.steps > MAX_WALK {
		w.truncated = true
		return
	}
	if len(w.path) > MAX_DEPTH {
		w.truncated = true
		return
	}
	pair := [2]rules.Node_Index{x, y}
	if pair in w.visited || same_node(&w.forward, x, y) {
		return
	}
	// `visited` marks the pairs on the walk's way down, so a cycle ends, and `Unvisit` clears the mark once the
	// children have run. The ops are a stack, so the children's ops are reversed to run in the order queued.
	w.visited[pair] = {}
	append(&w.ops, Walk_Op{kind = .Unvisit, x = x, y = y})

	a, b := &w.old.d.nodes[x], &w.new.d.nodes[y]
	kinds_changed(w, a, b)
	rules_changed(w, a.rules, b.rules)
	if a.xsd_calendar != b.xsd_calendar {
		emit_values(w, "format", rules.Value(a.xsd_calendar), rules.Value(b.xsd_calendar), .Narrows if b.xsd_calendar else .Widens)
	}
	if a.xsd_decimal != b.xsd_decimal {
		emit_values(w, "type", rules.Value(a.xsd_decimal), rules.Value(b.xsd_decimal), .Narrows if b.xsd_decimal else .Widens)
	}
	if a.xsd_nillable != b.xsd_nillable {
		emit_values(w, "nillable", rules.Value(a.xsd_nillable), rules.Value(b.xsd_nillable), .Widens if b.xsd_nillable else .Narrows)
	}
	if a.xml_id_role != b.xml_id_role {
		emit(w, "idRole", "set" if a.xml_id_role != .None else "", "set" if b.xml_id_role != .None else "", .Unknown)
	}
	if a.xsd_type_flags != b.xsd_type_flags {
		emit(w, "typeFlags", "set" if a.xsd_type_flags != {} else "", "set" if b.xsd_type_flags != {} else "", .Unknown)
	}
	if a.xsd_builtin != b.xsd_builtin {
		emit(w, "builtin", "set" if a.xsd_builtin != 0 else "", "set" if b.xsd_builtin != 0 else "", .Unknown)
	}
	enum_changed(w, a, b)

	mark := len(w.ops)
	arms_changed(w, "anyOf", a.any_of, b.any_of, .Narrows, .Widens)
	arms_changed(w, "allOf", a.all_of, b.all_of, .Widens, .Narrows)
	arms_changed(w, "oneOf", a.one_of, b.one_of, .Unknown, .Unknown)
	for s in ([?]struct { kw: string, a, b: Maybe(rules.Node_Index) }{
		{"$ref", a.ref, b.ref}, {"$dynamicRef", a.dynamic_ref, b.dynamic_ref},
		{"not", a.not, b.not}, {"if", a.cond.test, b.cond.test}, {"then", a.cond.then, b.cond.then}, {"else", a.cond.other, b.cond.other},
		{"unevaluatedItems", a.unevaluated_items, b.unevaluated_items}, {"unevaluatedProperties", a.unevaluated_properties, b.unevaluated_properties},
	}) {
		single_changed(w, s.kw, s.a, s.b)
	}
	array_changed(w, a.array, b.array)
	object_changed(w, a.object, b.object)
	if (a.attributes | b.attributes) != 0 { attrs_changed(w, a.attributes, b.attributes) }
	slice.reverse(w.ops[mark:])
}

@(private = "file")
kinds_text :: proc(k: rules.Kinds, scratch: runtime.Allocator) -> string {
	names := make([dynamic]string, scratch)
	for t in TYPE_KINDS {
		if t.kinds <= k { append(&names, t.name) }
	}
	if .Bytes in k { append(&names, "bytes") }
	return strings.join(names[:], "|", scratch)
}

@(private = "file")
kinds_changed :: proc(w: ^Walk, a, b: ^rules.Node) {
	mask := rules.EVERY_KIND if w.forward.has_bytes else rules.EVERY_JSON_KIND
	ka := (a.kinds + ({.Integer} if .Number in a.kinds else {})) & mask
	kb := (b.kinds + ({.Integer} if .Number in b.kinds else {})) & mask
	if ka == kb && a.integer_spelled == b.integer_spelled {
		return
	}
	effect := Effect.Both
	if (ka < kb && !(b.integer_spelled && !a.integer_spelled && .Integer in ka)) || (ka == kb && a.integer_spelled && !b.integer_spelled) {
		effect = .Widens
	} else if (kb < ka && !(a.integer_spelled && !b.integer_spelled && .Integer in kb)) || (ka == kb && b.integer_spelled && !a.integer_spelled) {
		effect = .Narrows
	}
	emit(w, "type", kinds_text(a.kinds & mask, w.scratch), kinds_text(b.kinds & mask, w.scratch), effect)
}

@(private = "file")
bound_changed :: proc(w: ^Walk, keyword, ex_keyword, x, y: string, strict_x, strict_y, lower: bool) {
	if x == y && strict_x == strict_y { return }
	if x == "" { emit_numbers(w, ex_keyword if strict_y else keyword, "", y, .Narrows); return }
	if y == "" { emit_numbers(w, ex_keyword if strict_x else keyword, x, "", .Widens); return }
	if strict_x != strict_y {
		emit_numbers(w, ex_keyword if strict_x else keyword, x, "", .Widens)
		emit_numbers(w, ex_keyword if strict_y else keyword, "", y, .Narrows)
		return
	}
	if order := rules.tighter(y, x, strict_y, strict_x, lower); order != 0 {
		emit_numbers(w, ex_keyword if strict_y else keyword, x, y, .Narrows if order > 0 else .Widens)
	}
}

@(private = "file")
count_changed :: proc(w: ^Walk, keyword: string, x, y: u64) {
	if x != y {
		bx, by: [24]u8 = ---, ---
		emit_numbers(w, keyword, strconv.write_uint(bx[:], x, 10), strconv.write_uint(by[:], y, 10), .Narrows if y > x else .Widens)
	}
}

@(private = "file")
limit_changed :: proc(w: ^Walk, keyword: string, x, y: Maybe(u64)) {
	if x == y { return }
	bx, by: [24]u8 = ---, ---
	xs := strconv.write_uint(bx[:], x.?, 10) if x != nil else ""
	ys := strconv.write_uint(by[:], y.?, 10) if y != nil else ""
	effect: Effect = .Narrows if x == nil else (.Widens if y == nil else (.Narrows if y.? < x.? else .Widens))
	emit_numbers(w, keyword, xs, ys, effect)
}

@(private = "file")
text_changed :: proc(w: ^Walk, keyword, x, y: string, asserts := true) {
	if x == y { return }
	effect: Effect = .Narrows if x == "" else (.Widens if y == "" else .Unknown)
	if asserts && keyword == "pattern" && x != "" && y != "" {
		x_in_y, _, _ := regex.conjunction_included({x}, y, {}, w.scratch)
		y_in_x, _, _ := regex.conjunction_included({y}, x, {}, w.scratch)
		switch {
		case x_in_y == .Included && y_in_x == .Included:         effect = .None
		case x_in_y == .Included && y_in_x == .Not_Included:     effect = .Widens
		case y_in_x == .Included && x_in_y == .Not_Included:     effect = .Narrows
		case x_in_y == .Not_Included && y_in_x == .Not_Included: effect = .Both
		}
	}
	emit(w, keyword, x, y, effect if asserts else .None)
}

@(private = "file")
rules_changed :: proc(w: ^Walk, x, y: rules.Rules) {
	bound_changed(w, "minimum", "exclusiveMinimum", x.minimum, y.minimum, x.exclusive_minimum, y.exclusive_minimum, true)
	bound_changed(w, "maximum", "exclusiveMaximum", x.maximum, y.maximum, x.exclusive_maximum, y.exclusive_maximum, false)
	if x.multiple_of != y.multiple_of {
		mx, mx_ok := spell.decimal_parse(x.multiple_of)
		my, my_ok := spell.decimal_parse(y.multiple_of)
		if !(x.multiple_of != "" && y.multiple_of != "" && mx_ok && my_ok && spell.decimal_compare(mx, my) == 0) {
			effect := Effect.Unknown
			if x.multiple_of == "" {
				effect = .Narrows
			} else if y.multiple_of == "" {
				effect = .Widens
			} else if mx_ok && my_ok {
				if m, exact := spell.decimal_multiple_of(my, mx); exact && m {
					effect = .Narrows
				} else if m2, exact2 := spell.decimal_multiple_of(mx, my); exact2 && m2 {
					effect = .Widens
				}
			}
			emit_numbers(w, "multipleOf", x.multiple_of, y.multiple_of, effect)
		}
	}
	count_changed(w, "minLength", x.min_length, y.min_length)
	limit_changed(w, "maxLength", x.max_length, y.max_length)
	text_changed(w, "pattern", x.pattern, y.pattern)
	if x.format != "" && x.format == y.format && x.assert_format != y.assert_format {
		emit(w, "format", x.format, y.format, .Narrows if y.assert_format else .Widens)
	} else {
		text_changed(w, "format", x.format, y.format, x.assert_format || y.assert_format)
	}
	count_changed(w, "minItems", x.min_items, y.min_items)
	limit_changed(w, "maxItems", x.max_items, y.max_items)
	count_changed(w, "minProperties", x.min_members, y.min_members)
	limit_changed(w, "maxProperties", x.max_members, y.max_members)
	if x.unique != y.unique {
		emit_values(w, "uniqueItems", rules.Value(x.unique), rules.Value(y.unique), .Narrows if y.unique else .Widens)
	}
}

@(private = "file")
enum_changed :: proc(w: ^Walk, a, b: ^rules.Node) {
	if a.has_enum != b.has_enum {
		emit(w, "enum", "set" if a.has_enum else "", "set" if b.has_enum else "", .Narrows if b.has_enum else .Widens)
	} else if a.has_enum {
		in_a := value_index(a.enum_of, w.scratch)
		in_b := value_index(b.enum_of, w.scratch)
		told := make(map[u64][dynamic]rules.Value, 8, w.scratch)
		for v in a.enum_of {
			if !has_value(in_b, v, w.scratch) && index_add(&told, v, w.scratch) { emit_values(w, "enum", v, nil, .Narrows) }
		}
		for v in b.enum_of {
			if !has_value(in_a, v, w.scratch) && index_add(&told, v, w.scratch) { emit_values(w, "enum", nil, v, .Widens) }
		}
	}
	x, y := a.const_of, b.const_of
	same := false
	if x != nil && y != nil {
		eq, err := rules.value_equal(x, y, .Last, w.scratch)
		same = err == nil && eq
	}
	if (x == nil) != (y == nil) || (x != nil && !same) {
		ox, oy: Maybe(rules.Value)
		if x != nil { ox = x }
		if y != nil { oy = y }
		emit_values(w, "const", ox, oy, .Both if x != nil && y != nil else (.Narrows if y != nil else .Widens))
	}
}

@(private = "file")
value_index :: proc(vs: []rules.Value, scratch: runtime.Allocator) -> (index: map[u64][dynamic]rules.Value) {
	index = make(map[u64][dynamic]rules.Value, len(vs), scratch)
	for v in vs {
		index_add(&index, v, scratch)
	}
	return
}

// Adds `v` to `index`, or says an equal value is there already.
@(private = "file")
index_add :: proc(index: ^map[u64][dynamic]rules.Value, v: rules.Value, scratch: runtime.Allocator) -> bool {
	h, _ := rules.value_hash(v, .Last, scratch)
	same := index[h]
	for x in same {
		if eq, err := rules.value_equal(x, v, .Last, scratch); err == nil && eq { return false }
	}
	if same == nil { same = make([dynamic]rules.Value, scratch) }
	append(&same, v)
	index[h] = same
	return true
}

@(private = "file")
has_value :: proc(index: map[u64][dynamic]rules.Value, v: rules.Value, scratch: runtime.Allocator) -> bool {
	h, _ := rules.value_hash(v, .Last, scratch)
	for x in index[h] {
		if eq, err := rules.value_equal(x, v, .Last, scratch); err == nil && eq { return true }
	}
	return false
}

@(private = "file")
arms_changed :: proc(w: ^Walk, keyword: string, xs, ys: []rules.Node_Index, removed, added: Effect) {
	left := make([dynamic]rules.Node_Index, w.scratch)
	right := slice.clone_to_dynamic(ys, w.scratch)
	for x in xs {
		found := -1
		for y, i in right {
			if w.forward.exhausted { break }
			if same_node(&w.forward, x, y) { found = i; break }
		}
		if found >= 0 { ordered_remove(&right, found) } else { append(&left, x) }
	}
	for x, i in left {
		if i < len(right) {
			queue_step(w, nil, x, right[i], keyword)
		} else {
			emit(w, keyword, "arm", "", removed)
		}
	}
	for _ in len(left) ..< len(right) {
		emit(w, keyword, "", "arm", added)
	}
}

@(private = "file")
single_changed :: proc(w: ^Walk, keyword: string, x, y: Maybe(rules.Node_Index)) {
	if x == nil && y == nil { return }
	if x == nil || y == nil {
		effect := (.Narrows if x == nil else Effect.Widens) if keyword == "$ref" else Effect.Unknown
		emit(w, keyword, "" if x == nil else "set", "" if y == nil else "set", effect)
	} else if keyword == "$ref" {
		append(&w.ops, Walk_Op{kind = .Visit, x = x.?, y = y.?})
	} else if !same_node(&w.forward, x.?, y.?) {
		emit(w, keyword, "set", "set", .Unknown)
	}
}

@(private = "file")
array_changed :: proc(w: ^Walk, x, y: i32) {
	if x < 0 && y < 0 { return }
	a := &w.old.d.arrays[x] if x >= 0 else &EMPTY_ARRAY
	b := &w.new.d.arrays[y] if y >= 0 else &EMPTY_ARRAY
	for i in 0 ..< max(len(a.prefix), len(b.prefix)) {
		queue_step(w, tape.Index(i), a.prefix[i] if i < len(a.prefix) else a.items, b.prefix[i] if i < len(b.prefix) else b.items)
	}
	if a.items == rules.NONE || b.items == rules.NONE {
		if a.items != b.items {
			emit(w, "items", "any" if a.items == rules.NONE else "restricted", "any" if b.items == rules.NONE else "restricted", relation(w, nodes_or_none(a.items, w.scratch), nodes_or_none(b.items, w.scratch)))
		}
	} else {
		queue_step(w, tape.All{}, a.items, b.items)
	}
	if (a.contains == nil) != (b.contains == nil) {
		emit(w, "contains", "" if a.contains == nil else "set", "" if b.contains == nil else "set", .Narrows if a.contains == nil else .Widens)
	} else if a.contains != nil {
		if a.evaluates_contains != b.evaluates_contains {
			emit_values(w, "evaluatesContains", rules.Value(a.evaluates_contains), rules.Value(b.evaluates_contains), .Unknown)
		}
		queue_step(w, tape.All{}, a.contains.?, b.contains.?, "contains")
	}
	count_changed(w, "minContains", a.min_contains.? or_else 1, b.min_contains.? or_else 1)
	limit_changed(w, "maxContains", a.max_contains, b.max_contains)
	// SQL DDL keys are reported in full by `sql_ext_changed`; only skip when both sides carry `Sql_Table_Ext`.
	if len(a.keys) + len(b.keys) > 0 && !(desc_has_sql_ext(w.old.d) && desc_has_sql_ext(w.new.d)) {
		same_keys := len(a.keys) == len(b.keys)
		if same_keys {
			for ka, i in a.keys {
				if ka.primary != b.keys[i].primary || !slice.equal(ka.members, b.keys[i].members) {
					same_keys = false
					break
				}
			}
		}
		if !same_keys {
			ba, bb: [24]u8 = ---, ---
			effect := Effect.Unknown
			if len(a.keys) == 0 { effect = .Narrows } else if len(b.keys) == 0 { effect = .Widens }
			emit_numbers(w, "uniqueKeys", strconv.write_int(ba[:], i64(len(a.keys)), 10), strconv.write_int(bb[:], i64(len(b.keys)), 10), effect)
		}
	}
}

@(private = "file")
queue_object_members :: proc(w: ^Walk, x, y: i32, is_attr: bool) {
	a := &w.old.d.objects[x] if x >= 0 else &EMPTY_OBJECT
	b := &w.new.d.objects[y] if y >= 0 else &EMPTY_OBJECT
	in_a, aerr := member_names(a.members, w.scratch)
	in_b, berr := member_names(b.members, w.scratch)
	if aerr != nil || berr != nil { w.oom = true; return }
	shared_k: Walk_Op_Kind = .Attr_Shared if is_attr else .Object_Shared
	rem_k: Walk_Op_Kind = .Attr_Removed if is_attr else .Object_Removed
	add_k: Walk_Op_Kind = .Attr_Added if is_attr else .Object_Added
	for m, mi in a.members {
		if k := first_named(&in_b, m.name); k >= 0 {
			append(&w.ops, Walk_Op{kind = shared_k, x = rules.Node_Index(x), y = rules.Node_Index(y), idx = i32(mi), other = i32(k)})
		} else {
			append(&w.ops, Walk_Op{kind = rem_k, x = rules.Node_Index(x), y = rules.Node_Index(y), idx = i32(mi)})
		}
	}
	for n, ni in b.members {
		if first_named(&in_a, n.name) < 0 {
			append(&w.ops, Walk_Op{kind = add_k, x = rules.Node_Index(x), y = rules.Node_Index(y), idx = i32(ni)})
		}
	}
	queue_step(w, tape.All{}, a.additional, b.additional, "additionalAttributes" if is_attr else "additionalProperties")
}

@(private = "file")
object_changed :: proc(w: ^Walk, x, y: i32) {
	if x < 0 && y < 0 { return }
	queue_object_members(w, x, y, false)
	append(&w.ops, Walk_Op{kind = .Object_Tail, x = rules.Node_Index(x), y = rules.Node_Index(y)})
}

@(private = "file", cold)
attrs_changed :: #force_no_inline proc(w: ^Walk, x_ref, y_ref: i32) {
	if x_ref <= 0 && y_ref <= 0 { return }
	queue_object_members(w, x_ref - 1 if x_ref > 0 else i32(-1), y_ref - 1 if y_ref > 0 else i32(-1), true)
}

@(private = "file", cold)
xml_order_changed :: #force_no_inline proc(w: ^Walk, x, y: i32) {
	cm_a, has_a := rules.xml_content_model_for(w.old.d, x)
	cm_b, has_b := rules.xml_content_model_for(w.new.d, y)
	if !has_a && !has_b { return }
	if has_a && has_b && rules.xml_content_model_equal(&cm_a, &cm_b) { return }
	eff: Effect = .Unknown
	if !has_a {
		eff = .Narrows
	} else if !has_b {
		eff = .Widens
	} else {
		a_in_b := xml_cm_included(&cm_a, &cm_b, w.scratch)
		b_in_a := xml_cm_included(&cm_b, &cm_a, w.scratch)
		if a_in_b && b_in_a { return }
		if a_in_b { eff = .Widens } else if b_in_a { eff = .Narrows }
	}
	emit(w, "sequence", "ordered" if has_a else "", "ordered" if has_b else "", eff)
}
