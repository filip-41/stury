// Reference/scope resolution, leaf compilation/deduplication, kind acceptance, and triviality analysis for `compile`.
package check

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/schema/rules"

// Brent's cycle detection over a walk whose next state follows from the current one: `repeats` is true once a state
// comes round again, within about twice the walk's length, with no allocation.
@(private)
Walk_Cycle :: struct {
	mark:  u64,
	power: int,
	since: int,
}

@(private)
repeats :: proc "contextless" (c: ^Walk_Cycle, state: u64) -> bool {
	if c.power == 0 {
		c^ = {mark = state, power = 1}
		return false
	}
	if state == c.mark { return true }
	c.since += 1
	if c.since == c.power { c^ = {mark = state, power = 2 * c.power} }
	return false
}

@(private = "file")
dynamic_ref_only :: proc "contextless" (n: ^rules.Node) -> bool {
	return n.dynamic_ref != nil && n.ref == nil && n.kinds == rules.EVERY_KIND && n.rules == {} && n.array < 0 && n.object < 0 && n.attributes == 0 && !n.has_enum && n.const_of == nil && len(n.any_of) == 0 && len(n.all_of) == 0 && len(n.one_of) == 0 && n.not == nil && n.cond == {} && n.unevaluated_items == nil && n.unevaluated_properties == nil
}

// Follows pure `$ref` and `$dynamicRef`/`$recursiveRef` chains while updating `b.scope`. Returns `NONE` on a cycle.
@(private)
resolve_end :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, use: rules.Node_Index, step_words: ^[dynamic]string = nil) -> rules.Node_Index {
	if use == rules.NONE { return rules.NONE }
	cur := use
	walk: Walk_Cycle
	for cur != rules.NONE && int(cur) < len(d.nodes) {
		enter_scope(b, d, arena, cur)
		if repeats(&walk, u64(u32(cur)) | (u64(b.scope) << 32)) { return rules.NONE }
		n := &d.nodes[cur]
		if rules.ref_only(n) {
			if step_words != nil && !push_checked(b, step_words, rules.ref_keyword(n)) { return rules.NONE }
			cur = n.ref.?
			continue
		}
		if dynamic_ref_only(n) {
			if step_words != nil && !push_checked(b, step_words, rules.dynamic_keyword(n)) { return rules.NONE }
			cur = dynamic_target(b, d, n, n.dynamic_ref.?)
			continue
		}
		return cur
	}
	return rules.NONE
}

@(private)
resolve_end_ro :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, use: rules.Node_Index) -> rules.Node_Index {
	saved := b.scope
	defer b.scope = saved
	return resolve_end(b, d, arena, use)
}

// Moves `b.scope` into the scope a node of `node`'s resource opens: the resource's anchors that no enclosing scope binds
// yet bind in a scope of their own.
@(private)
enter_scope :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, node: rules.Node_Index) {
	if node == rules.NONE || len(d.anchors) == 0 { return }
	if len(b.scopes) == 0 && !push_checked(b, &b.scopes, Scope{resource = rules.NONE}) { return }
	if len(b.anchor_nodes) == 0 && !index_anchors(b, d) { return }
	resource := d.nodes[node].resource
	if b.scope > 0 && b.scopes[b.scope].resource == resource { return }
	key := [2]i32{b.scope, i32(resource)}
	if entered, known := b.entered[key]; known {
		b.scope = entered
		return
	}
	fresh := false
	for x in d.anchors {
		if x.resource == resource && !scope_bound(b, x.name) {
			fresh = true
			break
		}
	}
	if fresh {
		at := -1
		for x, i in b.scopes {
			if x.outer == b.scope && x.resource == resource {
				at = i
				break
			}
		}
		if at < 0 {
			if !push_checked(b, &b.scopes, Scope{b.scope, resource}) { return }
			at = len(b.scopes) - 1
		}
		if !put_checked(b, &b.entered, key, i32(at)) { return }
		b.scope = i32(at)
	} else {
		put_checked(b, &b.entered, key, b.scope)
	}
}

@(private = "file")
index_anchors :: proc(b: ^Builder, d: ^rules.Description) -> bool {
	for x in d.anchors {
		if !put_checked(b, &b.anchor_nodes, Anchor_Key{x.name, x.resource}, x.node) { return false }
		if x.node not_in b.anchor_names && !put_checked(b, &b.anchor_names, x.node, x.name) { return false }
	}
	return true
}

@(private = "file")
scope_bound :: proc(b: ^Builder, name: string) -> bool {
	for at := b.scope; at != 0; at = b.scopes[at].outer {
		if (Anchor_Key{name, b.scopes[at].resource}) in b.anchor_nodes { return true }
	}
	return false
}

@(private)
dynamic_target :: proc(b: ^Builder, d: ^rules.Description, n: ^rules.Node, node: rules.Node_Index) -> rules.Node_Index {
	name, named := b.anchor_names[node]
	named &&= .Dynamic_Static not_in n.spelled
	target := node
	for at := b.scope; named && at != 0; at = b.scopes[at].outer {
		if found, ok := b.anchor_nodes[(Anchor_Key{name, b.scopes[at].resource})]; ok { target = found }
	}
	return target
}

@(private)
Node_Leaf :: struct {
	node:  rules.Node_Index,
	strip: bool,
}

// The leaf of `node`, without the `enum` and `const` an arm judges when `strip` and the node has them. A
// leaf depends on the node and the strip alone, so each is built once.
@(private)
node_leaf :: proc(b: ^Builder, d: ^rules.Description, node: rules.Node_Index, arena: runtime.Allocator, strip := false) -> i32 {
	n := &d.nodes[node]
	at := Node_Leaf{node, strip && arm_operands(n)}
	if leaf, seen := b.node_leaves[at]; seen { return leaf }
	judged := n^
	if at.strip { judged.has_enum, judged.enum_of, judged.const_of = false, nil, nil }
	xinfo, has_xinfo := extract_xml_info(b, d, rules.NONE, node)
	leaf := checked_leaf_with_xml(b, &judged, arena, xinfo, has_xinfo)
	if b.err.kind != .None { return 0 }
	put_checked(b, &b.node_leaves, at, leaf)
	return leaf
}

@(private)
checked_leaf :: proc(b: ^Builder, n: ^rules.Node, arena: runtime.Allocator) -> i32 {
	return checked_leaf_with_xml(b, n, arena, {}, false)
}

@(private = "file")
checked_leaf_with_xml :: proc(b: ^Builder, n: ^rules.Node, arena: runtime.Allocator, xinfo: Xml_Rec_Info, has_xinfo: bool) -> i32 {
	l, refused, oom := rules.leaf_of(n, allocator = arena, programs = &b.programs, scratch = b.tables, automaton = false)
	if refused != "" || oom != nil {
		refuse_plan(b, .No_Memory if oom != nil else .Unsupported, refused)
		return 0
	}
	has_xml_key := has_xinfo || b.is_xml_ext
	if rules.trivial(&l) && !has_xml_key { return 0 }
	if !leaf_bytes(&b.leaf_key, l, xinfo, has_xml_key) {
		refuse_plan(b, .No_Memory)
		return 0
	}
	if at, seen := b.leaf_index[string(b.leaf_key[:])]; seen { return at }
	key, kerr := strings.clone(string(b.leaf_key[:]), b.tables)
	if kerr != nil {
		refuse_plan(b, .No_Memory)
		return 0
	}
	if !push_checked(b, &b.leaves, l) { return 0 }
	leaf_id := i32(len(b.leaves))
	if has_xinfo {
		if !put_checked(b, &b.xml_leaf_info, leaf_id - 1, xinfo) { return 0 }
	}
	if !put_checked(b, &b.leaf_index, key, leaf_id) { return 0 }
	return leaf_id
}

// Writes into `out` the bytes that tell leaves apart: each field judging reads, a bound or divisor only when set, and
// each text after its length. Equal bytes are equal leaves. A leaf's pattern is the program `Builder.programs` keeps
// for its expression, so equal patterns are one pointer.
@(private = "file")
leaf_bytes :: proc(out: ^[dynamic]u8, l: rules.Leaf, xinfo: Xml_Rec_Info, has_xml_key: bool) -> bool {
	put :: proc(out: ^[dynamic]u8, v: $T) -> bool {
		v := v
		_, err := append(out, ..mem.ptr_to_bytes(&v))
		return err == nil
	}
	text :: proc(out: ^[dynamic]u8, t: string) -> bool {
		if !put(out, len(t)) { return false }
		_, err := append(out, t)
		return err == nil
	}
	decimal :: proc(out: ^[dynamic]u8, d: rules.Decimal) -> bool {
		return put(out, d.point) && put(out, [2]bool{d.neg, d.wide_neg}) && text(out, d.head) && text(out, d.tail) && text(out, d.wide)
	}
	bound :: proc(out: ^[dynamic]u8, b: rules.Bound) -> bool {
		if !b.set { return put(out, false) }
		return put(out, [3]bool{b.set, b.exclusive, b.whole}) && put(out, b.int) && decimal(out, b.exact)
	}
	clear(out)
	ok := put(out, l.flags) && put(out, [2]rules.Kinds{l.kinds, l.plain})
	ok = ok && put(out, l.formats) && put(out, l.pattern) && put(out, [6]u64{l.min_length, l.max_length, l.min_items, l.max_items, l.min_members, l.max_members})
	ok = ok && bound(out, l.minimum) && bound(out, l.maximum) && put(out, l.multiple_of.set)
	if ok && l.multiple_of.set { ok = put(out, l.multiple_of.whole) && decimal(out, l.multiple_of.exact) }
	for k in l.enum_keys {
		ok = ok && text(out, k)
	}
	if has_xml_key {
		ok = ok && put(out, xinfo)
	}
	return ok
}

@(private)
unique_kind_arm :: proc(p: ^Plan, arms: []i32, kind: rules.Kind, memo: []u8) -> i32 {
	hits := 0
	which := i32(-1)
	for arm in arms {
		if record_accepts_kind(p, arm, kind, 0, memo) {
			hits += 1
			which = arm
			if hits > 1 { return 0 }
		}
	}
	return -1 if hits == 0 else which + 1
}

// Whether a value of `kind` (`.Object` or `.Array` with a `memo`) can pass the record. Answers true when unsure. A `memo`
// of 2 bytes per record spares the walk of a record already judged, and a record met again while judged answers true.
@(private)
record_accepts_kind :: proc(p: ^Plan, rec_idx: i32, kind: rules.Kind, depth: int, memo: []u8 = nil) -> bool {
	if depth >= 8 || rec_idx < 0 || int(rec_idx) >= len(p.records) { return true }
	slot := 2 * int(rec_idx) + int(kind == .Array)
	if memo != nil {
		if memo[slot] != 0 { return memo[slot] != 3 }
		memo[slot] = 1
	}
	accepts := accepts_kind(p, rec_idx, kind, depth, memo)
	if memo != nil { memo[slot] = 2 if accepts else 3 }
	return accepts
}

@(private = "file")
accepts_kind :: proc(p: ^Plan, rec_idx: i32, kind: rules.Kind, depth: int, memo: []u8) -> bool {
	r := &p.records[rec_idx]
	if .Held not_in r.flags { return kind in r.leaf_kinds }
	u := &p.uses[rec_idx]
	if u.verdict_rec > 0 { return record_accepts_kind(p, u.verdict_rec - 1, kind, depth + 1, memo) }
	for &ap in u.applies {
		#partial switch ap.kind {
		case .Own, .Ref:
			if !record_accepts_kind(p, ap.record, kind, depth + 1, memo) { return false }
		case .All:
			for arm in ap.arms {
				if !record_accepts_kind(p, arm, kind, depth + 1, memo) { return false }
			}
		case .Any, .One:
			any_ok := false
			for arm in ap.arms {
				if record_accepts_kind(p, arm, kind, depth + 1, memo) {
					any_ok = true
					break
				}
			}
			if !any_ok { return false }
		}
	}
	return true
}

@(private)
Nothing :: enum u8 {
	Unknown,
	Checking,
	Yes,
	No,
}

@(private = "file")
Nothing_Stage :: enum u8 {
	Array_Items,
	Array_Prefix,
	Obj_Additional,
	Obj_Keys,
	Obj_Members,
	Obj_Patterns,
	Obj_Dependents,
	Ref,
	Dynamic_Ref,
	All_Of,
	Any_Of,
	Cond_Then,
	Cond_Other,
	Uneval_Items,
	Uneval_Props,
	Done,
}

@(private)
Nothing_Frame :: struct {
	node:        rules.Node_Index,
	scope:       i32,
	saved_scope: i32,
	stage:       Nothing_Stage,
	idx:         int,
}

@(private = "file")
local_judges_nothing :: proc "contextless" (d: ^rules.Description, node: rules.Node_Index) -> (ok: bool, has_children: bool) {
	n := &d.nodes[node]
	_, is_xml := d.ext.(rules.Xml_Schema_Ext)
	if is_xml || n.kinds != rules.EVERY_KIND || n.xsd_calendar || n.xsd_decimal || n.xsd_nillable || n.xml_id_role != .None || n.xsd_type_flags != {} || n.xsd_builtin != 0 || n.has_enum || n.const_of != nil || n.not != nil || len(n.one_of) > 0 || n.attributes > 0 {
		return false, false
	}
	r := n.rules
	if r.minimum != "" || r.maximum != "" || r.multiple_of != "" || r.pattern != "" || (r.assert_format && rules.format_of(r.format) != .None) || r.unique || r.min_length > 0 || r.max_length != nil || r.min_items > 0 || r.max_items != nil || r.min_members > 0 || r.max_members != nil {
		return false, false
	}
	if n.array >= 0 {
		a := &d.arrays[n.array]
		if a.contains != nil || len(a.keys) > 0 { return false, false }
		if a.items != rules.NONE || len(a.prefix) > 0 { has_children = true }
	}
	if n.object >= 0 {
		o := &d.objects[n.object]
		if o.additional != rules.NONE || o.keys != rules.NONE { has_children = true }
		for m in o.members {
			if m.required { return false, false }
			if m.node != rules.NONE { has_children = true }
		}
		for p in o.patterns {
			if p.node != rules.NONE { has_children = true }
		}
		for dep in o.dependents {
			if len(dep.required) > 0 { return false, false }
			if dn, has := dep.node.?; has && dn != rules.NONE { has_children = true }
		}
	}
	if rn, has := n.ref.?; has && rn != rules.NONE { has_children = true }
	if n.dynamic_ref != nil { has_children = true }
	if len(n.all_of) > 0 || len(n.any_of) > 0 { has_children = true }
	if n.cond.test != nil && (n.cond.then != nil || n.cond.other != nil) { has_children = true }
	if n.unevaluated_items != nil || n.unevaluated_properties != nil { has_children = true }
	return true, has_children
}

// Whether `node` accepts every value without restriction in the current dynamic scope.
@(private)
judges_nothing :: proc(b: ^Builder, d: ^rules.Description, node: rules.Node_Index) -> bool {
	if node == rules.NONE { return true }
	saved_root_scope := b.scope
	defer b.scope = saved_root_scope

	enter_scope(b, d, b.arena, node)
	if b.err.kind != .None { return false }
	root_key := [2]i32{i32(node), b.scope}
	if state, seen := b.nothing[root_key]; seen { return state == .Yes }
	lok, has_children := local_judges_nothing(d, node)
	if !lok {
		put_checked(b, &b.nothing, root_key, .No)
		return false
	}
	if !has_children {
		put_checked(b, &b.nothing, root_key, .Yes)
		return true
	}

	stack := &b.nothing_stack
	clear(stack)
	if !put_checked(b, &b.nothing, root_key, .Checking) { return false }
	if !push_checked(b, stack, Nothing_Frame{node = node, scope = b.scope, saved_scope = saved_root_scope}) {
		b.nothing[root_key] = .No
		return false
	}

	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		b.scope = f.scope
		n := &d.nodes[f.node]

		child := rules.NONE
		in_any := false
		next_child: for f.stage != .Done && child == rules.NONE {
			switch f.stage {
			case .Array_Items:
				f.stage = .Array_Prefix
				if n.array >= 0 { child = d.arrays[n.array].items }
			case .Array_Prefix:
				if n.array >= 0 && f.idx < len(d.arrays[n.array].prefix) {
					child = d.arrays[n.array].prefix[f.idx]
					f.idx += 1
				} else {
					f.stage, f.idx = .Obj_Additional, 0
				}
			case .Obj_Additional:
				f.stage = .Obj_Keys
				if n.object >= 0 { child = d.objects[n.object].additional }
			case .Obj_Keys:
				f.stage = .Obj_Members
				if n.object >= 0 { child = d.objects[n.object].keys }
			case .Obj_Members:
				if n.object >= 0 && f.idx < len(d.objects[n.object].members) {
					child = d.objects[n.object].members[f.idx].node
					f.idx += 1
				} else {
					f.stage, f.idx = .Obj_Patterns, 0
				}
			case .Obj_Patterns:
				if n.object >= 0 && f.idx < len(d.objects[n.object].patterns) {
					child = d.objects[n.object].patterns[f.idx].node
					f.idx += 1
				} else {
					f.stage, f.idx = .Obj_Dependents, 0
				}
			case .Obj_Dependents:
				if n.object >= 0 && f.idx < len(d.objects[n.object].dependents) {
					dep := d.objects[n.object].dependents[f.idx]
					f.idx += 1
					if dn, has := dep.node.?; has { child = dn }
				} else {
					f.stage, f.idx = .Ref, 0
				}
			case .Ref:
				f.stage = .Dynamic_Ref
				if rn, has := n.ref.?; has { child = rn }
			case .Dynamic_Ref:
				f.stage = .All_Of
				if dr, has := n.dynamic_ref.?; has { child = dynamic_target(b, d, n, dr) }
			case .All_Of:
				if f.idx < len(n.all_of) {
					child = n.all_of[f.idx]
					f.idx += 1
				} else {
					f.stage, f.idx = .Any_Of, 0
				}
			case .Any_Of:
				if len(n.any_of) == 0 {
					f.stage = .Cond_Then
				} else if f.idx < len(n.any_of) {
					child = n.any_of[f.idx]
					f.idx += 1
					in_any = true
					if child == rules.NONE {
						f.stage, f.idx = .Cond_Then, 0
						in_any = false
					}
				} else {
					break next_child
				}
			case .Cond_Then:
				f.stage = .Cond_Other
				if n.cond.test != nil {
					if th, has := n.cond.then.?; has { child = th }
				}
			case .Cond_Other:
				f.stage = .Uneval_Items
				if n.cond.test != nil {
					if ot, has := n.cond.other.?; has { child = ot }
				}
			case .Uneval_Items:
				f.stage = .Uneval_Props
				if ui, has := n.unevaluated_items.?; has { child = ui }
			case .Uneval_Props:
				f.stage = .Done
				if up, has := n.unevaluated_properties.?; has { child = up }
			case .Done:
			}
		}

		res := false
		finished := false
		if child != rules.NONE {
			enter_scope(b, d, b.arena, child)
			if b.err.kind != .None { return false }
			child_scope := b.scope
			child_key := [2]i32{i32(child), child_scope}
			if state, seen := b.nothing[child_key]; seen {
				res = state == .Yes
			} else if c_ok, c_has := local_judges_nothing(d, child); !c_ok {
				if !put_checked(b, &b.nothing, child_key, .No) { return false }
				res = false
			} else if !c_has {
				if !put_checked(b, &b.nothing, child_key, .Yes) { return false }
				res = true
			} else {
				if !put_checked(b, &b.nothing, child_key, .Checking) { return false }
				if !push_checked(b, stack, Nothing_Frame{node = child, scope = child_scope, saved_scope = f.scope}) {
					b.nothing[child_key] = .No
					return false
				}
				continue
			}
			if in_any {
				if res { f.stage, f.idx = .Cond_Then, 0 }
				continue
			}
			if res { continue }
			finished, res = true, false
		} else if f.stage == .Any_Of {
			finished, res = true, false
		} else {
			finished, res = true, true
		}

		for finished {
			done := pop(stack)
			b.nothing[{i32(done.node), done.scope}] = .Yes if res else .No
			b.scope = done.saved_scope
			if len(stack) == 0 { return res }
			parent := &stack[len(stack) - 1]
			if parent.stage == .Any_Of {
				if res { parent.stage, parent.idx = .Cond_Then, 0 }
				finished = false
			} else if res {
				finished = false
			} else {
				res = false
			}
		}
	}
	return false
}
