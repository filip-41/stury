package ops_diff

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/core/tape"

// Semantic value classification, member/element collection, and iterative exact equality over `tape.Document` nodes
// (including virtual grouped arrays for XML/HTML `.Group` repeated elements).

@(private)
Class :: enum u8 {
	Null,
	Bool,
	Number,
	String,
	Bytes,
	Array,
	Object,
}

// A semantic value on one side of a diff: either a concrete `node`, or a virtual array `group` of 2+ nodes produced by
// repeated sibling keys under `tape.Duplicates.Group` (XML/HTML).
@(private)
Val :: struct {
	node:  tape.Node_Index,
	group: []tape.Node_Index,
}

@(private)
val_node :: #force_inline proc "contextless" (at: tape.Node_Index) -> Val {
	return {node = at}
}

@(private)
val_empty :: #force_inline proc "contextless" (v: Val) -> bool {
	return v.node == tape.NO_NODE && len(v.group) == 0
}

@(private)
val_first_node :: #force_inline proc "contextless" (v: Val) -> tape.Node_Index {
	return v.group[0] if len(v.group) > 0 else v.node
}

@(private)
is_grouped :: #force_inline proc "contextless" (doc: ^tape.Document) -> bool {
	return doc.format != nil && doc.format.dups == .Group
}

// Invariant: `at` is a valid index in `doc.nodes`.
@(private)
class_of :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> Class #no_bounds_check {
	#partial switch doc.nodes[at].kind {
	case .False, .True:
		return .Bool
	case .Number:
		return .Number
	case .String, .Plain:
		return .String
	case .Bytes:
		return .Bytes
	case .Array:
		return .Array
	case .Object:
		return .Object
	}
	return .Null
}

// Invariant: when `len(v.group) == 0`, `v.node` is a valid index in `doc.nodes`.
@(private)
val_class :: #force_inline proc "contextless" (doc: ^tape.Document, v: Val) -> Class #no_bounds_check {
	if len(v.group) > 0 {
		return .Array
	}
	return class_of(doc, v.node)
}

// Reads the decoded text of token `t` of `doc` (used for scalar nodes and tabular header keys).
// Invariant: `t`'s span lies within `doc.src` (or `doc.ext.held`).
@(private, require_results)
read_token_text :: #force_inline proc(doc: ^tape.Document, t: tape.Token, buf: []u8, alloc: runtime.Allocator) -> (text: string, owned: []u8, ok: bool) {
	s, own, st := tape.decode_text(doc, t, buf, alloc)
	return s, own, st == .Ok
}

@(private, require_results)
read_member_key :: #force_inline proc(d: ^Differ, side: int, c: tape.Children, k_node: tape.Node_Index, buf: []u8) -> (string, []u8, Class, bool) #no_bounds_check {
	doc := d.docs[side]
	if k_node != tape.NO_NODE {
		s, owned, ok := read_token_text(doc, doc.nodes[k_node], buf, d.scratch)
		kk := Class.String if intrinsics.expect(u8(doc.nodes[k_node].kind) - u8(tape.Kind.String) <= 1, true) else class_of(doc, k_node)
		return s, owned, kk, ok
	}
	s, owned, ok := read_token_text(doc, tape.cell_key(d.readers[side], c), buf, d.scratch)
	return s, owned, .String, ok
}

// Looks up member `name` of object `obj` on `side` (optionally requiring semantic key class `kind`). Under
// `tape.Duplicates.Group` (XML/HTML), a single occurrence returns `Val{node = child}`, and 2+ occurrences return
// `Val{node = tape.NO_NODE, group = items}` in `d.scratch`.
@(private, require_results)
member_val :: proc(d: ^Differ, side: int, obj: tape.Node_Index, name: string, match_kind := false, kind := Class.String) -> (v: Val, found: bool, err: Error) #no_bounds_check {
	doc := d.docs[side]
	if !is_grouped(doc) {
		at, p := tape.member(d.readers[side], obj, name)
		if p != .Found {
			return {}, false, nil
		}
		if !match_kind || intrinsics.expect(kind == .String && at > 0 && u8(doc.nodes[at - 1].kind) - u8(tape.Kind.String) <= 1, true) {
			return {node = at}, true, nil
		}
		found_kind := class_of(doc, at - 1) if (at > 0 && doc.nodes[at - 1].role == .Key) else Class.String
		if found_kind == kind {
			return {node = at}, true, nil
		}
		mv, ok := member_val_by_kind(d, side, obj, name, kind)
		return mv, ok, nil
	}
	c, p := tape.named(d.readers[side], obj, name)
	if p != .Found {
		return {}, false, nil
	}
	first, ok1 := next_matching(d.readers[side], doc, &c, match_kind, kind)
	if !ok1 {
		return {}, false, nil
	}
	second, ok2 := next_matching(d.readers[side], doc, &c, match_kind, kind)
	if !ok2 {
		return {node = first}, true, nil
	}
	items := make([dynamic]tape.Node_Index, 0, 4, d.scratch) or_return
	append(&items, first, second) or_return
	for {
		vn, okn := next_matching(d.readers[side], doc, &c, match_kind, kind)
		if !okn {
			break
		}
		append(&items, vn) or_return
	}
	return {node = tape.NO_NODE, group = items[:]}, true, nil
}

@(private = "file")
next_matching :: #force_inline proc "contextless" (r: tape.Reader, doc: ^tape.Document, c: ^tape.Children, match_kind: bool, kind: Class) -> (tape.Node_Index, bool) #no_bounds_check {
	for {
		kn, vn, pn := tape.next_child(r, c, .Group)
		if pn != .Found {
			return tape.NO_NODE, false
		}
		if match_kind {
			kk := class_of(doc, kn) if kn != tape.NO_NODE else Class.String
			if kk != kind {
				continue
			}
		}
		return vn, true
	}
}

// Cold fallback for non-grouped objects when `tape.member` matched a different key class (e.g. YAML `{1: a, "1": b}`).
@(private = "file", cold, require_results)
member_val_by_kind :: #force_no_inline proc "contextless" (d: ^Differ, side: int, obj: tape.Node_Index, name: string, kind: Class) -> (Val, bool) #no_bounds_check {
	doc := d.docs[side]
	c, p := tape.named(d.readers[side], obj, name)
	if p != .Found {
		return {}, false
	}
	first := doc.format != nil && tape.read_dups(doc.format, .Default) != .Last
	best := tape.NO_NODE
	for {
		vn, ok := next_matching(d.readers[side], doc, &c, true, kind)
		if !ok {
			break
		}
		best = vn
		if first {
			break
		}
	}
	return {node = best}, best != tape.NO_NODE
}

// Scalar exact equality.

@(private, cold, require_results)
strings_equal_slow :: #force_no_inline proc(d: ^Differ, ta, tb: tape.Token, $SA, $SB: int) -> bool {
	ba, bb: [256]u8 = ---, ---
	ta_s, _, oka := read_token_text(d.docs[SA], ta, ba[:], d.scratch)
	tb_s, _, okb := read_token_text(d.docs[SB], tb, bb[:], d.scratch)
	return oka && okb && ta_s == tb_s
}

// Invariant: `a` and `b` are valid scalar indices of semantic class `kind` in `d.docs[SA].nodes` and `d.docs[SB].nodes`.
@(private, require_results)
scalars_equal :: proc(d: ^Differ, a, b: tape.Node_Index, kind: Class, $SA, $SB: int) -> bool #no_bounds_check {
	da, db := d.docs[SA], d.docs[SB]
	#partial switch kind {
	case .Null:
		return true
	case .Bool:
		return da.nodes[a].kind == db.nodes[b].kind
	case .Number:
		return numbers_equal(d, a, b, SA, SB)
	case .String:
		ta, tb := da.nodes[a], db.nodes[b]
		if intrinsics.expect(((ta.spelling | tb.spelling) & tape.SPELLING_DECODE == 0) && (.Held not_in da.flags) && (.Held not_in db.flags), true) {
			return ta.n == tb.n && string(da.src[ta.lo:][:ta.n]) == string(db.src[tb.lo:][:tb.n])
		}
		return strings_equal_slow(d, ta, tb, SA, SB)
	case .Bytes:
		return strings_equal_slow(d, da.nodes[a], db.nodes[b], SA, SB)
	}
	return false
}

// Container member and element collection.

@(private)
Object_Member :: struct {
	name: string,
	vals: [2]Val,
	has:  [2]bool,
}

@(private = "file", cold)
ensure_typed_seen :: #force_no_inline proc(d: ^Differ, typed_seen: ^^[Class]map[string]int, cls: Class) -> (res: ^map[string]int, err: Error) {
	if typed_seen^ == nil {
		t := new([Class]map[string]int, d.scratch) or_return
		for c in Class {
			t[c].allocator = d.scratch
		}
		typed_seen^ = t
	}
	return &typed_seen^[cls], nil
}

// Collects distinct members of objects `a` then `b` in text order into `d.scratch` in one pass, keying by semantic
// `(Class, decoded text)` (or string text alone when `by_text` is true for RFC 6902 JSON Pointer paths) so e.g.
// YAML `1` and `"1"` stay distinct in structural diffs while collapsing by each document's duplicate policy for patches.
// Clones only keys decoded into the stack buffer.
@(private, require_results)
collect_object_members :: proc(d: ^Differ, a, b: tape.Node_Index, by_text := false) -> (res: []Object_Member, undecodable: bool, err: Error) {
	nodes := [2]tape.Node_Index{a, b}
	est := max(int(d.docs[0].nodes[a].spelling & tape.MAX_CHILDREN), int(d.docs[1].nodes[b].spelling & tape.MAX_CHILDREN))
	members := make([dynamic]Object_Member, 0, est, d.scratch) or_return
	seen := make(map[string]int, est, d.scratch) or_return
	typed_seen: ^[Class]map[string]int
	buf: [256]u8 = ---
	for side in 0 ..< 2 {
		c, p := tape.children(d.readers[side], nodes[side], d.scratch) or_return
		if p != .Found {
			continue
		}
		defer tape.destroy_children(&c)
		grouped := is_grouped(d.docs[side])
		dups := tape.Duplicates.First if grouped else tape.Duplicates.Default
		keep_last := d.docs[side].format == nil || tape.read_dups(d.docs[side].format, .Default) == .Last
		for {
			kn, vn, np := tape.next_child(d.readers[side], &c, dups)
			if np != .Found {
				break
			}
			ks, owned, kk, ok := read_member_key(d, side, c, kn, buf[:])
			if d.scratch_gate.refused {
				return nil, false, .Out_Of_Memory
			}
			if !ok {
				return nil, true, nil
			}
			val: Val
			if grouped && !c.once {
				mv, found := member_val(d, side, nodes[side], ks, true, kk) or_return
				if !found {
					continue
				}
				val = mv
			} else {
				val = val_node(vn)
			}
			tbl := &seen
			if !by_text && intrinsics.expect(kk != .String, false) {
				tbl = ensure_typed_seen(d, &typed_seen, kk) or_return
			}
			if idx, exists := tbl^[ks]; exists {
				if !members[idx].has[side] || keep_last {
					members[idx].vals[side] = val
					members[idx].has[side] = true
				}
			} else {
				// `ks` already slices `owned` (`d.scratch`) or `doc.src`; clone only when decoded into stack `buf`.
				kept := ks
				if owned == nil && tape.aliases_buf(ks, buf[:]) {
					kept = strings.clone(ks, d.scratch) or_return
				}
				idx = len(members)
				m := Object_Member{name = kept}
				m.vals[side] = val
				m.has[side] = true
				append(&members, m) or_return
				tbl^[kept] = idx
				if d.scratch_gate.refused {
					return nil, false, .Out_Of_Memory
				}
			}
		}
	}
	return members[:], false, nil
}

@(private, require_results)
val_elements :: proc(d: ^Differ, side: int, v: Val) -> (res: []tape.Node_Index, err: Error) {
	if len(v.group) > 0 {
		return v.group, nil
	}
	n, lp := tape.length(d.readers[side], v.node, d.scratch) or_return
	if lp == .Found && n == 0 {
		return nil, nil
	}
	items := make([dynamic]tape.Node_Index, 0, max(n, 0), d.scratch) or_return
	c, p := tape.children(d.readers[side], v.node, d.scratch) or_return
	if p != .Found {
		return nil, nil
	}
	defer tape.destroy_children(&c)
	for {
		_, elem, np := tape.next_child(d.readers[side], &c)
		if np != .Found {
			break
		}
		append(&items, elem) or_return
	}
	return items[:], nil
}

// Iterative deep equality.

@(private)
Eq_Frame :: struct {
	a, b:     tape.Node_Index,
	ca, cb:   tape.Children,
	ga, gb:   []tape.Node_Index,
	gia, gib: int,
	is_obj:   bool,
}

when size_of(int) == 8 {
	#assert(size_of(Eq_Frame) == 192)
}

@(private = "file")
destroy_eq_frame :: #force_inline proc(f: ^Eq_Frame) {
	tape.destroy_children(&f.ca)
	tape.destroy_children(&f.cb)
}

@(private = "file")
val_len :: proc(d: ^Differ, side: int, v: Val) -> (int, bool) {
	if len(v.group) > 0 {
		return len(v.group), true
	}
	n, p, err := tape.length(d.readers[side], v.node, d.scratch)
	return n, err == nil && p == .Found
}

// Invariant: `x` and `y` hold valid container nodes in `d.docs[SA]` and `d.docs[SB]`.
@(private = "file")
open_eq :: proc(d: ^Differ, stack: ^[dynamic]Eq_Frame, x, y: Val, depth: int, $SA, $SB: int) -> (equal_so_far, opened: bool) #no_bounds_check {
	na, oka := val_len(d, SA, x)
	nb, okb := val_len(d, SB, y)
	if !oka || !okb || na != nb {
		return false, false
	}
	// Empty `{}` / `[]` are equal even at `depth == max_depth` without marking `too_deep`.
	if na == 0 {
		return true, false
	}
	if depth >= d.opts.max_depth {
		d.too_deep = true
		return false, false
	}
	is_obj := len(x.group) == 0 && d.docs[SA].nodes[x.node].kind == .Object
	f := Eq_Frame{a = x.node, b = y.node, ga = x.group, gb = y.group, is_obj = is_obj}
	if len(x.group) == 0 {
		ch_a, p1, e1 := tape.children(d.readers[SA], x.node, d.scratch)
		if e1 != nil || p1 != .Found {
			return false, false
		}
		if is_obj && d.patch_by_text && !ch_a.once {
			tape.destroy_children(&ch_a)
			return false, false
		}
		f.ca = ch_a
	}
	if len(y.group) == 0 && (!is_obj || (f.ca.fast != .Slow && !is_grouped(d.docs[SA]) && !is_grouped(d.docs[SB]))) {
		ch_b, p2, e2 := tape.children(d.readers[SB], y.node, d.scratch)
		if e2 != nil || p2 != .Found {
			destroy_eq_frame(&f)
			return false, false
		}
		if is_obj && d.patch_by_text && !ch_b.once {
			tape.destroy_children(&ch_b)
			destroy_eq_frame(&f)
			return false, false
		}
		if !is_obj || ch_b.fast != .Slow {
			f.cb = ch_b
		} else {
			tape.destroy_children(&ch_b)
		}
	}
	if _, aerr := append(stack, f); aerr != nil {
		destroy_eq_frame(&f)
		return false, false
	}
	return true, true
}

@(private, require_results)
vals_equal :: proc(d: ^Differ, a, b: Val, base_depth := 0) -> bool {
	if d.too_deep {
		return false
	}
	if hash_val(d, 0, a, base_depth) != hash_val(d, 1, b, base_depth) {
		return false
	}
	if d.too_deep {
		return false
	}
	return vals_equal_exact(d, a, b, base_depth, 0, 1)
}

@(private = "file")
next_eq_elem :: #force_inline proc(r: tape.Reader, g: []tape.Node_Index, gi: ^int, c: ^tape.Children) -> (tape.Node_Index, tape.Presence) {
	if len(g) == 0 {
		_, node, p := tape.next_child(r, c)
		return node, p
	}
	if gi^ < len(g) {
		node := g[gi^]
		gi^ += 1
		return node, .Found
	}
	return tape.NO_NODE, .Missing
}

@(private = "file")
same_plain_key :: #force_inline proc "contextless" (da: ^tape.Document, ka: tape.Node_Index, db: ^tape.Document, kb: tape.Node_Index) -> bool #no_bounds_check {
	if (.Held in da.flags) || (.Held in db.flags) {
		return false
	}
	ta, tb := da.nodes[ka], db.nodes[kb]
	if ta.n != tb.n || (tape.plain_key_fail(&ta) | tape.plain_key_fail(&tb)) != 0 {
		return false
	}
	return string(da.src[ta.lo:][:ta.n]) == string(db.src[tb.lo:][:tb.n])
}

// Invariant: `a` and `b` hold valid nodes in `d.docs[SA]` and `d.docs[SB]`; non-reentrant (reuses `d.eq_stack`).
@(private, require_results)
vals_equal_exact :: proc(d: ^Differ, a, b: Val, base_depth: int, $SA, $SB: int) -> bool #no_bounds_check {
	if d.docs[SA] == d.docs[SB] && len(a.group) == 0 && len(b.group) == 0 && a.node == b.node && !d.has_nan && len(d.hashes[SA]) > 0 && d.hashes[SA][a.node] != 0 {
		return true
	}
	ca, cb := val_class(d.docs[SA], a), val_class(d.docs[SB], b)
	if ca != cb {
		return false
	}
	if ca != .Array && ca != .Object {
		return scalars_equal(d, a.node, b.node, ca, SA, SB)
	}
	return vals_equal_containers(d, a, b, base_depth, SA, SB)
}

@(private = "file", require_results)
vals_equal_containers :: #force_no_inline proc(d: ^Differ, a, b: Val, base_depth: int, $SA, $SB: int) -> bool #no_bounds_check {
	stack := &d.eq_stack
	defer {
		for &f in stack {
			destroy_eq_frame(&f)
		}
		clear(stack)
	}

	eq0, opened0 := open_eq(d, stack, a, b, base_depth, SA, SB)
	if !eq0 || !opened0 {
		return eq0
	}

	grouped0 := is_grouped(d.docs[SA])
	buf: [256]u8 = ---
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		va, vb: Val
		if !f.is_obj {
			x, px := next_eq_elem(d.readers[SA], f.ga, &f.gia, &f.ca)
			y, py := next_eq_elem(d.readers[SB], f.gb, &f.gib, &f.cb)
			if px != .Found || py != .Found {
				if px != py {
					return false
				}
				destroy_eq_frame(f)
				pop(stack)
				continue
			}
			va, vb = val_node(x), val_node(y)
		} else {
			dups := tape.Duplicates.First if grouped0 else tape.Duplicates.Default
			kn, x, px := tape.next_child(d.readers[SA], &f.ca, dups)
			if px != .Found {
				destroy_eq_frame(f)
				pop(stack)
				continue
			}
			if f.cb.fast != .Slow {
				kn_b, y, py := tape.next_child(d.readers[SB], &f.cb)
				if intrinsics.expect(py == .Found && same_plain_key(d.docs[SA], kn, d.docs[SB], kn_b), true) {
					va, vb = val_node(x), val_node(y)
				} else {
					tape.destroy_children(&f.cb)
				}
			}
			if f.cb.fast == .Slow {
				ks, _, kk, ok := read_member_key(d, SA, f.ca, kn, buf[:])
				matched := ok
				if matched {
					if grouped0 && !f.ca.once {
						mva, found_a, erra := member_val(d, SA, f.a, ks, true, kk)
						va, matched = mva, erra == nil && found_a
					} else {
						va = val_node(x)
					}
				}
				if matched {
					mvb, found_b, errb := member_val(d, SB, f.b, ks, true, kk)
					vb, matched = mvb, errb == nil && found_b
				}
				if !matched {
					return false
				}
			}
		}

		c1, c2 := val_class(d.docs[SA], va), val_class(d.docs[SB], vb)
		if c1 != c2 {
			return false
		}
		if c1 != .Array && c1 != .Object {
			if !scalars_equal(d, va.node, vb.node, c1, SA, SB) {
				return false
			}
			continue
		}
		if len(va.group) == 0 && len(vb.group) == 0 {
			if ha, hb := d.hashes[SA][va.node], d.hashes[SB][vb.node]; ha != 0 && hb != 0 && ha != hb {
				return false
			}
		}
		eq, _ := open_eq(d, stack, va, vb, base_depth + len(stack), SA, SB)
		if !eq {
			return false
		}
	}
	return true
}

// Reusable comparator holding persistent node hashes, indexes, and scratch arena for repeated
// equality and array-alignment queries over the same `(a, b)` document pair in O(N) total memory.
Pair :: struct {
	d:            Differ,
	out_arena:    ^mem.Dynamic_Arena,
	hashes_ready: bool,
	ready:        bool,
}

@(require_results)
pair_init :: proc(p: ^Pair, a, b: ^tape.Document, opts := Options{}, allocator := context.allocator) -> Error {
	if p == nil || a == nil || b == nil {
		return nil
	}
	p^ = {}
	p.out_arena = open_differ(&p.d, a, b, opts, allocator) or_return
	p.ready = true
	return nil
}

pair_destroy :: proc(p: ^Pair) {
	if p == nil || !p.ready {
		return
	}
	mem.dynamic_arena_destroy(&p.d.scratch_arena)
	destroy_arena(&p.out_arena)
	p^ = {}
}

@(private, require_results)
pair_ensure_hashes :: proc(p: ^Pair) -> Error {
	if p.hashes_ready {
		return nil
	}
	if len(p.d.docs[0].nodes) > 0 && len(p.d.docs[1].nodes) > 0 {
		alloc_hashes_slices(&p.d) or_return
	}
	p.hashes_ready = true
	return nil
}

// Reports whether subtree `na` in `p.d.docs[0]` and subtree `nb` in `p.d.docs[1]` are semantically equal.
@(require_results)
pair_nodes_equal :: proc(p: ^Pair, na, nb: tape.Node_Index) -> (eq: bool, err: Error) {
	if p == nil || !p.ready {
		return false, nil
	}
	a, b := p.d.docs[0], p.d.docs[1]
	if uint(na) >= uint(len(a.nodes)) || uint(nb) >= uint(len(b.nodes)) {
		return false, nil
	}
	if a == b && na == nb {
		return true, nil
	}
	va, vb := val_node(na), val_node(nb)
	ca := val_class(a, va)
	if ca != val_class(b, vb) {
		return false, nil
	}
	p.d.work = MAX_WORK
	p.d.too_deep = false
	if ca == .Array || ca == .Object {
		pair_ensure_hashes(p) or_return
	}
	eq = vals_equal_exact(&p.d, va, vb, 0, 0, 1)
	if p.d.scratch_gate.refused {
		return false, .Out_Of_Memory
	}
	if !eq || p.d.too_deep {
		return false, nil
	}
	if p.d.active_facts != {} && !quiet(&p.d, va, vb) {
		return false, nil
	}
	return true, nil
}

// Reports whether subtree `na` in `a` and subtree `nb` in `b` are semantically equal
// (respecting numbers, strings, container order rules, and optional `opts.facts`/`opts.attributes`).
@(require_results)
nodes_equal :: proc(
	a, b: ^tape.Document,
	na, nb: tape.Node_Index,
	opts := Options{},
	allocator := context.allocator,
) -> (eq: bool, err: Error) {
	if a == nil || b == nil || uint(na) >= uint(len(a.nodes)) || uint(nb) >= uint(len(b.nodes)) {
		return false, nil
	}
	if a == b && na == nb {
		return true, nil
	}
	p: Pair
	pair_init(&p, a, b, opts, allocator) or_return
	defer pair_destroy(&p)
	return pair_nodes_equal(&p, na, nb)
}
