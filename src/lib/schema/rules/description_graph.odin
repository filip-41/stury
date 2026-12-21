// Schema IR graph traversal: `$ref` chain following, child enumeration, branch expansion, and kind queries.
package rules

import "base:runtime"
import "core:slice"

@(require_results)
node_bare :: proc "contextless" (n: ^Node) -> bool {
	return n.rules == {} &&
		n.array < 0 &&
		n.object < 0 &&
		n.attributes == 0 &&
		!n.has_enum &&
		n.const_of == nil &&
		len(n.any_of) == 0 &&
		len(n.all_of) == 0 &&
		len(n.one_of) == 0 &&
		n.not == nil &&
		n.cond == {} &&
		n.unevaluated_items == nil &&
		n.unevaluated_properties == nil &&
		!n.xsd_decimal &&
		!n.xsd_nillable &&
		n.xml_id_role == .None &&
		!n.xsd_calendar &&
		n.xsd_type_flags == {} &&
		n.xsd_builtin == 0
}

@(require_results)
ref_only :: proc "contextless" (n: ^Node, is_dynamic := false) -> bool {
	has_ref := (n.dynamic_ref != nil && n.ref == nil) if is_dynamic else (n.ref != nil && n.dynamic_ref == nil)
	return has_ref && n.kinds == EVERY_KIND && node_bare(n)
}

@(require_results)
ref_end :: proc "contextless" (d: ^Description, node: Node_Index) -> Node_Index {
	node := node
	hops := 0
	for ; node >= 0 && int(node) < len(d.nodes) && ref_only(&d.nodes[node]); hops += 1 {
		if hops == len(d.nodes) { return NONE }
		r, ok := d.nodes[node].ref.?
		if !ok { break }
		node = r
	}
	return node
}

@(private = "file")
append_object_children :: proc(o: ^Object, out: ^[dynamic]Node_Index) -> runtime.Allocator_Error {
	for x in o.members {
		if x.node != NONE { push_one(out, x.node) or_return }
	}
	for x in o.patterns {
		if x.node != NONE { push_one(out, x.node) or_return }
	}
	if o.additional != NONE { push_one(out, o.additional) or_return }
	if o.keys != NONE { push_one(out, o.keys) or_return }
	return nil
}

node_children :: proc(d: ^Description, n: ^Node, out: ^[dynamic]Node_Index, in_place: bool) -> runtime.Allocator_Error {
	push_many_checked(out, n.all_of) or_return
	push_many_checked(out, n.any_of) or_return
	push_many_checked(out, n.one_of) or_return
	for x in ([?]Maybe(Node_Index){n.not, n.cond.test, n.cond.then, n.cond.other, n.ref, n.dynamic_ref}) {
		if r, has := x.?; has && r != NONE { push_one(out, r) or_return }
	}
	if n.object >= 0 {
		o := &d.objects[n.object]
		for x in o.dependents {
			if r, has := x.node.?; has && r != NONE { push_one(out, r) or_return }
		}
		if !in_place { append_object_children(o, out) or_return }
	}
	if in_place { return nil }
	if ao, has_attrs := node_attributes(n); has_attrs {
		append_object_children(&d.objects[ao], out) or_return
	}
	for x in ([?]Maybe(Node_Index){n.unevaluated_items, n.unevaluated_properties}) {
		if r, has := x.?; has && r != NONE { push_one(out, r) or_return }
	}
	if n.array >= 0 {
		a := &d.arrays[n.array]
		push_many_checked(out, a.prefix) or_return
		if a.items != NONE { push_one(out, a.items) or_return }
		if r, has := a.contains.?; has && r != NONE { push_one(out, r) or_return }
	}
	return nil
}

// Expands `nodes` into branch node sets up to `limit` total branches.
// When `choices` is false, expands static refs, `allOf`, and `anyOf` only; when true, also expands
// `oneOf`, `if`/`then`/`else`, and dynamic `$dynamicRef`.
// On success (`complete == true`), the caller owns both the returned slice and every inner `[dynamic]Node_Index`
// (all allocated with `allocator`). Returns `(nil, false)` on limit exceeded or OOM with nothing leaked.
@(require_results)
branches :: proc(
	d: ^Description,
	nodes: []Node_Index,
	choices: bool,
	limit: int,
	allocator := context.allocator,
	scratch := context.allocator,
) -> (out: [][dynamic]Node_Index, complete: bool) {
	Open :: struct { nodes: [dynamic]Node_Index, next: int }
	join :: proc(o: ^Open, ids: ..Node_Index) -> runtime.Allocator_Error {
		for id in ids {
			if id != NONE && !slice.contains(o.nodes[:], id) {
				push_one(&o.nodes, id) or_return
			}
		}
		return nil
	}
	work := make([dynamic]Open, scratch)
	done := make([dynamic][dynamic]Node_Index, allocator)
	ways := make([dynamic][2]Node_Index, scratch)
	forks := make([dynamic]Open, scratch)
	next_forks := make([dynamic]Open, scratch)
	defer {
		for w in work { delete(w.nodes) }
		delete(work)
		for f in forks { delete(f.nodes) }
		delete(forks)
		for f in next_forks { delete(f.nodes) }
		delete(next_forks)
		delete(ways)
		if !complete {
			for x in done { delete(x) }
			delete(done)
		}
	}
	first := Open{nodes = make([dynamic]Node_Index, allocator)}
	if join(&first, ..nodes) != nil || push_one(&work, first) != nil {
		delete(first.nodes)
		return nil, false
	}
	for len(work) > 0 {
		if len(work) + len(done) > limit { return nil, false }
		cur := pop(&work)
		forked := false
		for cur.next < len(cur.nodes) && !forked {
			n := &d.nodes[cur.nodes[cur.next]]
			cur.next += 1
			if join(&cur, n.ref.? or_else NONE) != nil ||
				(.Dynamic_Static in n.spelled && join(&cur, n.dynamic_ref.? or_else NONE) != nil) ||
				join(&cur, ..n.all_of) != nil {
				delete(cur.nodes)
				return nil, false
			}
			clear(&forks)
			if push_one(&forks, cur) != nil {
				delete(cur.nodes)
				return nil, false
			}
			for split in 0 ..< (4 if choices else 1) {
				clear(&ways)
				switch split {
				case 0:
					for arm in n.any_of {
						if push_one(&ways, [2]Node_Index{arm, NONE}) != nil { return nil, false }
					}
				case 1:
					for arm in n.one_of {
						if push_one(&ways, [2]Node_Index{arm, NONE}) != nil { return nil, false }
					}
				case 2:
					if test, has := n.cond.test.?; has && (n.cond.then != nil || n.cond.other != nil) {
						if push_one(&ways, [2]Node_Index{test, n.cond.then.? or_else NONE}) != nil ||
							push_one(&ways, [2]Node_Index{n.cond.other.? or_else NONE, NONE}) != nil {
							return nil, false
						}
					}
				case 3:
					if target, has := n.dynamic_ref.?; has && .Dynamic_Static not_in n.spelled {
						if dynamic_targets(d, target, &ways) != nil { return nil, false }
					}
				}
				if len(ways) == 0 { continue }
				rem := limit - len(work) - len(done)
				if rem < 0 || len(forks) > rem / len(ways) { return nil, false }
				if len(ways) == 1 {
					for &f in forks {
						if join(&f, ..ways[0][:]) != nil { return nil, false }
					}
					forked = true
					continue
				}
				clear(&next_forks)
				for &f in forks {
					for &w in ways {
						cloned, cerr := slice.clone_to_dynamic(f.nodes[:], allocator)
						if cerr != nil || len(cloned) < len(f.nodes) {
							delete(cloned)
							return nil, false
						}
						fork := Open{nodes = cloned, next = f.next}
						if join(&fork, ..w[:]) != nil || push_one(&next_forks, fork) != nil {
							delete(fork.nodes)
							return nil, false
						}
					}
					delete(f.nodes)
					f.nodes = nil
				}
				clear(&forks)
				forks, next_forks = next_forks, forks
				forked = true
			}
			if forked {
				if reserve(&work, len(work) + len(forks)) != nil || cap(work) - len(work) < len(forks) { return nil, false }
				_, _ = append(&work, ..forks[:])
				clear(&forks)
			} else {
				cur = forks[0]
				clear(&forks)
			}
		}
		if !forked {
			if push_one(&done, cur.nodes) != nil {
				delete(cur.nodes)
				return nil, false
			}
		}
	}
	return done[:], true
}

// Appends every node carrying the same `$dynamicAnchor` name as `target` (or `target` itself when
// `fallback_self` is true and no matching anchor exists).
dynamic_anchor_targets :: proc(d: ^Description, target: Node_Index, out: ^[dynamic]Node_Index, fallback_self := true) -> runtime.Allocator_Error {
	start := len(out^)
	for x in d.anchors {
		if x.node != target { continue }
		for y in d.anchors {
			if y.name == x.name && !slice.contains(out[start:], y.node) {
				push_one(out, y.node) or_return
			}
		}
	}
	if fallback_self && len(out^) == start { push_one(out, target) or_return }
	return nil
}

@(private = "file")
dynamic_targets :: proc(d: ^Description, target: Node_Index, ways: ^[dynamic][2]Node_Index) -> runtime.Allocator_Error {
	ids: [dynamic]Node_Index
	ids.allocator = ways.allocator
	defer delete(ids)
	dynamic_anchor_targets(d, target, &ids, fallback_self = true) or_return
	for id in ids {
		push_one(ways, [2]Node_Index{id, NONE}) or_return
	}
	return nil
}

@(require_results)
kinds_of :: proc "contextless" (d: ^Description, ids: []Node_Index) -> Kinds {
	k := EVERY_KIND
	for id in ids {
		n := &d.nodes[id]
		k &= n.kinds + ({.Integer} if .Number in n.kinds else {})
	}
	return k
}

@(private = "file", require_results)
value_has_bytes :: proc "contextless" (v: Value) -> bool {
	stack: [64]Value
	sp := 1
	stack[0] = v
	for sp > 0 {
		sp -= 1
		cur := stack[sp]
		#partial switch x in cur {
		case Bytes:
			return true
		case []Value:
			for elem in x {
				if value_kind(elem) == .Bytes { return true }
				#partial switch _ in elem {
				case []Value, []Member_Value, Node_Ref:
					if sp == len(stack) { return true }
					stack[sp] = elem
					sp += 1
				}
			}
		case []Member_Value:
			for m in x {
				if value_kind(m.value) == .Bytes { return true }
				#partial switch _ in m.value {
				case []Value, []Member_Value, Node_Ref:
					if sp == len(stack) { return true }
					stack[sp] = m.value
					sp += 1
				}
			}
		case Node_Ref:
			if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { continue }
			t := x.doc.nodes[x.node]
			if t.kind == .Bytes { return true }
			if t.kind == .Array || t.kind == .Object {
				end := min(len(x.doc.nodes), int(x.node) + max(int(t.n), 1))
				for i in int(x.node) + 1 ..< end {
					if x.doc.nodes[i].kind == .Bytes { return true }
				}
			}
		}
	}
	return false
}

// Whether any node in `d` constrains or enumerates binary `.Bytes` values.
@(require_results)
description_uses_bytes :: proc "contextless" (d: ^Description) -> bool {
	for &n in d.nodes {
		if .Bytes in n.kinds && n.kinds != EVERY_KIND { return true }
		if n.has_enum {
			for v in n.enum_of {
				if value_has_bytes(v) { return true }
			}
		}
		if n.const_of != nil && value_has_bytes(n.const_of) { return true }
	}
	return false
}
