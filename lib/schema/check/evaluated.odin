// Static evaluation analysis for `unevaluatedProperties` and `unevaluatedItems`.
package check

import "base:runtime"
import "core:slice"
import "stury:lib/base/regex"
import "stury:lib/schema/rules"

// Which elements and members of a value a node's subschemas evaluate when the node passes.
// `refs` keeps unconditional child `^Evaluates` edges (`$ref`, `$dynamicRef`, `allOf`) so cyclic `$ref`s
// never drop properties and are traversed safely with a visited set at runtime.
@(private)
Evaluates :: struct {
	all_items:   bool,
	items:       int,
	all_members: bool,
	names:       []string,
	patterns:    []^regex.Regex,
	refs:        []^Evaluates,
	inner:       []Inner,
	static:      ^Static_Eval, // set for the evaluations an `Inner` part takes, by `finish_static_evals`
}

// What `ev` and every `ev.refs` edge below it evaluate whatever the input is, with the `inner` parts only the input decides.
@(private)
Static_Eval :: struct {
	root:        ^Evaluates,
	all_items:   bool,
	all_members: bool,
	items:       int,
	names:       map[string]struct{},
	patterns:    []^regex.Regex,
	inner:       []Inner,
}

@(private)
Inner_Kind :: enum u8 {
	Any,
	One,
	If,
	Dependent,
	Contains,
}

@(private)
Inner :: struct {
	kind:         Inner_Kind,
	arms:         []i32, // record indices (for `.Any`, `.One`)
	test:         i32,   // for `.If`
	then:         i32,   // for `.If`
	other:        i32,   // for `.If`
	name:         string, // for `.Dependent`
	body:         i32,   // for `.Dependent`, `.Contains`
	min_contains: u64,   // for `.Contains`, annotated only when the contains bounds pass
	max_contains: u64,   // for `.Contains`
	evals:        []^Evaluates,
	test_eval:    ^Evaluates,
	then_eval:    ^Evaluates,
	other_eval:   ^Evaluates,
	body_eval:    ^Evaluates,
}

@(private)
Nothing :: enum u8 {
	Unknown,
	Checking,
	Yes,
	No,
}

@(private)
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
	if n.kinds != rules.EVERY_KIND || n.has_enum || n.const_of != nil || n.not != nil || len(n.one_of) > 0 || n.attributes > 0 {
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

@(private)
Static_Set :: struct {
	static:       bool,
	all_items:    bool,
	all_members:  bool,
	has_patterns: bool,
}

// Walks the `$ref` and `allOf` closure of `node` on an explicit stack held in `scratch` and freed on return. A node
// whose own walk settled stands in for its closure. Reaching a node not yet settled indicates a `$ref`/`allOf` cycle
// and marks the closure non-static so mutual `unevaluated*` nodes never strip one another.
@(private = "file")
probe_static :: proc(b: ^Builder, d: ^rules.Description, node: rules.Node_Index, settled: []bool, scratch: runtime.Allocator) -> (out: Static_Set) {
	out.static = true
	seen := make(map[rules.Node_Index]bool, 16, scratch)
	stack := make([dynamic]rules.Node_Index, scratch)
	defer delete(seen)
	defer delete(stack)
	if _, err := append(&stack, node); err != nil {
		refuse_plan(b, .No_Memory)
		return
	}
	for len(stack) > 0 {
		at := pop(&stack)
		if at == rules.NONE || at in seen { continue }
		if _, err := map_insert(&seen, at, true); err != nil {
			refuse_plan(b, .No_Memory)
			return
		}
		if at != node && !settled[at] {
			out.static = false
			return
		}
		if known, done := b.closure_sets[at]; done && at != node {
			out.static &&= known.static
			out.all_items ||= known.all_items
			out.all_members ||= known.all_members
			out.has_patterns ||= known.has_patterns
			if !out.static { return }
			continue
		}
		n := &d.nodes[at]
		if len(n.any_of) > 0 || len(n.one_of) > 0 || n.cond.test != nil || n.dynamic_ref != nil {
			out.static = false
			return
		}
		if n.array >= 0 {
			a := &d.arrays[n.array]
			if a.contains != nil && a.evaluates_contains {
				out.static = false
				return
			}
			if a.items != rules.NONE { out.all_items = true }
		}
		if n.object >= 0 {
			o := &d.objects[n.object]
			for dep in o.dependents {
				if dep.node != nil {
					out.static = false
					return
				}
			}
			if len(o.patterns) > 0 { out.has_patterns = true }
			if o.additional != rules.NONE { out.all_members = true }
		}
		if n.unevaluated_items != nil { out.all_items = true }
		if n.unevaluated_properties != nil { out.all_members = true }
		if r, has := n.ref.?; has && !push_checked(b, &stack, r) { return }
		if _, err := append(&stack, ..n.all_of); err != nil {
			refuse_plan(b, .No_Memory)
			return
		}
	}
	return
}

// Every node after the nodes its `$ref` and `allOf` reach, cycles cut where they close, so a walk from a node meets the
// answers of the nodes below it.
@(private)
reached_first :: proc(b: ^Builder, d: ^rules.Description, scratch: runtime.Allocator) -> []rules.Node_Index {
	Frame :: struct {
		node: rules.Node_Index,
		next: int,
	}
	order, oerr := make([dynamic]rules.Node_Index, 0, len(d.nodes), scratch)
	visited, verr := make([]bool, len(d.nodes), scratch)
	stack := make([dynamic]Frame, scratch)
	if oerr != nil || verr != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	for root in 0 ..< len(d.nodes) {
		if visited[root] { continue }
		visited[root] = true
		if !push_checked(b, &stack, Frame{node = rules.Node_Index(root)}) { return nil }
		for len(stack) > 0 {
			top := &stack[len(stack) - 1]
			n := &d.nodes[top.node]
			// Edge 0 is the `$ref`, the rest are the `allOf` conjuncts.
			child := rules.NONE
			for child == rules.NONE && top.next <= len(n.all_of) {
				if top.next == 0 {
					child = n.ref.? or_else rules.NONE
				} else {
					child = n.all_of[top.next - 1]
				}
				top.next += 1
				if child != rules.NONE && visited[child] { child = rules.NONE }
			}
			if child == rules.NONE {
				append(&order, top.node)
				pop(&stack)
			} else {
				visited[child] = true
				if !push_checked(b, &stack, Frame{node = child}) { return nil }
			}
		}
	}
	return order[:]
}

// Keeps what a walk from `node` found, with the `unevaluated*` keywords of `node` itself, for the nodes that reach it.
@(private = "file")
remember_closure :: proc(b: ^Builder, node: rules.Node_Index, found: Static_Set, n: ^rules.Node) {
	closure := found
	closure.all_items ||= n.unevaluated_items != nil
	closure.all_members ||= n.unevaluated_properties != nil
	put_checked(b, &b.closure_sets, node, closure)
}

// Rewrites `unevaluatedProperties` / `unevaluatedItems` directly into `additionalProperties` / `items` when all
// evaluated members/items of `node` are statically known.
@(private)
settle_unevaluated :: proc(b: ^Builder, d: ^rules.Description, node: rules.Node_Index, settled: []bool, scratch: runtime.Allocator) {
	n := &d.nodes[node]
	if up, has := n.unevaluated_properties.?; has {
		n.unevaluated_properties = nil
		st := probe_static(b, d, node, settled, scratch)
		n.unevaluated_properties = up
		remember_closure(b, node, st, n)
		if st.static {
			if st.all_members {
				n.unevaluated_properties = nil
			} else if !st.has_patterns && len(n.all_of) == 0 && n.ref == nil {
				if n.object < 0 || (d.objects[n.object].additional == rules.NONE && len(d.objects[n.object].patterns) == 0) {
					// Clone a fresh Object entry so sibling nodes sharing `n.object` are never mutated.
					cp := d.objects[n.object] if n.object >= 0 else rules.Object{keys = rules.NONE}
					cp.additional = up
					idx := i32(len(d.objects))
					if !push_checked(b, &d.objects, cp) || !put_checked(b, &b.unevaluated, [2]i32{0, idx}, true) { return }
					n.object = idx
					n.unevaluated_properties = nil
				}
			}
		}
	}
	if ui, has := n.unevaluated_items.?; has {
		n.unevaluated_items = nil
		st := probe_static(b, d, node, settled, scratch)
		n.unevaluated_items = ui
		remember_closure(b, node, st, n)
		if st.static {
			if st.all_items {
				n.unevaluated_items = nil
			} else if len(n.all_of) == 0 && n.ref == nil {
				if n.array < 0 || d.arrays[n.array].items == rules.NONE {
					// Clone a fresh Array entry so sibling nodes sharing `n.array` are never mutated.
					cp := d.arrays[n.array] if n.array >= 0 else rules.Array{}
					cp.items = ui
					idx := i32(len(d.arrays))
					if !push_checked(b, &d.arrays, cp) || !put_checked(b, &b.unevaluated, [2]i32{1, idx}, true) { return }
					n.array = idx
					n.unevaluated_items = nil
				}
			}
		}
	}
}

@(private)
Eval_Work :: struct {
	ev:              ^Evaluates,
	node:            rules.Node_Index,
	scope:           i32,
	skip_own_uneval: bool,
}

@(private = "file")
queue_eval :: proc(b: ^Builder, arena: runtime.Allocator, queue: ^[dynamic]Eval_Work, node: rules.Node_Index, scope: i32, skip_own_uneval := false) -> ^Evaluates {
	if node == rules.NONE { return nil }
	key := block_key(typeid_of(Evaluates), i32(node) * 2 + (1 if skip_own_uneval else 0), scope)
	if cached, ok := b.evaluated[key]; ok { return cached }
	ev, err := new(Evaluates, arena)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	if !put_checked(b, &b.evaluated, key, ev) { return nil }
	if !push_checked(b, queue, Eval_Work{ev = ev, node = node, scope = scope, skip_own_uneval = skip_own_uneval}) { return nil }
	return ev
}

// Builds the runtime `Evaluates` descriptor for `node` in the current dynamic scope using an explicit worklist.
// Keeps child `^Evaluates` edges in `ev.refs` so cyclic `$ref`s never lose evaluations,
// and distinguishes `skip_own_uneval` cache keys so sibling `unevaluated*` never alias.
@(private)
evaluates :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, node: rules.Node_Index, skip_own_uneval := false) -> ^Evaluates {
	if node == rules.NONE { return nil }
	base := len(b.eval_queue)
	defer resize(&b.eval_queue, base)

	root := queue_eval(b, arena, &b.eval_queue, node, b.scope, skip_own_uneval)
	if len(b.eval_queue) == base { return root }

	saved_scope := b.scope
	defer b.scope = saved_scope
	for head := base; head < len(b.eval_queue) && b.err.kind == .None; head += 1 {
		w := b.eval_queue[head]
		b.scope = w.scope
		names := make([dynamic]string, b.tables)
		patterns := make([dynamic]^regex.Regex, b.tables)
		refs := make([dynamic]^Evaluates, b.tables)
		inners := make([dynamic]Inner, b.tables)
		collect_evaluates(b, d, arena, w.node, w.skip_own_uneval, w.ev, &names, &patterns, &refs, &inners, &b.eval_queue)
		w.ev.names, w.ev.patterns, w.ev.refs, w.ev.inner = clone_slice(b, names[:], arena), clone_slice(b, patterns[:], arena), clone_slice(b, refs[:], arena), clone_slice(b, inners[:], arena)
	}
	return root
}

// Registers the `Static_Eval` of `root`. `finish_static_evals` fills it once every `Evaluates` is complete.
@(private)
static_evaluates :: proc(b: ^Builder, arena: runtime.Allocator, root: ^Evaluates) -> ^Static_Eval {
	s, err := new(Static_Eval, arena)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	s.root = root
	push_checked(b, &b.statics, s)
	return s
}

// Merges each registered root and its unconditional `refs` closure, registering in turn the evaluations each merged
// `Inner` part takes.
@(private)
finish_static_evals :: proc(b: ^Builder) {
	seen := make(map[^Evaluates]struct{}, b.tables)
	pending := make([dynamic]^Evaluates, b.tables)
	for i := 0; i < len(b.statics); i += 1 {
		s := b.statics[i]
		clear(&seen)
		s.names = make(map[string]struct{}, b.arena)
		patterns := make([dynamic]^regex.Regex, b.tables)
		inners := make([dynamic]Inner, b.tables)
		push_checked(b, &pending, s.root)
		for len(pending) > 0 {
			ev := pop(&pending)
			if ev == nil || ev in seen || !put_checked(b, &seen, ev, struct{}{}) { continue }
			s.all_items ||= ev.all_items
			s.all_members ||= ev.all_members
			s.items = max(s.items, ev.items)
			for nm in ev.names { put_checked(b, &s.names, nm, struct{}{}) }
			for pat in ev.patterns { push_checked(b, &patterns, pat) }
			for inn in ev.inner { push_checked(b, &inners, inn) }
			for sub in ev.refs { push_checked(b, &pending, sub) }
		}
		s.patterns, s.inner = clone_slice(b, patterns[:], b.arena), clone_slice(b, inners[:], b.arena)
		for inn in s.inner {
			for ev in inn.evals { register_inner_static(b, ev) }
			for ev in ([4]^Evaluates{inn.test_eval, inn.then_eval, inn.other_eval, inn.body_eval}) { register_inner_static(b, ev) }
		}
	}
}

@(private = "file")
register_inner_static :: proc(b: ^Builder, ev: ^Evaluates) {
	if ev != nil && ev.static == nil { ev.static = static_evaluates(b, b.arena, ev) }
}

@(private = "file")
collect_evaluates :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, node: rules.Node_Index, skip_own_uneval: bool, ev: ^Evaluates, names: ^[dynamic]string, patterns: ^[dynamic]^regex.Regex, refs: ^[dynamic]^Evaluates, inners: ^[dynamic]Inner, queue: ^[dynamic]Eval_Work) {
	push_scoped_ref :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, target: rules.Node_Index, refs: ^[dynamic]^Evaluates, queue: ^[dynamic]Eval_Work) {
		saved := b.scope
		enter_scope(b, d, arena, target)
		sub := queue_eval(b, arena, queue, target, b.scope)
		b.scope = saved
		if sub != nil { push_checked(b, refs, sub) }
	}
	push_arms :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, kind: Inner_Kind, nodes: []rules.Node_Index, inners: ^[dynamic]Inner, queue: ^[dynamic]Eval_Work) {
		if len(nodes) == 0 { return }
		arms, aerr := make([]i32, len(nodes), arena)
		evals, eerr := make([]^Evaluates, len(nodes), arena)
		if aerr != nil || eerr != nil {
			refuse_plan(b, .No_Memory)
			return
		}
		for a, i in nodes {
			arms[i] = arm_record(b, d, arena, a, nil)
			evals[i] = queue_eval(b, arena, queue, a, b.scope)
		}
		push_checked(b, inners, Inner{kind = kind, arms = arms, evals = evals})
	}

	if node == rules.NONE { return }
	n := &d.nodes[node]
	if n.array >= 0 {
		a := &d.arrays[n.array]
		ev.items = max(ev.items, len(a.prefix))
		if a.items != rules.NONE { ev.all_items = true }
		if c, has := a.contains.?; has && a.evaluates_contains {
			push_checked(b, inners, Inner{
				kind = .Contains,
				body = arm_record(b, d, arena, c, nil),
				min_contains = a.min_contains.? or_else 1,
				max_contains = a.max_contains.? or_else max(u64),
			})
		}
	}
	if n.object >= 0 {
		o := &d.objects[n.object]
		for m in o.members {
			if !m.only_required { push_checked(b, names, clone_str(b, arena, m.name)) }
		}
		for p in o.patterns {
			re, rerr := rules.program_of(&b.programs, p.expression, arena, b.tables, automaton = false)
			if rerr.kind != .None {
				refuse_plan(b, .No_Memory if rerr.kind == .Memory else .Unsupported, "patternProperties")
				return
			}
			if !slice.contains(patterns[:], re) { push_checked(b, patterns, re) }
		}
		if o.additional != rules.NONE { ev.all_members = true }
		for dep in o.dependents {
			if dn, has := dep.node.?; has {
				push_checked(b, inners, Inner{
					kind = .Dependent,
					name = clone_str(b, arena, dep.name),
					body = arm_record(b, d, arena, dn, nil),
					body_eval = queue_eval(b, arena, queue, dn, b.scope),
				})
			}
		}
	}
	if !skip_own_uneval {
		ev.all_items ||= n.unevaluated_items != nil
		ev.all_members ||= n.unevaluated_properties != nil
	}
	if r, has := n.ref.?; has { push_scoped_ref(b, d, arena, r, refs, queue) }
	if dr, has := n.dynamic_ref.?; has { push_scoped_ref(b, d, arena, dynamic_target(b, d, n, dr), refs, queue) }
	for a in n.all_of {
		if sub := queue_eval(b, arena, queue, a, b.scope); sub != nil { push_checked(b, refs, sub) }
	}
	push_arms(b, d, arena, .Any, n.any_of, inners, queue)
	push_arms(b, d, arena, .One, n.one_of, inners, queue)
	if test, has := n.cond.test.?; has {
		inn := Inner{kind = .If, test = arm_record(b, d, arena, test, nil), then = -1, other = -1, test_eval = queue_eval(b, arena, queue, test, b.scope)}
		if th, has_th := n.cond.then.?; has_th {
			inn.then = arm_record(b, d, arena, th, nil)
			inn.then_eval = queue_eval(b, arena, queue, th, b.scope)
		}
		if ot, has_ot := n.cond.other.?; has_ot {
			inn.other = arm_record(b, d, arena, ot, nil)
			inn.other_eval = queue_eval(b, arena, queue, ot, b.scope)
		}
		push_checked(b, inners, inn)
	}
}
