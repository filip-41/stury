package rules

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"

Kind :: enum u8 { Null, Bool, Integer, Number, String, Bytes, Array, Object }
Kinds :: bit_set[Kind; u8]
EVERY_JSON_KIND :: Kinds{.Null, .Bool, .Integer, .Number, .String, .Array, .Object}
EVERY_KIND :: Kinds{.Null, .Bool, .Integer, .Number, .String, .Bytes, .Array, .Object}
Node_Index :: distinct i32
NONE :: Node_Index(-1)
Markup_Node :: enum u8 { Any, Attribute, Element, Text }

Scalar_Kind :: enum u8 {
	None,
	Int8,
	Int16,
	Int32,
	Int64,
	UInt8,
	UInt16,
	UInt32,
	UInt64,
	F16,
	F32,
	F64,
	Decimal,
	Date,
	Time,
	Timestamp,
}

// Compact optional physical/logical scalar type metadata preserved alongside validation rules.
Scalar_Type :: struct {
	kind:      Scalar_Kind,
	with_tz:   bool,
	precision: u8,
	scale:     u8,
}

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
// `attributes` is a 1-based index (`1 + obj_idx`) into `Description.objects`; `0` means absent (zero-init safe).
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
	attributes:             i32,
	resource:               Node_Index,
	kinds:                  Kinds,
	spelled:                Ref_Spellings,
	integer_spelled:        bool,
	has_enum:               bool,
	deprecated:             bool,
	scalar:                 Scalar_Type,
}

// Returns the raw index into `Description.objects` for `n`'s XML attribute object block, if present.
@(require_results)
node_attributes :: #force_inline proc "contextless" (n: ^Node) -> (i32, bool) {
	if n == nil || n.attributes <= 0 { return -1, false }
	return n.attributes - 1, true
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

// Primary or unique column-tuple key constraint on an array of objects.
Key_Constraint :: struct {
	members: []string,
	primary: bool,
}

Array :: struct {
	prefix:             []Node_Index,
	keys:               []Key_Constraint,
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
Named_Root :: struct { name: string, node: Node_Index }

Json_Schema_Ext :: struct {
	schema_uri: string,
}

Sql_Table_Ext :: struct {
	schema_name: string,
	table_name:  string,
}

// One symbol position in an ordered XML content model (Glushkov NFA or flat linear sequence).
Xml_Particle :: struct {
	name:        string, // child element local name (empty when `is_any` is true)
	follow_mask: u64,    // Glushkov mode: bitmask of reachable next positions
	min_occ:     u32,    // Linear mode: minimum consecutive occurrences of this element
	max_occ:     u32,    // Linear mode: maximum consecutive occurrences (`max(u32)` = unbounded)
	prev_req:    i32,    // Linear mode: index of last required element strictly before this slot (`-1` if none)
	is_any:      bool,   // Glushkov mode: true for `xs:any` wildcard position
}

// Ordered child-element content model for one `Description.objects` index.
// Uses a 64-state Glushkov NFA by default (`!linear`), or an O(N) linear sequence automaton (`linear == true`)
// for flat distinct-element sequences that exceed 64 NFA positions (e.g., wide XSDs or large bounded repeats).
Xml_Content_Model :: struct {
	object:      i32,            // index into `Description.objects`
	particles:   []Xml_Particle, // NFA positions (<= 64 when `!linear`) or flat sequence slots (`linear`)
	first_mask:  u64,            // Glushkov mode: valid first-child positions
	accept_mask: u64,            // Glushkov mode: valid last-child positions
	last_req:    i32,            // Linear mode: index of last required slot (`-1` if all optional)
	nullable:    bool,           // true if zero child elements satisfy the content model
	mixed:       bool,           // true if `#text` interleaving is allowed (ignored by element-order NFA)
	linear:      bool,           // true for O(N) flat distinct-element sequence mode
}

Xml_Schema_Ext :: struct {
	target_namespace: string,
	content_models:   []Xml_Content_Model,
}

// Returns the ordered `Xml_Content_Model` attached to `Description.objects[obj_idx]`, if any.
@(require_results)
xml_content_model_for :: proc "contextless" (d: ^Description, obj_idx: i32) -> (cm: Xml_Content_Model, found: bool) {
	if d == nil || obj_idx < 0 { return {}, false }
	xext, is_xml := d.ext.(Xml_Schema_Ext)
	if !is_xml { return {}, false }
	for m in xext.content_models {
		if m.object == obj_idx { return m, true }
	}
	return {}, false
}

// Reports whether two `Xml_Content_Model`s define identical child-element ordering constraints (ignoring `object` index).
@(require_results)
xml_content_model_equal :: proc "contextless" (a, b: ^Xml_Content_Model) -> bool {
	if a.linear != b.linear || a.nullable != b.nullable || a.mixed != b.mixed || len(a.particles) != len(b.particles) {
		return false
	}
	if a.linear {
		if a.last_req != b.last_req { return false }
		for pa, i in a.particles {
			pb := b.particles[i]
			if pa.name != pb.name || pa.min_occ != pb.min_occ || pa.max_occ != pb.max_occ || pa.prev_req != pb.prev_req {
				return false
			}
		}
		return true
	}
	if a.first_mask != b.first_mask || a.accept_mask != b.accept_mask { return false }
	for pa, i in a.particles {
		pb := b.particles[i]
		if pa.is_any != pb.is_any || pa.name != pb.name || pa.follow_mask != pb.follow_mask {
			return false
		}
	}
	return true
}

// Optional typed dialect extension attached to a `Description`.
Dialect_Ext :: union {
	Json_Schema_Ext,
	Sql_Table_Ext,
	Xml_Schema_Ext,
}

Member :: struct {
	name:                    string,
	node:                    Node_Index,
	required, only_required: bool,
}

when size_of(int) == 8 {
	#assert(size_of(Scalar_Type) == 4)
	#assert(size_of(Rules) == 160)
	#assert(size_of(Node) == 464)
	#assert(size_of(Array) == 80)
	#assert(size_of(Member) == 24)
}

// Compiled schema IR. Owned strings live in `texts`, deep-cloned owned `Value` trees live in `owned_values`,
// and child slices are allocated with `allocator`.
Description :: struct {
	nodes:        [dynamic]Node,
	arrays:       [dynamic]Array,
	objects:      [dynamic]Object,
	texts:        [dynamic]string,
	anchors:      [dynamic]Anchor,
	names:        map[Node_Index]string,
	roots:        [dynamic]Named_Root,
	root:         Node_Index,
	uri:          string,
	bases:        [dynamic]Base,
	ext:          Dialect_Ext,
	owned_values: [dynamic]Value,
	allocator:    runtime.Allocator,
}

// Looks up a named root / component by name.
@(require_results)
find_root :: proc "contextless" (d: ^Description, name: string) -> (Node_Index, bool) {
	if d == nil { return NONE, false }
	for r in d.roots {
		if r.name == name { return r.node, true }
	}
	return NONE, false
}

// Rebinds every container allocator in `d` to `allocator`.
description_set_allocator :: proc(d: ^Description, allocator: runtime.Allocator) {
	d.nodes.allocator = allocator
	d.arrays.allocator = allocator
	d.objects.allocator = allocator
	d.texts.allocator = allocator
	d.anchors.allocator = allocator
	d.names.allocator = allocator
	d.roots.allocator = allocator
	d.bases.allocator = allocator
	d.owned_values.allocator = allocator
	d.allocator = allocator
}

// Initializes an empty `Description` bound to `allocator` with `root = NONE`.
@(require_results)
description_init :: proc(allocator := context.allocator) -> (d: Description) {
	d.root = NONE
	description_set_allocator(&d, allocator)
	return d
}

// Frees owned slice fields on `n` using `allocator` and resets them to `nil`.
node_destroy_slices :: proc(n: ^Node, allocator: runtime.Allocator) {
	if raw_data(n.any_of) != nil { delete(n.any_of, allocator) }
	if raw_data(n.enum_of) != nil { delete(n.enum_of, allocator) }
	if raw_data(n.examples) != nil { delete(n.examples, allocator) }
	if raw_data(n.all_of) != nil { delete(n.all_of, allocator) }
	if raw_data(n.one_of) != nil { delete(n.one_of, allocator) }
	n.any_of, n.enum_of, n.examples, n.all_of, n.one_of = nil, nil, nil, nil, nil
}

description_destroy :: proc(d: ^Description) {
	if d == nil { return }
	a := d.allocator
	for &n in d.nodes {
		node_destroy_slices(&n, a)
	}
	for &arr in d.arrays {
		if raw_data(arr.prefix) != nil { delete(arr.prefix, a) }
		if raw_data(arr.keys) != nil {
			for k in arr.keys { if raw_data(k.members) != nil { delete(k.members, a) } }
			delete(arr.keys, a)
		}
	}
	for &o in d.objects {
		if raw_data(o.members) != nil { delete(o.members, a) }
		if raw_data(o.patterns) != nil { delete(o.patterns, a) }
		if raw_data(o.dependents) != nil {
			for x in o.dependents { if raw_data(x.required) != nil { delete(x.required, a) } }
			delete(o.dependents, a)
		}
	}
	for t in d.texts { if raw_data(t) != nil { delete(t, a) } }
	for x in d.bases {
		if raw_data(x.steps) != nil { delete(x.steps, a) }
		if raw_data(x.target) != nil { delete(x.target, a) }
	}
	for &v in d.owned_values { value_destroy(&v, a) }
	if xext, is_xml := d.ext.(Xml_Schema_Ext); is_xml {
		for cm in xext.content_models {
			if raw_data(cm.particles) != nil { delete(cm.particles, a) }
		}
		if raw_data(xext.content_models) != nil { delete(xext.content_models, a) }
	}
	if cap(d.owned_values) > 0 { delete(d.owned_values) }
	if cap(d.bases) > 0 { delete(d.bases) }
	if cap(d.roots) > 0 { delete(d.roots) }
	if cap(d.nodes) > 0 { delete(d.nodes) }
	if cap(d.arrays) > 0 { delete(d.arrays) }
	if cap(d.objects) > 0 { delete(d.objects) }
	if cap(d.texts) > 0 { delete(d.texts) }
	if cap(d.anchors) > 0 { delete(d.anchors) }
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
		n.attributes == 0 &&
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
		r, ok := d.nodes[node].ref.?
		if !ok { break }
		node = r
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
	if ao, has_attrs := node_attributes(n); has_attrs {
		o := &d.objects[ao]
		for x in o.members {
			if x.node != NONE { append(out, x.node) or_return }
		}
		for x in o.patterns {
			if x.node != NONE { append(out, x.node) or_return }
		}
		if o.additional != NONE { append(out, o.additional) or_return }
		if o.keys != NONE { append(out, o.keys) or_return }
	}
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

// Reports whether any node in `d` explicitly constrains or enumerates binary `.Bytes` values.
@(require_results)
description_uses_bytes :: proc "contextless" (d: ^Description) -> bool {
	for &n in d.nodes {
		if .Bytes in n.kinds && n.kinds != EVERY_KIND { return true }
		if n.has_enum {
			for v in n.enum_of {
				if value_kind(v) == .Bytes { return true }
			}
		}
		if c, has := n.const_of.?; has && value_kind(c) == .Bytes { return true }
	}
	return false
}
