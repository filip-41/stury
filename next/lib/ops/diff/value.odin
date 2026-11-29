package diff

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Semantic value classification, exact equality, and canonical hashing over `tape.Document` nodes (including virtual
// grouped arrays for XML/HTML `.Group` repeated elements). All traversals use explicit stacks (zero native recursion).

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
@(private = "file")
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

@(private)
mix64 :: #force_inline proc "contextless" (x: u64) -> u64 {
	x := x
	x = (x ~ (x >> 30)) * 0xbf58476d1ce4e5b9
	x = (x ~ (x >> 27)) * 0x94d049bb133111eb
	return x ~ (x >> 31)
}

// Hashes eight bytes a step, the last step reading the final eight bytes again when `s` is longer than eight, and a
// shorter `s` as up to three overlapping loads.
@(private)
hash_bytes :: proc "contextless" (s: string) -> u64 #no_bounds_check {
	n := len(s)
	p := raw_data(s)
	h := u64(0xcbf29ce484222325) ~ u64(n)
	if n >= 8 {
		for i := 0; i + 8 < n; i += 8 {
			h = (h ~ kernel.load8(p[i:])) * 0x9E3779B97F4A7C15
			h ~= h >> 32
		}
		h = (h ~ kernel.load8(p[n - 8:])) * 0x9E3779B97F4A7C15
	} else if n >= 4 {
		w := u64(intrinsics.unaligned_load((^u32le)(p))) | u64(intrinsics.unaligned_load((^u32le)(p[n - 4:]))) << 32
		h = (h ~ w) * 0x9E3779B97F4A7C15
	} else if n > 0 {
		w := u64(p[0]) | u64(p[n >> 1]) << 8 | u64(p[n - 1]) << 16
		h = (h ~ w) * 0x9E3779B97F4A7C15
	}
	return mix64(h)
}

// Reads the decoded text of scalar node `at` of `doc`, using `buf` when it fits or allocating in `alloc`.
// Invariant: `at` is a valid index in `doc.nodes`.
@(private, require_results)
read_node_text :: #force_inline proc(doc: ^tape.Document, at: tape.Node_Index, buf: []u8, alloc: runtime.Allocator) -> (string, []u8, bool) #no_bounds_check {
	return read_token_text(doc, doc.nodes[at], buf, alloc)
}

// Reads the decoded text of token `t` of `doc` (used for table header keys that are not in `doc.nodes`).
// Invariant: `t`'s span lies within `doc.src` (or `doc.ext.held`).
@(private, require_results)
read_token_text :: #force_inline proc(doc: ^tape.Document, t: tape.Token, buf: []u8, alloc: runtime.Allocator) -> (text: string, owned: []u8, ok: bool) {
	if s, decoded := tape.node_text(doc, t, buf); decoded {
		return s, nil, true
	}
	return read_token_text_alloc(doc, t, len(buf), alloc)
}

@(private = "file", cold, require_results)
read_token_text_alloc :: #force_no_inline proc(doc: ^tape.Document, t: tape.Token, min_room: int, alloc: runtime.Allocator) -> (text: string, owned: []u8, ok: bool) {
	room := tape.text_room(doc, t)
	if room <= min_room {
		return "", nil, false
	}
	tmp, err := make([]u8, room, alloc)
	if err != nil || len(tmp) < room {
		return "", nil, false
	}
	s, decoded := tape.node_text(doc, t, tmp)
	if !decoded {
		delete(tmp, alloc)
		return "", nil, false
	}
	return s, tmp, true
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

// Cold fallback for non-grouped objects when `tape.member` matched a different key class (e.g. YAML `{1: a, "1": b}`).
@(private = "file", cold, require_results)
member_val_by_kind :: #force_no_inline proc "contextless" (d: ^Differ, side: int, obj: tape.Node_Index, name: string, kind: Class) -> (Val, bool) #no_bounds_check {
	doc := d.docs[side]
	c, p := tape.named(d.readers[side], obj, name)
	if p != .Found {
		return {}, false
	}
	first := tape.read_dups(doc.format, .Default) != .Last
	best := tape.NO_NODE
	for {
		kn, vn, pn := tape.next_child(d.readers[side], &c, .Group)
		if pn != .Found {
			break
		}
		kk := class_of(doc, kn) if kn != tape.NO_NODE else Class.String
		if kk != kind {
			continue
		}
		best = vn
		if first {
			break
		}
	}
	return {node = best}, best != tape.NO_NODE
}

// ---- Scalar exact equality

// Invariant: `a` and `b` are valid indices in `d.docs[0].nodes` and `d.docs[1].nodes`.
@(private, require_results)
scalars_equal :: proc(d: ^Differ, a, b: tape.Node_Index) -> bool #no_bounds_check {
	ta, tb := d.docs[0].nodes[a], d.docs[1].nodes[b]
	ca, cb := class_of(d.docs[0], a), class_of(d.docs[1], b)
	if ca != cb {
		return false
	}
	#partial switch ca {
	case .Null:
		return true
	case .Bool:
		return ta.kind == tb.kind
	case .Number:
		return numbers_equal(d, a, b)
	case .String, .Bytes:
		ba, bb: [256]u8 = ---, ---
		sa, _, oka := read_node_text(d.docs[0], a, ba[:], d.scratch)
		sb, _, okb := read_node_text(d.docs[1], b, bb[:], d.scratch)
		return oka && okb && sa == sb
	}
	return false
}

// ---- Iterative memoized bottom-up hashing (zero native recursion)

@(private = "file")
HASH_SEED_OBJ :: u64(0x5A5A5A5A)
@(private = "file")
HASH_SEED_ARR :: u64(0xA5A5A5A5)

@(private)
Hash_Frame :: struct {
	c:        tape.Children,
	group:    []tape.Node_Index,
	gi:       int,
	acc:      u64,
	key_hash: u64,
	node:     tape.Node_Index, // `tape.NO_NODE` for a virtual XML/HTML `.Group` array
	is_obj:   bool,
}

when size_of(int) == 8 {
	#assert(size_of(Hash_Frame) == 136)
}

@(private = "file")
nonzero_hash :: #force_inline proc "contextless" (h: u64) -> u64 {
	return h if h != 0 else 1
}

@(private = "file")
fold_hash :: #force_inline proc "contextless" (f: ^Hash_Frame, kh, vh: u64) {
	if f.is_obj {
		f.acc += mix64(kh ~ vh)
	} else {
		f.acc = mix64(f.acc ~ vh)
	}
}

// Invariant: `at` is a valid container index in `doc.nodes`.
@(private = "file")
is_empty_container :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> bool #no_bounds_check {
	return doc.nodes[at].spelling & (tape.MAX_CHILDREN | tape.CONTAINER_PARTIAL) == 0
}

// Invariant: `at` is a valid index in `d.docs[side].nodes`.
@(private = "file")
push_hash :: proc(d: ^Differ, side: int, stack: ^[dynamic]Hash_Frame, at: tape.Node_Index) -> bool #no_bounds_check {
	doc := d.docs[side]
	r := d.readers[side]
	ch, p, err := tape.children(r, at, d.scratch)
	if err != nil || p != .Found {
		return false
	}
	is_obj := doc.nodes[at].kind == .Object
	seed := HASH_SEED_OBJ if is_obj else HASH_SEED_ARR
	_, aerr := append(stack, Hash_Frame{node = at, c = ch, acc = seed, is_obj = is_obj})
	if aerr != nil {
		tape.destroy_children(&ch)
		return false
	}
	return true
}

@(private, require_results)
hash_val :: proc(d: ^Differ, side: int, v: Val, base_depth := 0) -> u64 {
	if len(v.group) == 0 {
		return hash_node(d, side, v.node, base_depth)
	}
	if base_depth >= d.opts.max_depth {
		d.too_deep = true
		return 1
	}
	acc := HASH_SEED_ARR
	for elem in v.group {
		vh := hash_node(d, side, elem, base_depth + 1)
		if d.too_deep || d.scratch_gate.failed {
			return 1
		}
		acc = mix64(acc ~ vh)
	}
	return nonzero_hash(mix64(acc ~ u64(len(v.group))))
}

// Invariant: `at` is a valid container index in `d.docs[side].nodes` and `d.hashes[side]`.
@(private = "file", cold)
resolve_hash_deep :: #force_no_inline proc(d: ^Differ, side: int, at: tape.Node_Index, empty_hash: u64) -> u64 #no_bounds_check {
	if n, p, e := tape.length(d.readers[side], at, d.scratch); e == nil && p == .Found && n == 0 {
		d.hashes[side][at] = empty_hash
		return empty_hash
	}
	d.too_deep = true
	return 1
}

// Attempts to resolve `at`'s hash immediately (memoized, scalar, empty container, or `max_depth` limit).
// Returns `(hash, true)` when resolved or `too_deep` was tripped; `(0, false)` when a container must be pushed.
// Invariant: `at` is a valid index in `doc.nodes` and `hashes`.
@(private = "file")
resolve_hash_node :: #force_inline proc(d: ^Differ, side: int, doc: ^tape.Document, hashes: []u64, at: tape.Node_Index, depth: int) -> (h: u64, done: bool) #no_bounds_check {
	if h = hashes[at]; h != 0 {
		return h, true
	}
	c := class_of(doc, at)
	if c != .Array && c != .Object {
		h = nonzero_hash(hash_scalar(d, doc, at))
		hashes[at] = h
		return h, true
	}
	empty_hash := nonzero_hash(mix64(HASH_SEED_OBJ if c == .Object else HASH_SEED_ARR))
	if is_empty_container(doc, at) {
		hashes[at] = empty_hash
		return empty_hash, true
	}
	if depth >= d.opts.max_depth {
		return resolve_hash_deep(d, side, at, empty_hash), true
	}
	return 0, false
}

// Invariant: `root` is a valid index in `d.docs[side].nodes` and `d.hashes[side]`; non-reentrant (reuses `d.hash_stack`).
@(private, require_results)
hash_node :: proc(d: ^Differ, side: int, root: tape.Node_Index, base_depth := 0) -> u64 #no_bounds_check {
	doc := d.docs[side]
	hashes := d.hashes[side]
	if h, done := resolve_hash_node(d, side, doc, hashes, root, base_depth); done {
		return h
	}
	r := d.readers[side]

	stack := &d.hash_stack
	defer {
		for &f in stack {
			if f.node != tape.NO_NODE {
				tape.destroy_children(&f.c)
			}
		}
		clear(stack)
	}

	if !push_hash(d, side, stack, root) {
		return 1
	}

	grouped := is_grouped(doc)
	buf: [256]u8 = ---
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		k_node, v_node: tape.Node_Index
		p: tape.Presence
		count: u64
		if f.node == tape.NO_NODE {
			if f.gi < len(f.group) {
				v_node = f.group[f.gi]
				f.gi += 1
				p = .Found
			} else {
				p = .Missing
				count = u64(len(f.group))
			}
		} else {
			dups := tape.Duplicates.First if (f.is_obj && grouped) else tape.Duplicates.Default
			k_node, v_node, p = tape.next_child(r, &f.c, dups)
			count = u64(f.c.place)
		}

		if p != .Found {
			done := nonzero_hash(mix64(f.acc ~ count))
			if f.node != tape.NO_NODE {
				hashes[f.node] = done
				tape.destroy_children(&f.c)
			}
			pop(stack)
			if len(stack) == 0 {
				return done
			}
			parent := &stack[len(stack) - 1]
			fold_hash(parent, parent.key_hash, done)
			continue
		}

		kh := u64(1)
		if f.is_obj {
			ks, _, kk, ok := read_member_key(d, side, f.c, k_node, buf[:])
			mv: Val
			found := true
			merr: Error
			if ok {
				kh = hash_member_key(kk, ks)
				if grouped && !f.c.once {
					mv, found, merr = member_val(d, side, f.node, ks, true, kk)
				}
			}
			if ok && grouped && !f.c.once {
				if merr != nil || !found {
					return 1
				}
				if len(mv.group) > 0 {
					if base_depth + len(stack) >= d.opts.max_depth {
						d.too_deep = true
						return 1
					}
					f.key_hash = kh
					if _, aerr := append(stack, Hash_Frame{node = tape.NO_NODE, group = mv.group, acc = HASH_SEED_ARR}); aerr != nil {
						return 1
					}
					continue
				}
				v_node = mv.node
			}
		}

		if vh, done := resolve_hash_node(d, side, doc, hashes, v_node, base_depth + len(stack)); done {
			if d.too_deep {
				return 1
			}
			fold_hash(f, kh, vh)
			continue
		}
		f.key_hash = kh
		if !push_hash(d, side, stack, v_node) {
			return 1
		}
	}
	return hashes[root]
}

// Invariant: `at` is a valid index in `doc.nodes`.
@(private = "file")
hash_scalar :: #force_no_inline proc(d: ^Differ, doc: ^tape.Document, at: tape.Node_Index) -> u64 #no_bounds_check {
	t := doc.nodes[at]
	#partial switch t.kind {
	case .Null:
		return mix64(1)
	case .False:
		return mix64(2)
	case .True:
		return mix64(3)
	case .Number:
		return hash_number(d, doc, at)
	case .String, .Plain, .Bytes:
		buf: [256]u8 = ---
		s, _, ok := read_node_text(doc, at, buf[:], d.scratch)
		if !ok {
			return 1
		}
		h := hash_bytes(s)
		return mix64(h ~ 0x9E3779B97F4A7C15) if t.kind == .Bytes else h
	}
	return mix64(1)
}

@(private = "file")
key_class :: #force_inline proc "contextless" (doc: ^tape.Document, k: tape.Node_Index) -> Class #no_bounds_check {
	tk := doc.nodes[k].kind
	if intrinsics.expect(u8(tk) - u8(tape.Kind.String) <= 1, true) {
		return .String
	}
	return class_of(doc, k)
}

@(private = "file")
hash_member_key :: #force_inline proc "contextless" (kind: Class, ks: string) -> u64 {
	h := hash_bytes(ks)
	if intrinsics.expect(kind == .String, true) {
		return h
	}
	return mix64(h ~ (u64(kind) * 0x9E3779B97F4A7C15 + 0x517CC1B727220A95))
}

@(private, require_results)
read_member_key :: #force_inline proc(d: ^Differ, side: int, c: tape.Children, k_node: tape.Node_Index, buf: []u8) -> (string, []u8, Class, bool) {
	if k_node != tape.NO_NODE {
		s, owned, ok := read_node_text(d.docs[side], k_node, buf, d.scratch)
		return s, owned, key_class(d.docs[side], k_node), ok
	}
	s, owned, ok := read_token_text(d.docs[side], tape.cell_key(d.readers[side], c), buf, d.scratch)
	return s, owned, .String, ok
}

// ---- Iterative deep equality (zero native recursion)

@(private)
Eq_Frame :: struct {
	a, b:     tape.Node_Index,
	ca, cb:   tape.Children,
	ga, gb:   []tape.Node_Index,
	gia, gib: int,
	is_obj:   bool,
	has_ca:   bool,
	has_cb:   bool,
}

when size_of(int) == 8 {
	#assert(size_of(Eq_Frame) == 240)
}

@(private = "file")
destroy_eq_frame :: #force_inline proc(f: ^Eq_Frame) {
	if f.has_ca {
		tape.destroy_children(&f.ca)
	}
	if f.has_cb {
		tape.destroy_children(&f.cb)
	}
}

@(private = "file")
val_len :: proc(d: ^Differ, side: int, v: Val) -> (int, bool) {
	if len(v.group) > 0 {
		return len(v.group), true
	}
	n, p, err := tape.length(d.readers[side], v.node, d.scratch)
	return n, err == nil && p == .Found
}

// Invariant: `x` and `y` hold valid container nodes in `d.docs[0]` and `d.docs[1]`.
@(private = "file")
open_eq :: proc(d: ^Differ, stack: ^[dynamic]Eq_Frame, x, y: Val, depth: int) -> (equal_so_far, opened: bool) #no_bounds_check {
	na, oka := val_len(d, 0, x)
	nb, okb := val_len(d, 1, y)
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
	is_obj := len(x.group) == 0 && d.docs[0].nodes[x.node].kind == .Object
	f := Eq_Frame{a = x.node, b = y.node, ga = x.group, gb = y.group, is_obj = is_obj}
	if len(x.group) == 0 {
		ch_a, p1, e1 := tape.children(d.readers[0], x.node, d.scratch)
		if e1 != nil || p1 != .Found {
			return false, false
		}
		f.ca, f.has_ca = ch_a, true
	}
	if !is_obj && len(y.group) == 0 {
		ch_b, p2, e2 := tape.children(d.readers[1], y.node, d.scratch)
		if e2 != nil || p2 != .Found {
			destroy_eq_frame(&f)
			return false, false
		}
		f.cb, f.has_cb = ch_b, true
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
	return vals_equal_exact(d, a, b, base_depth)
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

// Invariant: `a` and `b` hold valid nodes in `d.docs[0]` and `d.docs[1]`; non-reentrant (reuses `d.eq_stack`).
@(private, require_results)
vals_equal_exact :: proc(d: ^Differ, a, b: Val, base_depth := 0) -> bool #no_bounds_check {
	if d.docs[0] == d.docs[1] && len(a.group) == 0 && len(b.group) == 0 && a.node == b.node && !d.has_nan && d.hashes[0][a.node] != 0 {
		return true
	}
	ca, cb := val_class(d.docs[0], a), val_class(d.docs[1], b)
	if ca != cb {
		return false
	}
	if ca != .Array && ca != .Object {
		return scalars_equal(d, a.node, b.node)
	}

	stack := &d.eq_stack
	defer {
		for &f in stack {
			destroy_eq_frame(&f)
		}
		clear(stack)
	}

	eq0, opened0 := open_eq(d, stack, a, b, base_depth)
	if !eq0 || !opened0 {
		return eq0
	}

	grouped0 := is_grouped(d.docs[0])
	buf: [256]u8 = ---
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		va, vb: Val
		if !f.is_obj {
			x, px := next_eq_elem(d.readers[0], f.ga, &f.gia, &f.ca)
			y, py := next_eq_elem(d.readers[1], f.gb, &f.gib, &f.cb)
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
			kn, x, px := tape.next_child(d.readers[0], &f.ca, dups)
			if px != .Found {
				destroy_eq_frame(f)
				pop(stack)
				continue
			}
			ks, _, kk, ok := read_member_key(d, 0, f.ca, kn, buf[:])
			matched := ok
			if matched {
				if grouped0 && !f.ca.once {
					mva, found_a, erra := member_val(d, 0, f.a, ks, true, kk)
					va, matched = mva, erra == nil && found_a
				} else {
					va = val_node(x)
				}
			}
			if matched {
				mvb, found_b, errb := member_val(d, 1, f.b, ks, true, kk)
				vb, matched = mvb, errb == nil && found_b
			}
			if !matched {
				return false
			}
		}

		c1, c2 := val_class(d.docs[0], va), val_class(d.docs[1], vb)
		if c1 != c2 {
			return false
		}
		if c1 != .Array && c1 != .Object {
			if !scalars_equal(d, va.node, vb.node) {
				return false
			}
			continue
		}
		if len(va.group) == 0 && len(vb.group) == 0 {
			if ha, hb := d.hashes[0][va.node], d.hashes[1][vb.node]; ha != 0 && hb != 0 && ha != hb {
				return false
			}
		}
		eq, _ := open_eq(d, stack, va, vb, base_depth + len(stack))
		if !eq {
			return false
		}
	}
	return true
}
