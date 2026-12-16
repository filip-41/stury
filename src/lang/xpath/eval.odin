package xpath

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"

// W3C XPath 1.0 evaluator: all 13 axes, reverse-axis proximity predicates,
// existential node-set comparisons (§3.4), union `|`, namespace bindings, HTML case-folding,
// step budgets, and cross-thread cancellation.

Eval_End :: enum u8 {
	Done,
	Stopped,
	Tainted,
	Exceeded,
	Failed,
}

Var_Binding :: struct {
	prefix: string,
	name:   string,
	value:  query.Value, // borrowed
}

Eval_Options :: struct {
	fold:       bool,          // ASCII case-folding + unprefixed XHTML match (HTML5)
	namespaces: []Ns_Binding,  // runtime prefix -> URI bindings (override `prog.namespaces`)
	vars:       []Var_Binding, // optional `$var` bindings
	budget:     tape.Budget,   // `budget.steps` (0 => DEFAULT_MAX_STEPS), `budget.depth`, `budget.nodes`
	cancel:     ^u32,          // optional atomic cancellation flag
}

Emit_Proc :: #type proc(data: rawptr, v: query.Value) -> bool

@(private)
Eval_Ctx :: struct {
	node: i32,
	pos:  int,
	size: int,
}

@(private)
Evaluator :: struct {
	prog:      ^Program,
	tree:      ^Xdm_Tree,
	opts:      Eval_Options,
	alloc:     runtime.Allocator,
	steps:     Step_Budget,
	depth:     int,
	max_depth: int,
	end:       Eval_End,
	oom:       bool,
	err_msg:   string,
}

@(private)
ev_oom :: #force_inline proc "contextless" (ev: ^Evaluator) {
	ev.end = .Exceeded
	ev.oom = true
	ev.err_msg = "out of memory"
}

@(private)
take_step :: #force_inline proc "contextless" (ev: ^Evaluator) -> bool {
	st := step_budget_take(&ev.steps)
	if intrinsics.expect(st == .Ok, true) {
		return true
	}
	ev.end = .Stopped if st == .Stopped else .Exceeded
	return false
}

@(private = "file")
resolve_query_ns :: proc "contextless" (ev: ^Evaluator, prefix: string) -> (uri: string, ok: bool) {
	if prefix == "xml" {
		return XML_NAMESPACE_URI, true
	}
	for b in ev.opts.namespaces {
		if b.prefix == prefix {
			return b.uri, true
		}
	}
	for b in ev.prog.namespaces {
		if b.prefix == prefix {
			return b.uri, true
		}
	}
	return "", false
}

@(private = "file")
validate_step_prefixes :: proc "contextless" (ev: ^Evaluator) -> bool {
	for step in ev.prog.steps {
		if len(step.prefix) > 0 {
			if _, found := resolve_query_ns(ev, step.prefix); !found {
				ev.end = .Failed
				ev.err_msg = "unbound XPath namespace prefix"
				return false
			}
		}
	}
	return true
}

@(private = "file")
match_node_test :: proc(ev: ^Evaluator, step: Step, node_id: i32) -> (matched: bool, ok: bool) {
	n := &ev.tree.nodes[node_id]
	switch step.test_kind {
	case .Node:
		return true, true
	case .Text:
		return n.kind == .Text, true
	case .Comment:
		return n.kind == .Comment, true
	case .Pi:
		return n.kind == .Pi, true
	case .Pi_Target:
		return n.kind == .Pi && len(step.name) > 0 && n.local == step.name, true
	case .Any, .Prefix_Wild, .Name:
		// Check principal node type for the axis (XPath 1.0 §2.3).
		principal := Xdm_Kind.Element
		if step.axis == .Attribute {
			principal = .Attribute
		} else if step.axis == .Namespace {
			principal = .Namespace
		}
		if n.kind != principal {
			return false, true
		}
		if step.test_kind == .Any {
			return true, true
		}
		if step.axis == .Namespace {
			if len(step.prefix) > 0 {
				return false, true
			}
			return n.local == step.name, true
		}
		if len(step.prefix) > 0 {
			uri, found := resolve_query_ns(ev, step.prefix)
			if !found {
				ev.end = .Failed
				ev.err_msg = "unbound XPath namespace prefix"
				return false, false
			}
			if n.ns_uri != uri {
				return false, true
			}
			if step.test_kind == .Prefix_Wild {
				return true, true
			}
			// Under HTML5, foreign-namespace elements (SVG/MathML) are case-sensitive.
			fold_here := ev.opts.fold && (n.ns_uri == XHTML_NAMESPACE_URI || len(n.ns_uri) == 0)
			return (ascii_eq_ci(n.local, step.name) if fold_here else n.local == step.name), true
		}
		// Unprefixed NameTest.
		if principal == .Element {
			if len(n.ns_uri) > 0 && !(ev.opts.fold && n.ns_uri == XHTML_NAMESPACE_URI) {
				return false, true
			}
		} else if len(n.ns_uri) > 0 {
			return false, true
		}
		return (ascii_eq_ci(n.local, step.name) if ev.opts.fold else n.local == step.name), true
	}
	return false, true
}

@(private = "file")
append_matching :: proc(ev: ^Evaluator, step: Step, node_id: i32, out: ^[dynamic]i32) -> bool {
	if !take_step(ev) {
		return false
	}
	m, ok := match_node_test(ev, step, node_id)
	if !ok {
		return false
	}
	if m {
		if _, err := append(out, node_id); err != nil {
			ev_oom(ev)
			return false
		}
	}
	return true
}

@(private = "file")
seen_test_and_set :: #force_inline proc "contextless" (seen: []u64, id: i32) -> bool {
	if len(seen) == 0 {
		return false
	}
	idx := u32(id) >> 6
	bit := u64(1) << (u32(id) & 63)
	if seen[idx] & bit != 0 {
		return true
	}
	seen[idx] |= bit
	return false
}

@(private = "file")
collect_descendants :: proc(ev: ^Evaluator, step: Step, root_id: i32, include_self: bool, out: ^[dynamic]i32, seen: []u64 = nil) -> bool {
	if len(seen) > 0 {
		if seen_test_and_set(seen, root_id) {
			return true
		}
	}
	if include_self {
		append_matching(ev, step, root_id, out) or_return
	}
	first := ev.tree.nodes[root_id].first_child
	if first < 0 {
		return true
	}
	stack: [dynamic]i32
	stack.allocator = ev.alloc
	defer delete(stack)

	cur := first
	for cur >= 0 {
		already := len(seen) > 0 && seen_test_and_set(seen, cur)
		if !already {
			append_matching(ev, step, cur, out) or_return
		}
		cn := &ev.tree.nodes[cur]
		if !already && cn.first_child >= 0 {
			if cn.next_sibling >= 0 {
				if _, err := append(&stack, cn.next_sibling); err != nil {
					ev_oom(ev)
					return false
				}
			}
			cur = cn.first_child
			continue
		}
		if cn.next_sibling >= 0 {
			cur = cn.next_sibling
		} else if len(stack) > 0 {
			cur = pop(&stack)
		} else {
			cur = -1
		}
	}
	return true
}

// Visits `root_id` and its descendants in reverse document order (rightmost deepest descendant first, `root_id` last).
@(private = "file")
collect_subtree_reverse :: proc(ev: ^Evaluator, step: Step, root_id: i32, out: ^[dynamic]i32) -> bool {
	Frame :: struct {
		id:      i32,
		visited: bool,
	}
	stack: [dynamic]Frame
	stack.allocator = ev.alloc
	defer delete(stack)

	if _, err := append(&stack, Frame{id = root_id, visited = false}); err != nil {
		ev_oom(ev)
		return false
	}
	for len(stack) > 0 {
		f := pop(&stack)
		if f.visited {
			append_matching(ev, step, f.id, out) or_return
			continue
		}
		if _, err := append(&stack, Frame{id = f.id, visited = true}); err != nil {
			ev_oom(ev)
			return false
		}
		c := ev.tree.nodes[f.id].first_child
		for c >= 0 {
			if _, err := append(&stack, Frame{id = c, visited = false}); err != nil {
				ev_oom(ev)
				return false
			}
			c = ev.tree.nodes[c].next_sibling
		}
	}
	return true
}

// Populates `out` with nodes along `step.axis` from `node_id` matching `step.test_kind`,
// ordered in axis order (reverse document order for reverse axes, forward document order for forward axes).
@(private = "file")
eval_axis :: proc(ev: ^Evaluator, step: Step, node_id: i32, out: ^[dynamic]i32, seen: []u64 = nil) -> bool {
	tree := ev.tree
	n := &tree.nodes[node_id]

	switch step.axis {
	case .Self:
		return append_matching(ev, step, node_id, out)
	case .Child:
		if n.kind == .Attribute || n.kind == .Namespace {
			return true
		}
		c := n.first_child
		for c >= 0 {
			append_matching(ev, step, c, out) or_return
			c = tree.nodes[c].next_sibling
		}
		return true
	case .Descendant:
		if n.kind == .Attribute || n.kind == .Namespace {
			return true
		}
		return collect_descendants(ev, step, node_id, false, out, seen)
	case .Descendant_Or_Self:
		if n.kind == .Attribute || n.kind == .Namespace {
			return append_matching(ev, step, node_id, out)
		}
		return collect_descendants(ev, step, node_id, true, out, seen)
	case .Parent:
		if n.parent >= 0 {
			return append_matching(ev, step, n.parent, out)
		}
		return true
	case .Ancestor:
		cur := n.parent
		for cur >= 0 {
			append_matching(ev, step, cur, out) or_return
			cur = tree.nodes[cur].parent
		}
		return true
	case .Ancestor_Or_Self:
		cur := node_id
		for cur >= 0 {
			append_matching(ev, step, cur, out) or_return
			cur = tree.nodes[cur].parent
		}
		return true
	case .Following_Sibling:
		if n.kind == .Attribute || n.kind == .Namespace {
			return true
		}
		sib := n.next_sibling
		for sib >= 0 {
			append_matching(ev, step, sib, out) or_return
			sib = tree.nodes[sib].next_sibling
		}
		return true
	case .Preceding_Sibling:
		if n.kind == .Attribute || n.kind == .Namespace {
			return true
		}
		sib := n.prev_sibling
		for sib >= 0 {
			append_matching(ev, step, sib, out) or_return
			sib = tree.nodes[sib].prev_sibling
		}
		return true
	case .Following:
		cur := node_id
		if n.kind == .Attribute || n.kind == .Namespace {
			if n.parent >= 0 {
				collect_descendants(ev, step, n.parent, false, out) or_return
				cur = n.parent
			} else {
				return true
			}
		}
		for cur >= 0 {
			sib := tree.nodes[cur].next_sibling
			for sib >= 0 {
				collect_descendants(ev, step, sib, true, out) or_return
				sib = tree.nodes[sib].next_sibling
			}
			cur = tree.nodes[cur].parent
		}
		return true
	case .Preceding:
		cur := node_id
		if n.kind == .Attribute || n.kind == .Namespace {
			cur = n.parent
		}
		for cur >= 0 {
			sib := tree.nodes[cur].prev_sibling
			for sib >= 0 {
				collect_subtree_reverse(ev, step, sib, out) or_return
				sib = tree.nodes[sib].prev_sibling
			}
			cur = tree.nodes[cur].parent
		}
		return true
	case .Attribute:
		if n.kind != .Element {
			return true
		}
		attrs := tree.attrs[n.attr_lo : n.attr_lo + n.attr_n]
		for aid in attrs {
			append_matching(ev, step, aid, out) or_return
		}
		return true
	case .Namespace:
		if n.kind != .Element {
			return true
		}
		nsl := tree.ns_nodes[n.ns_lo : n.ns_lo + u32(n.ns_n)]
		for nid in nsl {
			append_matching(ev, step, nid, out) or_return
		}
		return true
	}
	return true
}

@(private = "file")
apply_predicates :: proc(ev: ^Evaluator, pred_lo, pred_n: u32, nodes: ^[dynamic]i32) -> bool {
	if pred_n == 0 || len(nodes^) == 0 {
		return true
	}
	preds := ev.prog.preds[pred_lo : pred_lo + pred_n]
	next_nodes: [dynamic]i32
	next_nodes.allocator = ev.alloc
	defer delete(next_nodes)

	for pid in preds {
		clear(&next_nodes)
		size := len(nodes^)
		for nid, idx in nodes^ {
			if !take_step(ev) {
				return false
			}
			pctx := Eval_Ctx{node = nid, pos = idx + 1, size = size}
			pv := eval_expr(ev, pid, pctx) or_return
			keep := false
			if pv.kind == .Number {
				keep = pv.num_val == f64(pctx.pos)
			} else {
				keep = val_to_bool(pv)
			}
			destroy_val(&pv, ev.alloc)
			if keep {
				if _, err := append(&next_nodes, nid); err != nil {
					ev_oom(ev)
					return false
				}
			}
		}
		tmp := nodes^
		nodes^ = next_nodes
		next_nodes = tmp
		if len(nodes^) == 0 {
			break
		}
	}
	return true
}

@(private = "file")
eval_steps :: proc(ev: ^Evaluator, start_nodes: []i32, step_lo, step_n: u32) -> (res: Val, ok: bool) {
	cur: [dynamic]i32
	cur.allocator = ev.alloc
	if _, err := append(&cur, ..start_nodes); err != nil {
		ev_oom(ev)
		return {}, false
	}

	steps := ev.prog.steps[step_lo : step_lo + step_n]
	next_all: [dynamic]i32
	next_all.allocator = ev.alloc
	defer delete(next_all)

	cand: [dynamic]i32
	cand.allocator = ev.alloc
	defer delete(cand)

	seen_words: []u64
	defer delete(seen_words, ev.alloc)

	for step in steps {
		clear(&next_all)
		use_seen := len(cur) > 1 && step.pred_n == 0 && (step.axis == .Descendant || step.axis == .Descendant_Or_Self)
		seen: []u64
		if use_seen {
			words := (len(ev.tree.nodes) + 63) / 64
			if len(seen_words) < words {
				delete(seen_words, ev.alloc)
				sw, serr := make([]u64, words, ev.alloc)
				if serr != nil {
					delete(cur)
					ev_oom(ev)
					return {}, false
				}
				seen_words = sw
			} else {
				for i in 0 ..< words {
					seen_words[i] = 0
				}
			}
			seen = seen_words[:words]
		}
		for nid in cur {
			clear(&cand)
			if !eval_axis(ev, step, nid, &cand, seen) {
				delete(cur)
				return {}, false
			}
			if step.pred_n > 0 {
				if !apply_predicates(ev, step.pred_lo, step.pred_n, &cand) {
					delete(cur)
					return {}, false
				}
			}
			if len(cand) > 0 {
				if _, err := append(&next_all, ..cand[:]); err != nil {
					delete(cur)
					ev_oom(ev)
					return {}, false
				}
			}
		}
		dedup_nodes_in_place(&next_all)
		tmp := cur
		cur = next_all
		next_all = tmp
		if len(cur) == 0 {
			break
		}
	}
	return {kind = .Node_Set, nodes = cur, owned = true}, true
}

@(private = "file")
compare_scalars :: proc "contextless" (op: Expr_Kind, a, b: f64) -> bool {
	#partial switch op {
	case .Eq:  return a == b
	case .Neq: return a != b
	case .Lt:  return a < b
	case .Le:  return a <= b
	case .Gt:  return a > b
	case .Ge:  return a >= b
	}
	return false
}

// O(|L| + |R|) existential comparison between two node-sets (W3C XPath 1.0 §3.4).
@(private = "file")
eval_compare_nodesets :: proc(ev: ^Evaluator, op: Expr_Kind, lnodes, rnodes: []i32) -> (matched: bool, ok: bool) {
	if len(lnodes) == 0 || len(rnodes) == 0 {
		return false, true
	}

	// Relational `<, <=, >, >=`: `exists l, r: l < r` <=> `exists l: l < max(R)` (and symmetric for `>`).
	if op != .Eq && op != .Neq {
		want_max := op == .Lt || op == .Le
		r_ext := 0.0
		have_r := false
		for rn in rnodes {
			if !take_step(ev) { return false, false }
			rs, ro, re := node_string_value(ev.tree, rn, ev.alloc)
			if re != nil { ev_oom(ev); return false, false }
			rv := string_to_number(rs)
			if ro { delete(rs, ev.alloc) }
			if math.is_nan(rv) { continue }
			if !have_r || (want_max && rv > r_ext) || (!want_max && rv < r_ext) {
				r_ext = rv
				have_r = true
			}
		}
		if !have_r {
			return false, true
		}
		for ln in lnodes {
			if !take_step(ev) { return false, false }
			ls, lo, le := node_string_value(ev.tree, ln, ev.alloc)
			if le != nil { ev_oom(ev); return false, false }
			lv := string_to_number(ls)
			if lo { delete(ls, ev.alloc) }
			if compare_scalars(op, lv, r_ext) {
				return true, true
			}
		}
		return false, true
	}

	// `!=`: if `R` has two distinct string-values, ANY `l in L` differs from at least one of them.
	if op == .Neq {
		if !take_step(ev) { return false, false }
		r0, r0_owned, r0_err := node_string_value(ev.tree, rnodes[0], ev.alloc)
		if r0_err != nil { ev_oom(ev); return false, false }
		defer if r0_owned { delete(r0, ev.alloc) }
		for rn in rnodes[1:] {
			if !take_step(ev) { return false, false }
			rs, ro, re := node_string_value(ev.tree, rn, ev.alloc)
			if re != nil { ev_oom(ev); return false, false }
			diff := rs != r0
			if ro { delete(rs, ev.alloc) }
			if diff {
				return true, true
			}
		}
		for ln in lnodes {
			if !take_step(ev) { return false, false }
			ls, lo, le := node_string_value(ev.tree, ln, ev.alloc)
			if le != nil { ev_oom(ev); return false, false }
			diff := ls != r0
			if lo { delete(ls, ev.alloc) }
			if diff {
				return true, true
			}
		}
		return false, true
	}

	// `=`: precompute `R` string-values once (hash set when |R| >= 8, flat slice otherwise).
	Str_Item :: struct {
		s:     string,
		owned: bool,
	}
	rvals: [dynamic]Str_Item
	rvals.allocator = ev.alloc
	defer {
		for item in rvals {
			if item.owned { delete(item.s, ev.alloc) }
		}
		delete(rvals)
	}

	use_map := len(rnodes) >= 8
	rmap: map[string]struct{}
	if use_map {
		m, merr := make(map[string]struct{}, len(rnodes), ev.alloc)
		if merr != nil { ev_oom(ev); return false, false }
		rmap = m
	}
	defer if use_map { delete(rmap) }

	for rn in rnodes {
		if !take_step(ev) { return false, false }
		rs, ro, re := node_string_value(ev.tree, rn, ev.alloc)
		if re != nil { ev_oom(ev); return false, false }
		if _, aerr := append(&rvals, Str_Item{s = rs, owned = ro}); aerr != nil {
			if ro { delete(rs, ev.alloc) }
			ev_oom(ev)
			return false, false
		}
		if use_map {
			if rerr := reserve(&rmap, len(rmap) + 1); rerr != nil {
				ev_oom(ev)
				return false, false
			}
			rmap[rs] = {}
		}
	}

	for ln in lnodes {
		if !take_step(ev) { return false, false }
		ls, lo, le := node_string_value(ev.tree, ln, ev.alloc)
		if le != nil { ev_oom(ev); return false, false }
		hit := false
		if use_map {
			_, hit = rmap[ls]
		} else {
			for item in rvals {
				if ls == item.s {
					hit = true
					break
				}
			}
		}
		if lo { delete(ls, ev.alloc) }
		if hit {
			return true, true
		}
	}
	return false, true
}

// W3C XPath 1.0 §3.4 existential comparison semantics.
@(private = "file")
eval_compare :: proc(ev: ^Evaluator, op: Expr_Kind, lhs, rhs: Val) -> (matched: bool, ok: bool) {
	is_eq := op == .Eq || op == .Neq

	// Case 1: Both Node_Sets.
	if lhs.kind == .Node_Set && rhs.kind == .Node_Set {
		return eval_compare_nodesets(ev, op, lhs.nodes[:], rhs.nodes[:])
	}

	// Case 2: One Node_Set and one non-Node_Set.
	if lhs.kind == .Node_Set || rhs.kind == .Node_Set {
		ns := lhs if lhs.kind == .Node_Set else rhs
		other := rhs if lhs.kind == .Node_Set else lhs
		swapped := rhs.kind == .Node_Set

		if other.kind == .Boolean {
			lb := val_to_bool(lhs)
			rb := val_to_bool(rhs)
			if is_eq {
				return (lb == rb) if op == .Eq else (lb != rb), true
			}
			return compare_scalars(op, 1.0 if lb else 0.0, 1.0 if rb else 0.0), true
		}

		// Precompute numeric target once for `.Number` or relational string comparison.
		cmp_num := other.kind == .Number || !is_eq
		target_num := other.num_val if other.kind == .Number else (string_to_number(other.str_val) if cmp_num else 0.0)
		if cmp_num && math.is_nan(target_num) && op != .Neq {
			return false, true
		}

		for nid in ns.nodes {
			if !take_step(ev) { return false, false }
			s, owned, err := node_string_value(ev.tree, nid, ev.alloc)
			if err != nil { ev_oom(ev); return false, false }
			hit := false
			if cmp_num {
				nv := string_to_number(s)
				hit = compare_scalars(op, target_num, nv) if swapped else compare_scalars(op, nv, target_num)
			} else {
				hit = (s == other.str_val) if op == .Eq else (s != other.str_val)
			}
			if owned { delete(s, ev.alloc) }
			if hit {
				return true, true
			}
		}
		return false, true
	}

	// Case 3: Neither is Node_Set.
	if is_eq {
		if lhs.kind == .Boolean || rhs.kind == .Boolean {
			lb, rb := val_to_bool(lhs), val_to_bool(rhs)
			return (lb == rb) if op == .Eq else (lb != rb), true
		}
		if lhs.kind == .Number || rhs.kind == .Number {
			ln := val_to_number(ev, lhs) or_return
			rn := val_to_number(ev, rhs) or_return
			return compare_scalars(op, ln, rn), true
		}
		ls, lo, le := val_to_string(ev, lhs)
		if le != nil { ev_oom(ev); return false, false }
		defer if lo { delete(ls, ev.alloc) }
		rs, ro, re := val_to_string(ev, rhs)
		if re != nil { ev_oom(ev); return false, false }
		defer if ro { delete(rs, ev.alloc) }
		return (ls == rs) if op == .Eq else (ls != rs), true
	}

	ln := val_to_number(ev, lhs) or_return
	rn := val_to_number(ev, rhs) or_return
	return compare_scalars(op, ln, rn), true
}

@(private = "file")
eval_var_ref :: proc(ev: ^Evaluator, prefix, name: string) -> (res: Val, ok: bool) {
	for vb in ev.opts.vars {
		if vb.prefix == prefix && vb.name == name {
			switch query.type_of(vb.value) {
			case .True:
				return {kind = .Boolean, bool_val = true}, true
			case .False:
				return {kind = .Boolean, bool_val = false}, true
			case .Null, .Absent:
				return {kind = .String, str_val = ""}, true
			case .Number:
				return {kind = .Number, num_val = query.as_f64(vb.value)}, true
			case .String:
				var_doc: ^tape.Document
				var_node := tape.NO_NODE
				if vb.value.kind == .Node && vb.value.p != nil {
					var_doc = &((^query.Doc_Block)(vb.value.p)).doc
					var_node = tape.Node_Index(vb.value.n)
				} else if vb.value.kind == .Overlay && vb.value.p != nil {
					if ov, eh, hov := query.overlay_handle(vb.value); hov && ov != nil && ov.base != nil {
						if en, nok := edit.get_node(ov, eh); nok {
							if en.state == .Replaced && en.val.kind == .Base_Ref && en.val.base_ref != tape.NO_NODE {
								var_doc, var_node = ov.base, en.val.base_ref
							} else if en.state == .Ancestor && en.val.kind != .String {
								if bn := edit.node_base_container(en); bn != tape.NO_NODE {
									var_doc, var_node = ov.base, bn
								}
							}
						}
					}
				}
				if var_doc != nil && var_node != tape.NO_NODE && int(var_node) < len(var_doc.nodes) {
					t := var_doc.nodes[var_node]
					if tape.text_decodes(t) {
						buf: [256]u8
						s, owned, st := tape.decode_text(var_doc, t, buf[:], ev.alloc)
						if st == .Out_Of_Memory {
							ev_oom(ev)
							return {}, false
						}
						if st == .Ok {
							if owned != nil || tape.aliases_buf(s, buf[:]) {
								cl, cerr := strings.clone(s, ev.alloc)
								delete(owned, ev.alloc)
								if cerr != nil {
									ev_oom(ev)
									return {}, false
								}
								return {kind = .String, str_val = cl, owned = true}, true
							}
							return {kind = .String, str_val = s}, true
						}
					}
				}
				return {kind = .String, str_val = query.text_of(vb.value)}, true
			case .Bytes, .Array, .Object:
				return {kind = .String, str_val = ""}, true
			}
		}
	}
	ev.end = .Failed
	ev.err_msg = "unbound XPath variable"
	return {}, false
}

@(private)
eval_expr :: proc(ev: ^Evaluator, id: Expr_Id, ctx: Eval_Ctx) -> (res: Val, ok: bool) {
	if ev.depth >= ev.max_depth {
		ev.end = .Exceeded
		ev.err_msg = "XPath evaluation depth limit exceeded"
		return {}, false
	}
	ev.depth += 1
	defer ev.depth -= 1

	if !take_step(ev) {
		return {}, false
	}
	e := ev.prog.exprs[id]

	switch e.kind {
	case .Literal_String:
		return {kind = .String, str_val = e.lit.str}, true
	case .Literal_Number:
		return {kind = .Number, num_val = e.num}, true
	case .Var_Ref:
		return eval_var_ref(ev, e.lit.prefix, e.lit.str)
	case .Path:
		start := [1]i32{0 if e.path.absolute else ctx.node}
		if e.path.step_n == 0 {
			out, aerr := make([dynamic]i32, 1, 1, ev.alloc)
			if aerr != nil { ev_oom(ev); return {}, false }
			out[0] = start[0]
			return {kind = .Node_Set, nodes = out, owned = true}, true
		}
		return eval_steps(ev, start[:], e.path.step_lo, e.path.step_n)
	case .Filter:
		base := eval_expr(ev, e.filter.left, ctx) or_return
		if base.kind != .Node_Set {
			destroy_val(&base, ev.alloc)
			ev.end = .Failed
			ev.err_msg = "filter expression requires a node-set"
			return {}, false
		}
		cur := base.nodes
		if !base.owned {
			dup: [dynamic]i32
			dup.allocator = ev.alloc
			if _, err := append(&dup, ..base.nodes[:]); err != nil {
				ev_oom(ev)
				return {}, false
			}
			cur = dup
		}
		if e.filter.pred_n > 0 {
			if !apply_predicates(ev, e.filter.pred_lo, e.filter.pred_n, &cur) {
				delete(cur)
				return {}, false
			}
		}
		if e.filter.step_n > 0 {
			out, sok := eval_steps(ev, cur[:], e.filter.step_lo, e.filter.step_n)
			delete(cur)
			return out, sok
		}
		return {kind = .Node_Set, nodes = cur, owned = true}, true
	case .Union:
		lv := eval_expr(ev, e.bin.left, ctx) or_return
		if lv.kind != .Node_Set {
			destroy_val(&lv, ev.alloc)
			ev.end = .Failed
			ev.err_msg = "union operator '|' requires node-sets"
			return {}, false
		}
		rv, rok := eval_expr(ev, e.bin.right, ctx)
		if !rok {
			destroy_val(&lv, ev.alloc)
			return {}, false
		}
		if rv.kind != .Node_Set {
			destroy_val(&lv, ev.alloc)
			destroy_val(&rv, ev.alloc)
			ev.end = .Failed
			ev.err_msg = "union operator '|' requires node-sets"
			return {}, false
		}
		merged: [dynamic]i32
		merged.allocator = ev.alloc
		if _, err := append(&merged, ..lv.nodes[:]); err != nil {
			destroy_val(&lv, ev.alloc)
			destroy_val(&rv, ev.alloc)
			delete(merged)
			ev_oom(ev)
			return {}, false
		}
		if _, err := append(&merged, ..rv.nodes[:]); err != nil {
			destroy_val(&lv, ev.alloc)
			destroy_val(&rv, ev.alloc)
			delete(merged)
			ev_oom(ev)
			return {}, false
		}
		destroy_val(&lv, ev.alloc)
		destroy_val(&rv, ev.alloc)
		dedup_nodes_in_place(&merged)
		return {kind = .Node_Set, nodes = merged, owned = true}, true
	case .Or:
		lv := eval_expr(ev, e.bin.left, ctx) or_return
		lb := val_to_bool(lv)
		destroy_val(&lv, ev.alloc)
		if lb {
			return {kind = .Boolean, bool_val = true}, true
		}
		rv := eval_expr(ev, e.bin.right, ctx) or_return
		rb := val_to_bool(rv)
		destroy_val(&rv, ev.alloc)
		return {kind = .Boolean, bool_val = rb}, true
	case .And:
		lv := eval_expr(ev, e.bin.left, ctx) or_return
		lb := val_to_bool(lv)
		destroy_val(&lv, ev.alloc)
		if !lb {
			return {kind = .Boolean, bool_val = false}, true
		}
		rv := eval_expr(ev, e.bin.right, ctx) or_return
		rb := val_to_bool(rv)
		destroy_val(&rv, ev.alloc)
		return {kind = .Boolean, bool_val = rb}, true
	case .Eq, .Neq, .Lt, .Le, .Gt, .Ge:
		lv := eval_expr(ev, e.bin.left, ctx) or_return
		rv, rok := eval_expr(ev, e.bin.right, ctx)
		if !rok {
			destroy_val(&lv, ev.alloc)
			return {}, false
		}
		b, cok := eval_compare(ev, e.kind, lv, rv)
		destroy_val(&lv, ev.alloc)
		destroy_val(&rv, ev.alloc)
		if !cok {
			return {}, false
		}
		return {kind = .Boolean, bool_val = b}, true
	case .Add, .Sub, .Mul, .Div, .Mod:
		lv := eval_expr(ev, e.bin.left, ctx) or_return
		ln, lok := val_to_number(ev, lv)
		destroy_val(&lv, ev.alloc)
		if !lok { return {}, false }
		rv := eval_expr(ev, e.bin.right, ctx) or_return
		rn, rok := val_to_number(ev, rv)
		destroy_val(&rv, ev.alloc)
		if !rok { return {}, false }
		out: f64
		#partial switch e.kind {
		case .Add: out = ln + rn
		case .Sub: out = ln - rn
		case .Mul: out = ln * rn
		case .Div: out = ln / rn
		case .Mod: out = math.mod(ln, rn)
		}
		return {kind = .Number, num_val = out}, true
	case .Neg:
		lv := eval_expr(ev, e.bin.left, ctx) or_return
		ln, lok := val_to_number(ev, lv)
		destroy_val(&lv, ev.alloc)
		if !lok { return {}, false }
		return {kind = .Number, num_val = -ln}, true
	case .Func_Call:
		return eval_func_call(ev, e, ctx)
	}
	ev.end = .Failed
	ev.err_msg = "invalid XPath expression node"
	return {}, false
}

// Shared setup + tree build + root evaluation for `eval`, `eval_with_steps`, and `eval_nodes`.
@(private = "file")
eval_root :: proc(
	prog: ^Program,
	doc: ^tape.Document,
	start_node: tape.Node_Index,
	opts: Eval_Options,
	alloc: runtime.Allocator,
) -> (tree: Xdm_Tree, val: Val, steps_used: u64, end: Eval_End, err_msg: string, oom: bool) {
	if opts.cancel != nil && intrinsics.atomic_load_explicit(opts.cancel, .Relaxed) != 0 {
		return {}, {}, 0, .Stopped, "", false
	}
	eff_opts := opts
	if !eff_opts.fold && doc.format != nil && .Fold_Css in doc.format.caps {
		eff_opts.fold = true
	}

	built_tree, build_steps, terr := build_tree(doc, start_node, eff_opts.fold, prog.uses_namespace_axis, eff_opts.budget, eff_opts.cancel, alloc)
	if terr != .None {
		switch terr {
		case .None:
		case .Stopped:
			return {}, {}, build_steps, .Stopped, "", false
		case .Memory:
			return {}, {}, build_steps, .Exceeded, "out of memory", true
		case .Depth:
			return {}, {}, build_steps, .Exceeded, "document nesting exceeded XPath depth budget", false
		case .Budget:
			return {}, {}, build_steps, .Exceeded, "XPath budget exceeded", false
		case .Invalid_Start:
			return {}, {}, build_steps, .Failed, "XPath start node has no corresponding XDM node", false
		}
	}

	if len(built_tree.nodes) == 0 {
		destroy_tree(&built_tree)
		return {}, {}, build_steps, .Failed, "empty document", false
	}

	max_steps := eff_opts.budget.steps if eff_opts.budget.steps > 0 else DEFAULT_MAX_STEPS
	if build_steps >= max_steps {
		destroy_tree(&built_tree)
		return {}, {}, build_steps, .Exceeded, "XPath step budget exceeded", false
	}
	max_depth := int(min(eff_opts.budget.depth, u32(MAX_COMPILE_DEPTH))) if eff_opts.budget.depth > 0 else DEFAULT_MAX_DEPTH
	ev := Evaluator {
		prog      = prog,
		tree      = &built_tree,
		opts      = eff_opts,
		alloc     = alloc,
		steps     = step_budget_init(max_steps - build_steps, eff_opts.cancel),
		max_depth = max(max_depth, 8),
	}

	if !validate_step_prefixes(&ev) {
		destroy_tree(&built_tree)
		return {}, {}, build_steps + ev.steps.used, ev.end, ev.err_msg, ev.oom
	}

	ctx := Eval_Ctx{node = built_tree.context_node, pos = 1, size = 1}
	v, ok := eval_expr(&ev, prog.root, ctx)
	if !ok {
		destroy_tree(&built_tree)
		return {}, {}, build_steps + ev.steps.used, ev.end, ev.err_msg, ev.oom
	}
	return built_tree, v, build_steps + ev.steps.used, .Done, "", false
}

// Evaluates `prog` over `doc` starting from `start_node`, emitting `query.Value` results to `emit`.
// When `d` is non-nil (owning `^query.Doc_Block` inside `h`), matched Element/Root nodes emit as zero-copy `.Node` values.
@(require_results)
eval :: proc(
	prog: ^Program,
	h: ^query.Heap,
	doc: ^tape.Document,
	d: ^query.Doc_Block,
	start_node: tape.Node_Index,
	emit: Emit_Proc,
	emit_data: rawptr,
	opts := Eval_Options{},
) -> (end: Eval_End, err_msg: string) {
	end, err_msg, _ = eval_with_steps(prog, h, doc, d, start_node, emit, emit_data, opts)
	return
}

// Internal variant of `eval` that also reports total internal steps consumed (used by `xpath/embed.odin`).
@(private, require_results)
eval_with_steps :: proc(
	prog: ^Program,
	h: ^query.Heap,
	doc: ^tape.Document,
	d: ^query.Doc_Block,
	start_node: tape.Node_Index,
	emit: Emit_Proc,
	emit_data: rawptr,
	opts := Eval_Options{},
) -> (end: Eval_End, err_msg: string, steps_used: u64) {
	if prog == nil || h == nil || doc == nil {
		return .Failed, "invalid XPath evaluation arguments", 0
	}
	if .Cut in doc.flags || doc.partial != nil {
		h.tainted = true
		return .Tainted, "", 0
	}

	alloc := query.heap_allocator(h)
	tree, val, used, rend, rmsg, oom := eval_root(prog, doc, start_node, opts, alloc)
	if rend != .Done {
		if oom {
			_ = query.fail(h, .Memory, .None)
		}
		return rend, rmsg, used
	}
	defer destroy_tree(&tree)
	defer destroy_val(&val, alloc)

	max_steps := opts.budget.steps if opts.budget.steps > 0 else DEFAULT_MAX_STEPS
	if val.kind == .Node_Set {
		for nid in val.nodes {
			if used >= max_steps { return .Exceeded, "XPath step budget exceeded", used }
			used += 1
			n := &tree.nodes[nid]
			qv: query.Value
			st: query.Status
			if d != nil && (n.kind == .Element || n.kind == .Root) && n.tape_node != tape.NO_NODE {
				qv, st = query.node_at(h, d, n.tape_node)
			} else if d != nil && n.kind == .Attribute && n.parent >= 0 && tree.nodes[n.parent].tape_node != tape.NO_NODE {
				pnode := tree.nodes[n.parent].tape_node
				facts_slice := tape.facts_of(&d.doc, pnode)
				matched_fact := false
				if len(facts_slice) > 0 && len(d.doc.facts) > 0 {
					base_fi := u32((uintptr(raw_data(facts_slice)) - uintptr(raw_data(d.doc.facts))) / size_of(tape.Fact))
					name_buf: [128]u8 = ---
					for f, f_off in facts_slice {
						if f.kind != .Attribute { continue }
						kt, vt := tape.attribute(&d.doc, f)
						aname, aok := tape.node_text(&d.doc, kt, name_buf[:])
						if aok && (aname == n.name || (tree.fold && strings.equal_fold(aname, n.name))) {
							qv, st = query.fact_token_text_value(h, d, vt, base_fi + u32(f_off))
							matched_fact = true
							break
						}
					}
				}
				if !matched_fact {
					sv, owned, serr := node_string_value(&tree, nid, alloc)
					if serr != nil {
						_ = query.fail(h, .Memory, .None)
						return .Exceeded, "out of memory", used
					}
					qv, st = query.copy_text_origin(h, d, pnode, sv)
					if owned { delete(sv, alloc) }
				}
			} else {
				sv, owned, serr := node_string_value(&tree, nid, alloc)
				if serr != nil {
					_ = query.fail(h, .Memory, .None)
					return .Exceeded, "out of memory", used
				}
				origin := n.tape_node
				if origin == tape.NO_NODE && n.parent >= 0 {
					origin = tree.nodes[n.parent].tape_node
				}
				qv, st = query.copy_text_origin(h, d, origin, sv)
				if owned { delete(sv, alloc) }
			}
			if st != .Ok {
				return (.Exceeded if h.err.kind == .Memory || h.err.kind == .Budget else .Failed), "failed to materialize XPath result", used
			}
			if emit == nil {
				query.release(h, qv)
			} else if !emit(emit_data, qv) {
				return .Stopped, "", used
			}
		}
		return .Done, "", used
	}

	if used >= max_steps { return .Exceeded, "XPath step budget exceeded", used }
	used += 1
	qv: query.Value
	st := query.Status.Ok
	#partial switch val.kind {
	case .Boolean:
		qv = query.bool_value(val.bool_val)
	case .Number:
		n := val.num_val
		if !math.is_nan(n) && !math.is_inf(n, 0) && math.trunc(n) == n && math.abs(n) < 9007199254740992.0 && !(n == 0 && math.sign_bit(n)) {
			qv = query.int_value(i64(n))
		} else {
			qv = query.double_value(n)
		}
	case .String:
		qv, st = query.text_value(h, val.str_val)
	}
	if st != .Ok {
		return (.Exceeded if h.err.kind == .Memory || h.err.kind == .Budget else .Failed), "failed to materialize XPath string", used
	}
	if emit == nil {
		query.release(h, qv)
	} else if !emit(emit_data, qv) {
		return .Stopped, "", used
	}
	return .Done, "", used
}

// Evaluates `prog` against a raw `tape.Document` and returns matched Element/Root `tape.Node_Index`es
// (used by XInclude `xpointer(...)` resolution without constructing a `query.Heap`).
@(require_results)
eval_nodes :: proc(
	prog: ^Program,
	doc: ^tape.Document,
	start_node := tape.ROOT,
	opts := Eval_Options{},
	allocator := context.allocator,
) -> (nodes: []tape.Node_Index, end: Eval_End, err_msg: string) {
	if prog == nil || doc == nil {
		return nil, .Failed, "invalid XPath arguments"
	}
	if .Cut in doc.flags || doc.partial != nil {
		return nil, .Tainted, ""
	}

	tree, val, _, rend, rmsg, _ := eval_root(prog, doc, start_node, opts, allocator)
	if rend != .Done {
		return nil, rend, rmsg
	}
	defer destroy_tree(&tree)
	defer destroy_val(&val, allocator)

	if val.kind != .Node_Set {
		return nil, .Failed, "XPath expression did not evaluate to a node-set"
	}
	count := 0
	for nid in val.nodes {
		n := &tree.nodes[nid]
		if (n.kind == .Element || n.kind == .Root) && n.tape_node != tape.NO_NODE {
			count += 1
		}
	}
	if count == 0 {
		return nil, .Done, ""
	}
	out, aerr := make([]tape.Node_Index, count, allocator)
	if aerr != nil {
		return nil, .Exceeded, "out of memory"
	}
	idx := 0
	for nid in val.nodes {
		n := &tree.nodes[nid]
		if (n.kind == .Element || n.kind == .Root) && n.tape_node != tape.NO_NODE {
			out[idx] = n.tape_node
			idx += 1
		}
	}
	return out, .Done, ""
}
