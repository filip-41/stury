// Odin code generation: schema IR settling, conjunction merging, node classification, and nullability solver.
package gen

import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strconv"
import "core:strings"
import "stury:lib/schema/rules"

@(private, optimization_mode = "favor_size")
odin_target :: proc(s: ^Source, i: rules.Node_Index) -> rules.Node_Index {
	end, _ := rules.ref_end(s.d, i)
	if end == rules.NONE && i != rules.NONE { odin_refuse(s, "$ref") }
	return end
}

@(private, optimization_mode = "favor_size")
kinds_apart :: proc "contextless" (s: ^Source, kinds: rules.Kinds) -> rules.Kinds {
	k := kinds - {.Null}
	if !s.has_bytes { k -= {.Bytes} }
	return k - {.Integer} if .Number in k else k
}

// `kinds` with `.Integer`, which every number may be.
@(private, optimization_mode = "favor_size")
widened :: proc "contextless" (kinds: rules.Kinds) -> rules.Kinds {
	return kinds + {.Integer} if .Number in kinds else kinds
}

@(private, optimization_mode = "favor_size")
is_plain_node :: proc "contextless" (x: ^rules.Node) -> bool {
	return x.rules == {} && x.array < 0 && x.object < 0 && !x.integer_spelled && !x.has_enum && x.const_of == nil &&
		len(x.any_of) == 0 && len(x.all_of) == 0 && len(x.one_of) == 0 && x.not == nil && x.cond == {} &&
		x.ref == nil && x.dynamic_ref == nil && x.unevaluated_items == nil && x.unevaluated_properties == nil
}

@(private, optimization_mode = "favor_size")
kinds_only :: proc(s: ^Source, at: rules.Node_Index) -> (rules.Kinds, bool) {
	i := odin_target(s, at)
	if i == rules.NONE { return {}, false }
	x := &s.d.nodes[i]
	return x.kinds, is_plain_node(x)
}

@(private, optimization_mode = "favor_size")
unspelled :: proc "contextless" (n: ^rules.Node) -> string {
	switch {
	case n.integer_spelled: return "type"
	case n.unevaluated_items != nil: return "unevaluatedItems"
	case n.unevaluated_properties != nil: return "unevaluatedProperties"
	case n.rules.markup != .Any: return "xml"
	case (len(n.any_of) > 0 || len(n.one_of) > 0) && (n.kinds != rules.EVERY_KIND || n.rules != {} || n.array >= 0 || n.object >= 0 || n.has_enum || n.const_of != nil):
		return "anyOf" if len(n.any_of) > 0 else "oneOf"
	case len(n.any_of) > 0 && len(n.one_of) > 0: return "oneOf"
	}
	return ""
}

// Whether `pattern` has leading or trailing whitespace that `model`'s tag parser would strip.
@(private, optimization_mode = "favor_size")
pattern_judged :: proc(p: string) -> bool {
	return p != "" && strings.trim_space(p) != p
}

// Whether `n` has non-enum rules that must be enforced by a registered schema fragment.
@(private, optimization_mode = "favor_size")
node_judged :: proc(s: ^Source, n: ^rules.Node) -> bool {
	if n.not != nil || n.cond != {} || (.String in n.kinds && pattern_judged(n.rules.pattern)) { return true }
	if n.array >= 0 && .Array in n.kinds && s.d.arrays[n.array].contains != nil { return true }
	if n.object >= 0 && .Object in n.kinds {
		o := s.d.objects[n.object]
		return o.keys != rules.NONE || len(o.patterns) > 0 || len(o.dependents) > 0
	}
	return false
}

@(private, optimization_mode = "favor_size")
names_node :: proc(s: ^Source, o: rules.Object) -> rules.Node_Index {
	b := strings.builder_make(s.a)
	emitted := 0
	for m in o.members {
		if m.only_required { continue }
		strings.write_string(&b, "|" if emitted > 0 else "^(?:")
		for c in m.name {
			if strings.contains_rune(`\^$.|?*+()[]{}/`, c) { strings.write_byte(&b, '\\') }
			strings.write_rune(&b, c)
		}
		emitted += 1
	}
	if emitted > 0 { strings.write_string(&b, ")$") }
	for p in o.patterns { odin_put(&b, "|(?:" if strings.builder_len(b) > 0 else "(?:", p.expression, ")") }
	return node_added(s, rules.Node{kinds = {.String}, array = -1, object = -1, rules = {pattern = strings.to_string(b)}})
}

@(private, optimization_mode = "favor_size")
settled :: proc(s: ^Source, i: rules.Node_Index) -> rules.Node_Index {
	if i == rules.NONE || s.refused.kind != .None { return i }
	n := &s.d.nodes[i]
	has_all_of := len(n.all_of) > 0
	conjunction := has_all_of || n.ref != nil || n.dynamic_ref != nil
	if !conjunction && n.not == nil && n.unevaluated_items == nil && n.unevaluated_properties == nil { return i }
	if j, known := s.settled_of[i]; known { return j }
	conjuncts := []rules.Node_Index{i}
	if conjunction {
		roots := make([dynamic]rules.Node_Index, 0, 4, s.a)
		if _, aerr := append(&roots, i); aerr != nil { return i }
		for grown := true; grown; {
			ways, complete := rules.branches(s.d, roots[:], false, 1, s.a, s.a)
			if !complete || len(ways) != 1 { odin_refuse(s, "allOf" if has_all_of else "$ref"); return i }
			conjuncts, grown = ways[0][:], false
			for c in conjuncts {
				if s.d.nodes[c].dynamic_ref == nil { continue }
				end := dynamic_end(s, &s.d.nodes[c])
				if end == rules.NONE { return i }
				if !slice.contains(conjuncts, end) {
					if _, aerr := append(&roots, end); aerr != nil { return i }
					grown = true
				}
			}
		}
	}
	ibuf: [24]u8 = ---
	ks: string
	if len(conjuncts) == 1 {
		ks = strings.concatenate({strconv.write_int(ibuf[:], i64(conjuncts[0]), 10), ","}, s.a)
	} else {
		key := strings.builder_make(s.a)
		sorted := slice.clone(conjuncts, s.a)
		base_sort.ordered(sorted)
		for c in sorted { odin_put(&key, strconv.write_int(ibuf[:], i64(c), 10), ",") }
		ks = strings.to_string(key)
	}
	j, joined := s.joined[ks]
	if !joined { j = joined_node(s, i, conjuncts, conjunction); s.joined[ks] = j }
	if s.refused.kind == .None { s.settled_of[i] = j }
	return j
}

@(private = "file", optimization_mode = "favor_size")
dynamic_end :: proc(s: ^Source, n: ^rules.Node) -> rules.Node_Index {
	end := n.dynamic_ref.?
	if .Dynamic_Static in n.spelled { return end }
	for a in s.d.anchors {
		for b in s.d.anchors {
			if a.node == end && b.name == a.name && b.node != end {
				odin_refuse(s, rules.dynamic_keyword(n))
				return rules.NONE
			}
		}
	}
	return end
}

@(private = "file", optimization_mode = "favor_size")
joined_node :: proc(s: ^Source, top: rules.Node_Index, conjuncts: []rules.Node_Index, conjunction: bool) -> rules.Node_Index {
	t := s.d.nodes[top]
	out := rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, any_of = nil if conjunction else t.any_of, description = t.description, title = t.title, resource = t.resource}
	arrays, objects := make([dynamic]i32, s.a), make([dynamic]i32, s.a)
	for c in conjuncts {
		x := &s.d.nodes[c]
		tmp := rules.Node{rules = out.rules}
		clash := ""
		out.rules, clash = rules.merged(&tmp, x.rules)
		out.kinds &= widened(x.kinds)
		out.integer_spelled ||= x.integer_spelled
		if x.content_encoding != "" { out.content_encoding = x.content_encoding }
		if x.array >= 0 && !slice.contains(arrays[:], x.array) { append(&arrays, x.array) }
		if x.object >= 0 && !slice.contains(objects[:], x.object) { append(&objects, x.object) }
		if not, has := x.not.?; has {
			if kinds, plain := kinds_only(s, not); plain {
				if .Integer in kinds && .Number not_in kinds && .Number in out.kinds { clash = "not" }
				out.kinds -= widened(kinds)
			} else {
				if out.not != nil { clash = "not" }
				out.not = not
			}
		}
		if x.has_enum || x.const_of != nil {
			if out.has_enum || out.const_of != nil { clash = "enum" }
			out.has_enum, out.enum_of, out.const_of = x.has_enum, x.enum_of, x.const_of
		}
		if len(x.one_of) > 0 { if len(out.one_of) > 0 { clash = "oneOf" }; out.one_of = x.one_of }
		if x.cond != {} { if out.cond != {} { clash = "if" }; out.cond = x.cond }
		if c != top && x.unevaluated_items != nil { clash = "unevaluatedItems" } else if c != top && x.unevaluated_properties != nil { clash = "unevaluatedProperties" }
		if clash != "" { odin_refuse(s, clash); return top }
	}
	if .Array in out.kinds && len(arrays) > 0 {
		out.array = arrays[0]
		if len(arrays) > 1 {
			items := make([dynamic]rules.Node_Index, s.a)
			for a in arrays {
				x := s.d.arrays[a]
				if len(x.keys) > 0 { odin_refuse(s, "primaryKey" if x.keys[0].primary else "uniqueKeys"); return top }
				if len(x.prefix) > 0 || x.contains != nil { odin_refuse(s, "prefixItems" if len(x.prefix) > 0 else "contains"); return top }
				if x.items != rules.NONE { append(&items, x.items) }
			}
			out.array = add_block(&s.d.arrays, rules.Array{items = joined_of(s, items[:])})
		}
	}
	if .Object in out.kinds && len(objects) > 0 {
		out.object = objects[0] if len(objects) == 1 else joined_object(s, objects[:])
		if s.refused.kind != .None { return top }
	}
	keyword := "unevaluatedProperties" if t.unevaluated_properties != nil else "unevaluatedItems" if t.unevaluated_items != nil else ""
	if keyword != "" && (len(out.any_of) > 0 || len(out.one_of) > 0 || out.cond != {} || out.not != nil) { odin_refuse(s, keyword); return top }
	if u, has := t.unevaluated_properties.?; has && .Object in out.kinds {
		o := s.d.objects[out.object] if out.object >= 0 else rules.Object{additional = rules.NONE, keys = rules.NONE}
		if o.additional == rules.NONE { o.additional = u; out.object = add_block(&s.d.objects, o) }
	}
	if u, has := t.unevaluated_items.?; has && .Array in out.kinds {
		a := s.d.arrays[out.array] if out.array >= 0 else rules.Array{items = rules.NONE}
		if a.items == rules.NONE { a.items = u; out.array = add_block(&s.d.arrays, a) }
	}
	idx := node_added(s, out)
	if idx != rules.NONE { if name, named := s.d.names[top]; named { s.d.names[idx] = name } }
	return idx
}

@(private = "file", optimization_mode = "favor_size")
joined_object :: proc(s: ^Source, objects: []i32) -> i32 {
	members := make([dynamic]rules.Member, s.a)
	named := make(map[string]int, 16, s.a)
	keys, others := make([dynamic]rules.Node_Index, s.a), make([dynamic]rules.Node_Index, s.a)
	patterns := make([dynamic]rules.Pattern, s.a)
	dependents := make([dynamic]rules.Dependent, s.a)
	for i in objects {
		o := s.d.objects[i]
		for m in o.members {
			at, seen := named[m.name]
			if !seen {
				at = len(members)
				if _, aerr := append(&members, rules.Member{name = m.name, node = rules.NONE, only_required = true}); aerr != nil { return -1 }
				named[m.name] = at
			}
			x := &members[at]
			x.required ||= m.required
			if m.only_required { continue }
			x.node = m.node if x.only_required else joined_of(s, {x.node, m.node})
			x.only_required = false
		}
		if o.keys != rules.NONE { append(&keys, o.keys) }
		for p in o.patterns {
			found := false
			for &ep in patterns {
				if ep.expression == p.expression { ep.node, found = joined_of(s, {ep.node, p.node}), true; break }
			}
			if !found { append(&patterns, p) }
		}
		for dep in o.dependents {
			merged := false
			for &ed in dependents {
				if ed.name != dep.name { continue }
				if len(dep.required) > 0 {
					reqs := slice.clone_to_dynamic(ed.required, s.a)
					for r in dep.required { if !slice.contains(reqs[:], r) { append(&reqs, r) } }
					ed.required = reqs[:]
				}
				if dn, has := dep.node.?; has {
					if en, has_e := ed.node.?; has_e { ed.node = joined_of(s, {en, dn}) } else { ed.node = dn }
				}
				merged = true
				break
			}
			if !merged { append(&dependents, dep) }
		}
	}
	for i in objects {
		o := s.d.objects[i]
		if o.additional == rules.NONE { continue }
		if len(o.patterns) < len(patterns) { odin_refuse(s, "additionalProperties"); return -1 }
		clear(&named)
		for om in o.members { if !om.only_required { named[om.name] = 0 } }
		for m in members { if m.name not_in named { odin_refuse(s, "additionalProperties"); return -1 } }
		append(&others, o.additional)
	}
	out := rules.Object{members = members[:], additional = joined_of(s, others[:]), keys = joined_of(s, keys[:]), patterns = patterns[:], dependents = dependents[:]}
	return add_block(&s.d.objects, out)
}

@(private = "file", optimization_mode = "favor_size")
joined_of :: proc(s: ^Source, nodes: []rules.Node_Index) -> rules.Node_Index {
	if len(nodes) == 0 { return rules.NONE }
	if len(nodes) == 1 { return nodes[0] }
	return node_added(s, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, all_of = slice.clone(nodes, s.a)})
}

@(private, optimization_mode = "favor_size")
node_added :: proc(s: ^Source, n: rules.Node) -> rules.Node_Index {
	if _, err := append(&s.d.nodes, n); err != nil { return rules.NONE }
	return rules.Node_Index(len(s.d.nodes) - 1)
}

@(private, optimization_mode = "favor_size")
add_block :: proc(blocks: ^[dynamic]$T, x: T) -> i32 {
	if _, err := append(blocks, x); err != nil { return -1 }
	return i32(len(blocks) - 1)
}

@(private)
Null_State :: enum u8 { Busy, No, Yes }

// A node waiting on the answers of the nodes it names, `i` its settled node, and `k` its next `anyOf` or `oneOf` arm.
@(private)
Null_Frame :: struct { at, i: rules.Node_Index, k, taken: int, any_hit: bool }

// Whether a value of `at` may be null, settled once per node on a heap stack. A node met again while its own answer
// is pending (a cycle) is taken not to.
@(private, optimization_mode = "favor_size")
takes_null :: proc(s: ^Source, at: rules.Node_Index) -> bool {
	push :: proc(s: ^Source, at: rules.Node_Index) {
		s.nulls[at] = .Busy
		append(&s.null_frames, Null_Frame{at = at, i = settled(s, odin_target(s, at))})
	}
	if state, known := s.nulls[at]; known { return state == .Yes }
	push(s, at)
	for len(s.null_frames) > 0 && !s.memory.refused {
		f := &s.null_frames[len(s.null_frames) - 1]
		if need, value, done := null_step(s, f); done {
			s.nulls[f.at] = .Yes if value else .No
			pop(&s.null_frames)
		} else {
			push(s, need)
		}
	}
	return s.nulls[at] == .Yes
}

// The answer of `f`, or a node it needs whose answer is not known yet. The questions before the arms are asked again
// on each call, as their answers are known by then.
@(private = "file", optimization_mode = "favor_size")
null_step :: proc(s: ^Source, f: ^Null_Frame) -> (need: rules.Node_Index, value, done: bool) {
	if f.i == rules.NONE { return 0, true, true }
	n := &s.d.nodes[f.i]
	if .Null not_in n.kinds { return 0, false, true }
	if x, has := n.not.?; has {
		state, known := s.nulls[x]
		if !known { return x, false, false }
		if state == .Yes { return 0, false, true }
	}
	if test, has := n.cond.test.?; has {
		state, known := s.nulls[test]
		if !known { return test, false, false }
		if x, set := (n.cond.then if state == .Yes else n.cond.other).?; set {
			branch, answered := s.nulls[x]
			if !answered { return x, false, false }
			if branch != .Yes { return 0, false, true }
		}
	}
	if c, has := n.const_of.?; has && rules.value_kind(c) != .Null { return 0, false, true }
	if n.has_enum {
		has_null := false
		for v in n.enum_of { if rules.value_kind(v) == .Null { has_null = true; break } }
		if !has_null { return 0, false, true }
	}
	for ; f.k < len(n.any_of); f.k += 1 {
		state, known := s.nulls[n.any_of[f.k]]
		if !known { return n.any_of[f.k], false, false }
		if state == .Yes { f.k = len(n.any_of); f.any_hit = true; break }
	}
	if len(n.any_of) > 0 && !f.any_hit { return 0, false, true }
	for ; f.k < len(n.any_of) + len(n.one_of); f.k += 1 {
		x := n.one_of[f.k - len(n.any_of)]
		state, known := s.nulls[x]
		if !known { return x, false, false }
		f.taken += int(state == .Yes)
	}
	return 0, len(n.one_of) == 0 || f.taken == 1, true
}
