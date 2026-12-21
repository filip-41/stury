// Static evaluation analysis and runtime annotation gathering for `unevaluatedProperties` and `unevaluatedItems`.
package check

import "base:runtime"
import "core:slice"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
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

@(private = "file")
Inner_Kind :: enum u8 {
	Any,
	One,
	If,
	Dependent,
	Contains,
}

@(private = "file")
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
probe_static :: proc(b: ^Builder, d: ^rules.Description, node: rules.Node_Index, settled: []bool, seen: ^map[rules.Node_Index]bool, stack: ^[dynamic]rules.Node_Index) -> (out: Static_Set) {
	out.static = true
	clear(seen)
	clear(stack)
	if _, err := append(stack, node); err != nil {
		refuse_plan(b, .No_Memory)
		return
	}
	for len(stack) > 0 {
		at := pop(stack)
		if at == rules.NONE || at in seen^ { continue }
		if _, err := map_insert(seen, at, true); err != nil {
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
		if r, has := n.ref.?; has && !push_checked(b, stack, r) { return }
		if _, err := append(stack, ..n.all_of); err != nil {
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
settle_unevaluated :: proc(b: ^Builder, d: ^rules.Description, node: rules.Node_Index, settled: []bool, seen: ^map[rules.Node_Index]bool, stack: ^[dynamic]rules.Node_Index) {
	n := &d.nodes[node]
	up, has_up := n.unevaluated_properties.?
	ui, has_ui := n.unevaluated_items.?
	if !has_up && !has_ui { return }
	n.unevaluated_properties, n.unevaluated_items = nil, nil
	st := probe_static(b, d, node, settled, seen, stack)
	if has_up { n.unevaluated_properties = up }
	if has_ui { n.unevaluated_items = ui }
	remember_closure(b, node, st, n)
	if !st.static { return }
	if has_up {
		if st.all_members {
			n.unevaluated_properties = nil
		} else if !st.has_patterns && len(n.all_of) == 0 && n.ref == nil {
			// Clone a fresh Object entry so sibling nodes sharing `n.object` are never mutated.
			cp := d.objects[n.object] if n.object >= 0 else rules.Object{keys = rules.NONE}
			cp.additional = up
			idx := i32(len(d.objects))
			if !push_checked(b, &d.objects, cp) || !put_checked(b, &b.unevaluated, [2]i32{0, idx}, true) { return }
			n.object = idx
			n.unevaluated_properties = nil
		}
	}
	if has_ui {
		if st.all_items {
			n.unevaluated_items = nil
		} else if len(n.all_of) == 0 && n.ref == nil {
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
	names := make([dynamic]string, b.tables)
	patterns := make([dynamic]^regex.Regex, b.tables)
	refs := make([dynamic]^Evaluates, b.tables)
	inners := make([dynamic]Inner, b.tables)
	for head := base; head < len(b.eval_queue) && b.err.kind == .None; head += 1 {
		w := b.eval_queue[head]
		b.scope = w.scope
		clear(&names); clear(&patterns); clear(&refs); clear(&inners)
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
	patterns := make([dynamic]^regex.Regex, b.tables)
	inners := make([dynamic]Inner, b.tables)
	for i := 0; i < len(b.statics); i += 1 {
		s := b.statics[i]
		clear(&seen); clear(&patterns); clear(&inners)
		s.names = make(map[string]struct{}, b.arena)
		push_checked(b, &pending, s.root)
		for len(pending) > 0 {
			ev := pop(&pending)
			if ev == nil || ev in seen || !put_checked(b, &seen, ev, struct{}{}) { continue }
			s.all_items ||= ev.all_items
			s.all_members ||= ev.all_members
			s.items = max(s.items, ev.items)
			for nm in ev.names { put_checked(b, &s.names, nm, struct{}{}) }
			for pat in ev.patterns {
				if !slice.contains(patterns[:], pat) { push_checked(b, &patterns, pat) }
			}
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
		enter_scope(b, d, target)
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
		kw := "anyOf" if kind == .Any else "oneOf"
		for a, i in nodes {
			site := [2]tape.Step{tape.Name(kw), tape.Index(i)}
			arms[i] = arm_record(b, d, arena, a, site[:])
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
			site := [1]tape.Step{tape.Name("contains")}
			push_checked(b, inners, Inner{
				kind = .Contains,
				body = arm_record(b, d, arena, c, site[:]),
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
		dkw := "dependencies" if o.dependencies else "dependentSchemas"
		for dep in o.dependents {
			if dn, has := dep.node.?; has {
				nm := clone_str(b, arena, dep.name)
				site := [2]tape.Step{tape.Name(dkw), tape.Name(nm)}
				push_checked(b, inners, Inner{
					kind = .Dependent,
					name = nm,
					body = arm_record(b, d, arena, dn, site[:]),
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
		if_s, th_s, el_s := [1]tape.Step{tape.Name("if")}, [1]tape.Step{tape.Name("then")}, [1]tape.Step{tape.Name("else")}
		inn := Inner{kind = .If, test = arm_record(b, d, arena, test, if_s[:]), then = -1, other = -1, test_eval = queue_eval(b, arena, queue, test, b.scope)}
		if th, has_th := n.cond.then.?; has_th {
			inn.then = arm_record(b, d, arena, th, th_s[:])
			inn.then_eval = queue_eval(b, arena, queue, th, b.scope)
		}
		if ot, has_ot := n.cond.other.?; has_ot {
			inn.other = arm_record(b, d, arena, ot, el_s[:])
			inn.other_eval = queue_eval(b, arena, queue, ot, b.scope)
		}
		push_checked(b, inners, inn)
	}
}

@(private)
Eval_Collector :: struct {
	is_items:   bool,
	all_eval:   bool,
	statics:    [dynamic]^Static_Eval,
	prefix_max: int,
	eval_bits:  []bool,
}

@(private = "file")
eval_collector_queue :: proc(h: ^Checker, pending: ^[dynamic][]Inner, ev: ^Evaluates, c: ^Eval_Collector) {
	if ev == nil || c.all_eval || h.fatal != .None { return }
	st := ev.static
	if st == nil || slice.contains(c.statics[:], st) { return }
	if _, err := append(&c.statics, st); err != nil {
		h.fatal = .No_Memory
		return
	}
	if c.is_items ? st.all_items : st.all_members {
		c.all_eval = true
		return
	}
	c.prefix_max = max(c.prefix_max, st.items)
	if len(st.inner) > 0 {
		if _, err := append(pending, st.inner); err != nil {
			h.fatal = .No_Memory
		}
	}
}

@(private)
eval_member_covered :: proc(h: ^Checker, root: ^Static_Eval, statics: []^Static_Eval, key_str: string) -> (covered: bool, ok: bool) {
	if key_str in root.names { return true, true }
	for st in statics {
		if key_str in st.names { return true, true }
	}
	for i := -1; i < len(statics); i += 1 {
		for re in (root.patterns if i < 0 else statics[i].patterns) {
			found, rok := run_regex_search(h, re, key_str)
			if !rok { return false, false }
			if found { return true, true }
		}
	}
	return false, true
}

// Iteratively adds what `root_inner` and any passing nested `Inner` parts evaluate on this value.
@(private)
gather_inner_parts :: proc(h: ^Checker, src: $S, root_inner: []Inner, c: ^Eval_Collector) {
	IS_DOC :: S == rules.Node_Ref
	check_arm :: #force_inline proc(h: ^Checker, src: S, rec: i32) -> bool {
		return subcheck_apply_target(h, src, rec, nil, true)
	}

	pending := make([dynamic][]Inner, h.scratch)
	defer delete(pending)

	cur_inner := root_inner
	for {
		for inn in cur_inner {
			if c.all_eval || h.fatal != .None { return }
			switch inn.kind {
			case .Any:
				for arm_rec, i in inn.arms {
					if c.all_eval || h.fatal != .None { return }
					if check_arm(h, src, arm_rec) {
						eval_collector_queue(h, &pending, inn.evals[i], c)
					}
					if h.fatal != .None { return }
				}
			case .One:
				hits, hit_idx := 0, -1
				for arm_rec, i in inn.arms {
					if check_arm(h, src, arm_rec) {
						hits, hit_idx = hits + 1, i
						if hits > 1 { break }
					}
					if h.fatal != .None { return }
				}
				if hits == 1 { eval_collector_queue(h, &pending, inn.evals[hit_idx], c) }
			case .If:
				cond_ok := check_arm(h, src, inn.test)
				if h.fatal != .None { return }
				if cond_ok {
					eval_collector_queue(h, &pending, inn.test_eval, c)
					if !c.all_eval && h.fatal == .None && inn.then >= 0 && check_arm(h, src, inn.then) {
						eval_collector_queue(h, &pending, inn.then_eval, c)
					}
				} else if inn.other >= 0 && check_arm(h, src, inn.other) {
					eval_collector_queue(h, &pending, inn.other_eval, c)
				}
			case .Dependent:
				if !c.is_items {
					when IS_DOC {
						has_key := object_has_key(h, src.doc, src.node, inn.name)
					} else {
						members, is_obj := src.v.([]rules.Member_Value)
						has_key := is_obj && val_object_has_key(members, inn.name)
					}
					if has_key && check_arm(h, src, inn.body) {
						eval_collector_queue(h, &pending, inn.body_eval, c)
					}
				}
			case .Contains:
				if c.is_items {
					matched := make([dynamic]int, h.scratch)
					defer delete(matched)
					when IS_DOC {
						r := tape.Reader{doc = src.doc}
						it, p, cerr := tape.children(r, src.node, h.scratch)
						if cerr != nil {
							h.fatal = .No_Memory
							return
						}
						defer tape.destroy_children(&it)
						if p == .Found {
							for idx := 0; ; idx += 1 {
								_, ch, cp := tape.next_child(r, &it)
								if cp != .Found { break }
								if subcheck_node(h, src.doc, ch, inn.body, nil, nil, quiet = true) {
									if _, err := append(&matched, idx); err != nil { h.fatal = .No_Memory }
									if inn.max_contains < max(u64) && u64(len(matched)) > inn.max_contains { break }
								}
								if h.fatal != .None { return }
							}
						}
					} else {
						if elems, is_arr := src.v.([]rules.Value); is_arr {
							for elem, idx in elems {
								if subcheck_value(h, elem, inn.body, nil, nil, quiet = true, depth = src.depth + 1) {
									if _, err := append(&matched, idx); err != nil { h.fatal = .No_Memory }
									if inn.max_contains < max(u64) && u64(len(matched)) > inn.max_contains { break }
								}
								if h.fatal != .None { return }
							}
						}
					}
					if hits := u64(len(matched)); hits >= inn.min_contains && hits <= inn.max_contains {
						for m_idx in matched {
							if m_idx < len(c.eval_bits) { c.eval_bits[m_idx] = true }
						}
					}
				}
			}
			if h.fatal != .None { return }
		}
		if len(pending) == 0 || c.all_eval || h.fatal != .None { return }
		cur_inner = pop(&pending)
	}
}

@(private)
eval_unevaluated_properties :: #force_no_inline proc(h: ^Checker, src: $S, owner: ^Record, ap: ^Apply, emit: bool, dups_reported: ^bool = nil) -> bool {
	IS_DOC :: S == rules.Node_Ref
	s := ap.extra.evals
	if s.all_members { return true }
	c := Eval_Collector{statics = make([dynamic]^Static_Eval, h.scratch)}
	defer delete(c.statics)
	if len(s.inner) > 0 {
		gather_inner_parts(h, src, s.inner, &c)
		if h.fatal != .None { return false }
		if c.all_eval { return true }
	}
	when IS_DOC {
		return for_object_members(h, src.doc, src.node, owner, ap, emit, &c, proc(ch: ^Checker, d: ^tape.Document, ow: ^Record, a: ^Apply, em: bool, col: ^Eval_Collector, key_str: string, vn: tape.Node_Index) -> (bool, bool) {
			evaluated, rok := eval_member_covered(ch, a.extra.evals, col.statics[:], key_str)
			if !rok { return false, true }
			if evaluated { return true, false }
			step := [1]tape.Step{tape.Name(key_str)}
			res := subcheck_node(ch, d, vn, a.record, step[:], ow, quiet = ch.quiet)
			return res, !res && (!em || ch.fatal != .None)
		})
	} else {
		return for_val_members(h, src, owner, ap, emit, dups_reported, &c, proc(ch: ^Checker, st: Value_Target, ow: ^Record, a: ^Apply, em: bool, col: ^Eval_Collector, key_str: string, val: rules.Value) -> (bool, bool) {
			evaluated, cok := eval_member_covered(ch, a.extra.evals, col.statics[:], key_str)
			if !cok { return false, true }
			if evaluated { return true, false }
			step := [1]tape.Step{tape.Name(key_str)}
			res := subcheck_value(ch, val, a.record, step[:], ow, quiet = ch.quiet, depth = st.depth + 1)
			return res, !res && (!em || ch.fatal != .None)
		})
	}
}

@(private)
eval_unevaluated_items :: #force_no_inline proc(h: ^Checker, src: $S, owner: ^Record, ap: ^Apply, emit: bool) -> bool {
	IS_DOC :: S == rules.Node_Ref
	when IS_DOC {
		r := tape.Reader{doc = src.doc}
		cnt, _, lerr := tape.length(r, src.node, h.scratch)
		if lerr != nil {
			h.fatal = .No_Memory
			return false
		}
	} else {
		elems := src.v.([]rules.Value)
		cnt := len(elems)
	}
	if cnt <= 0 { return true }
	s := ap.extra.evals
	if s.all_items { return true }
	c := Eval_Collector{is_items = true, prefix_max = s.items, statics = make([dynamic]^Static_Eval, h.scratch)}
	defer delete(c.statics)
	defer if len(s.inner) > 0 { delete(c.eval_bits, h.scratch) }
	if len(s.inner) > 0 {
		eerr: runtime.Allocator_Error
		if c.eval_bits, eerr = make([]bool, cnt, h.scratch); eerr != nil {
			h.fatal = .No_Memory
			return false
		}
		gather_inner_parts(h, src, s.inner, &c)
		if h.fatal != .None { return false }
	}
	if c.all_eval || c.prefix_max >= cnt { return true }
	ok := true
	when IS_DOC {
		it, p, cerr := tape.children(r, src.node, h.scratch)
		if cerr != nil {
			h.fatal = .No_Memory
			return false
		}
		defer tape.destroy_children(&it)
		if p != .Found { return true }
	}
	for idx := 0; ; idx += 1 {
		when IS_DOC {
			_, ch, cp := tape.next_child(r, &it)
			if cp != .Found { break }
		} else {
			if idx >= cnt { break }
		}
		if !charge_step_one(h) { return false }
		if idx >= c.prefix_max && (idx >= len(c.eval_bits) || !c.eval_bits[idx]) {
			step := [1]tape.Step{tape.Index(idx)}
			when IS_DOC {
				elem := rules.Node_Ref{src.doc, ch}
			} else {
				elem := Value_Target{elems[idx], src.depth}
			}
			if !subcheck_apply_target(h, elem, ap.record, owner, h.quiet, step[:]) {
				ok = false
				if !emit || h.fatal != .None { return false }
			}
		}
	}
	return ok
}
