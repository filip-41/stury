package rules

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"

Kind :: enum u8 { Null, Bool, Integer, Number, String, Array, Object }
Kinds :: bit_set[Kind; u8]
EVERY_KIND :: Kinds{.Null, .Bool, .Integer, .Number, .String, .Array, .Object}
Node_Index :: distinct i32
NONE :: Node_Index(-1)
Markup_Node :: enum u8 { Any, Attribute, Element, Text }

Rules :: struct {
	minimum, maximum:                     string,
	multiple_of, pattern, format:         string,
	min_length, min_items, min_members:   u64,
	max_length, max_items, max_members:   Maybe(u64),
	unique:                               bool,
	assert_format, format_foreign:        bool,
	exclusive_minimum, exclusive_maximum: bool,
	read_only, write_only:                bool,
	markup:                               Markup_Node,
}

// `array` and `object` are raw indices into `Description.arrays` / `Description.objects`; `-1` means absent.
Node :: struct {
	rules:                  Rules,
	any_of, all_of, one_of: []Node_Index,
	enum_of, examples:      []Value,
	const_of, default_of:   Maybe(Value),
	description, title:     string,
	content_encoding:       string,
	content_media_type:     string,
	cond:                   Conditional,
	not, ref, dynamic_ref:  Maybe(Node_Index),
	unevaluated_items:      Maybe(Node_Index),
	unevaluated_properties: Maybe(Node_Index),
	array, object:          i32,
	resource:               Node_Index,
	kinds:                  Kinds,
	spelled:                Ref_Spellings,
	integer_spelled:        bool,
	has_enum:               bool,
	deprecated:             bool,
}

// Tracks how `$ref` / `$dynamicRef` / `$recursiveRef` were spelled on a node.
// `.Dynamic_Static` means `Node.dynamic_ref` carries a statically-resolved second reference
// alongside `Node.ref`, rather than a dynamically-scoped anchor lookup.
Ref_Spelling :: enum u8 { Ref_Dynamic, Ref_Recursive, Dynamic_Recursive, Dynamic_Static }
Ref_Spellings :: bit_set[Ref_Spelling; u8]

@(require_results)
ref_keyword :: proc "contextless" (n: ^Node) -> string {
	if .Ref_Dynamic in n.spelled { return "$dynamicRef" }
	if .Ref_Recursive in n.spelled { return "$recursiveRef" }
	return "$ref"
}

@(require_results)
dynamic_keyword :: proc "contextless" (n: ^Node) -> string {
	return "$recursiveRef" if .Dynamic_Recursive in n.spelled else "$dynamicRef"
}

Conditional :: struct { test, then, other: Maybe(Node_Index) }

Array :: struct {
	prefix:             []Node_Index,
	min_contains:       Maybe(u64),
	max_contains:       Maybe(u64),
	contains:           Maybe(Node_Index),
	items:              Node_Index,
	tuple:              bool,
	evaluates_contains: bool,
}

Object :: struct {
	members:      []Member,
	additional:   Node_Index,
	keys:         Node_Index,
	patterns:     []Pattern,
	dependents:   []Dependent,
	dependencies: bool,
}

Pattern :: struct { expression: string, node: Node_Index }
Dependent :: struct { name: string, required: []string, node: Maybe(Node_Index) }
Base :: struct { steps: []tape.Step, uri: string, owner: string, target: []tape.Step }
Anchor :: struct { name: string, resource, node: Node_Index }

Member :: struct {
	name:                    string,
	rules:                   Rules,
	node:                    Node_Index,
	required, only_required: bool,
}

when size_of(int) == 8 {
	#assert(size_of(Rules) == 160)
	#assert(size_of(Node) == 456)
	#assert(size_of(Array) == 64)
	#assert(size_of(Member) == 184)
}

// Compiled schema IR. Owned strings live in `texts` and child slices are allocated with `allocator`.
// `description_destroy` frees top-level slices and `texts` but does not recursively free nested
// `[]Value`/`[]Member_Value` inside `enum_of`, `const_of`, `default_of`, or `examples` (callers
// store borrowed `Node_Ref`/scalars or back them with an arena).
Description :: struct {
	nodes:     [dynamic]Node,
	arrays:    [dynamic]Array,
	objects:   [dynamic]Object,
	texts:     [dynamic]string,
	anchors:   [dynamic]Anchor,
	names:     map[Node_Index]string,
	root:      Node_Index,
	uri:       string,
	bases:     [dynamic]Base,
	allocator: runtime.Allocator,
}

description_destroy :: proc(d: ^Description) {
	if d == nil { return }
	a := d.allocator
	for n in d.nodes {
		delete(n.any_of, a)
		delete(n.enum_of, a)
		delete(n.examples, a)
		delete(n.all_of, a)
		delete(n.one_of, a)
	}
	for arr in d.arrays { delete(arr.prefix, a) }
	for o in d.objects {
		delete(o.members, a)
		delete(o.patterns, a)
		for x in o.dependents { delete(x.required, a) }
		delete(o.dependents, a)
	}
	for t in d.texts { delete(t, a) }
	for x in d.bases {
		delete(x.steps, a)
		delete(x.target, a)
	}
	delete(d.bases)
	delete(d.nodes)
	delete(d.arrays)
	delete(d.objects)
	delete(d.texts)
	delete(d.anchors)
	delete(d.names)
	d^ = {}
}

@(require_results)
ref_only :: proc "contextless" (n: ^Node) -> bool {
	return n.ref != nil &&
		n.kinds == EVERY_KIND &&
		n.rules == {} &&
		n.array < 0 &&
		n.object < 0 &&
		!n.has_enum &&
		n.const_of == nil &&
		len(n.any_of) == 0 &&
		len(n.all_of) == 0 &&
		len(n.one_of) == 0 &&
		n.not == nil &&
		n.cond == {} &&
		n.dynamic_ref == nil &&
		n.unevaluated_items == nil &&
		n.unevaluated_properties == nil
}

@(require_results)
ref_end :: proc "contextless" (d: ^Description, node: Node_Index) -> (Node_Index, int) {
	node := node
	hops := 0
	for ; node >= 0 && int(node) < len(d.nodes) && ref_only(&d.nodes[node]); hops += 1 {
		if hops == len(d.nodes) { return NONE, 0 }
		node = d.nodes[node].ref.?
	}
	return node, hops
}

node_children :: proc(d: ^Description, n: ^Node, out: ^[dynamic]Node_Index, in_place: bool) -> runtime.Allocator_Error {
	append(out, ..n.all_of) or_return
	append(out, ..n.any_of) or_return
	append(out, ..n.one_of) or_return
	for x in ([?]Maybe(Node_Index){n.not, n.cond.test, n.cond.then, n.cond.other, n.ref, n.dynamic_ref}) {
		if r, has := x.?; has && r != NONE { append(out, r) or_return }
	}
	if n.object >= 0 {
		o := &d.objects[n.object]
		for x in o.dependents {
			if r, has := x.node.?; has && r != NONE { append(out, r) or_return }
		}
		if !in_place {
			for x in o.members {
				if x.node != NONE { append(out, x.node) or_return }
			}
			for x in o.patterns {
				if x.node != NONE { append(out, x.node) or_return }
			}
			if o.additional != NONE { append(out, o.additional) or_return }
			if o.keys != NONE { append(out, o.keys) or_return }
		}
	}
	if in_place { return nil }
	for x in ([?]Maybe(Node_Index){n.unevaluated_items, n.unevaluated_properties}) {
		if r, has := x.?; has && r != NONE { append(out, r) or_return }
	}
	if n.array >= 0 {
		a := &d.arrays[n.array]
		append(out, ..a.prefix) or_return
		if a.items != NONE { append(out, a.items) or_return }
		if r, has := a.contains.?; has && r != NONE { append(out, r) or_return }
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
				append(&o.nodes, id) or_return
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
	if join(&first, ..nodes) != nil {
		delete(first.nodes)
		return nil, false
	}
	if _, err := append(&work, first); err != nil {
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
			if join(&cur, n.ref.? or_else NONE) != nil {
				delete(cur.nodes)
				return nil, false
			}
			if .Dynamic_Static in n.spelled {
				if join(&cur, n.dynamic_ref.? or_else NONE) != nil {
					delete(cur.nodes)
					return nil, false
				}
			}
			if join(&cur, ..n.all_of) != nil {
				delete(cur.nodes)
				return nil, false
			}
			clear(&forks)
			if _, err := append(&forks, cur); err != nil {
				delete(cur.nodes)
				return nil, false
			}
			for split in 0 ..< (4 if choices else 1) {
				clear(&ways)
				switch split {
				case 0:
					for arm in n.any_of {
						if _, err := append(&ways, [2]Node_Index{arm, NONE}); err != nil { return nil, false }
					}
				case 1:
					for arm in n.one_of {
						if _, err := append(&ways, [2]Node_Index{arm, NONE}); err != nil { return nil, false }
					}
				case 2:
					if test, has := n.cond.test.?; has && (n.cond.then != nil || n.cond.other != nil) {
						if _, err := append(
							&ways,
							[2]Node_Index{test, n.cond.then.? or_else NONE},
							[2]Node_Index{n.cond.other.? or_else NONE, NONE},
						); err != nil {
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
						if cerr != nil { return nil, false }
						fork := Open{nodes = cloned, next = f.next}
						if join(&fork, ..w[:]) != nil {
							delete(fork.nodes)
							return nil, false
						}
						if _, err := append(&next_forks, fork); err != nil {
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
			if _, err := append(&done, cur.nodes); err != nil {
				delete(cur.nodes)
				return nil, false
			}
		}
	}
	return done[:], true
}

@(private = "file")
dynamic_targets :: proc(d: ^Description, target: Node_Index, ways: ^[dynamic][2]Node_Index) -> runtime.Allocator_Error {
	for x in d.anchors {
		if x.node != target { continue }
		for y in d.anchors {
			pair := [2]Node_Index{y.node, NONE}
			if y.name == x.name && !slice.contains(ways[:], pair) {
				append(ways, pair) or_return
			}
		}
	}
	if len(ways) == 0 { append(ways, [2]Node_Index{target, NONE}) or_return }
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
