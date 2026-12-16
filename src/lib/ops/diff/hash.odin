package ops_diff

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Bottom-up hashing over `tape.Document` nodes and virtual XML/HTML `.Group` arrays.
// Uses an explicit stack (`Differ.hash_stack`) and memoizes node hashes in `Differ.hashes`.

// Hashes eight bytes a step, the last step reading the final eight bytes again when `s` is longer than eight, and a
// shorter `s` as up to three overlapping loads.
@(private)
hash_bytes :: proc "contextless" (s: string, seed: u64 = 0) -> u64 #no_bounds_check {
	n := len(s)
	p := raw_data(s)
	h := (u64(0xcbf29ce484222325) ~ seed) ~ u64(n)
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
	return spell.mix64(h)
}

@(private)
HASH_SEED_OBJ :: u64(0x5A5A5A5A)
@(private)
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
	#assert(size_of(Hash_Frame) == 112)
}

@(private = "file")
nonzero_hash :: #force_inline proc "contextless" (h: u64) -> u64 {
	return h if h != 0 else 1
}

@(private = "file")
fold_hash :: #force_inline proc "contextless" (f: ^Hash_Frame, kh, vh: u64) {
	if f.is_obj {
		f.acc += spell.mix64(kh ~ vh)
	} else {
		f.acc = spell.mix64(f.acc ~ vh)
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
	seed := (HASH_SEED_OBJ if is_obj else HASH_SEED_ARR) ~ d.opts.seed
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
	acc := HASH_SEED_ARR ~ d.opts.seed
	for elem in v.group {
		vh := hash_node(d, side, elem, base_depth + 1)
		if d.too_deep || d.scratch_gate.refused {
			return 1
		}
		acc = spell.mix64(acc ~ vh)
	}
	return nonzero_hash(spell.mix64(acc ~ u64(len(v.group))))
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
	k := doc.nodes[at].kind
	if k <= .Plain {
		h = nonzero_hash(hash_scalar(d, doc, at))
		hashes[at] = h
		return h, true
	}
	empty_hash := nonzero_hash(spell.mix64((HASH_SEED_OBJ if k == .Object else HASH_SEED_ARR) ~ d.opts.seed))
	if is_empty_container(doc, at) {
		hashes[at] = empty_hash
		return empty_hash, true
	}
	if depth >= d.opts.max_depth {
		return resolve_hash_deep(d, side, at, empty_hash), true
	}
	return 0, false
}

@(private = "file", cold, require_results)
hash_member_slow :: #force_no_inline proc(
	d: ^Differ,
	side: int,
	f: ^Hash_Frame,
	k_node: tape.Node_Index,
	grouped: bool,
	base_depth: int,
	stack: ^[dynamic]Hash_Frame,
	v_node: ^tape.Node_Index,
) -> (kh: u64, pushed_group, abort: bool) {
	buf: [256]u8 = ---
	ks, _, kk, ok := read_member_key(d, side, f.c, k_node, buf[:])
	if !ok {
		return 1, false, d.scratch_gate.refused
	}
	kh = hash_member_key(kk, ks, d.opts.seed)
	if grouped && !f.c.once {
		mv, found, merr := member_val(d, side, f.node, ks, true, kk)
		if merr != nil || !found {
			return 1, false, true
		}
		if len(mv.group) > 0 {
			if base_depth + len(stack^) >= d.opts.max_depth {
				d.too_deep = true
				return 1, false, true
			}
			f.key_hash = kh
			if _, aerr := append(stack, Hash_Frame{node = tape.NO_NODE, group = mv.group, acc = HASH_SEED_ARR ~ d.opts.seed}); aerr != nil {
				return 1, false, true
			}
			return kh, true, false
		}
		v_node^ = mv.node
	}
	return kh, false, false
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
	plain_doc := .Held not_in doc.flags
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
			done := nonzero_hash(spell.mix64(f.acc ~ count))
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
			if intrinsics.expect(plain_doc && (!grouped || f.c.once) && k_node != tape.NO_NODE, true) &&
				intrinsics.expect(u8(doc.nodes[k_node].kind) - u8(tape.Kind.String) <= 1 && doc.nodes[k_node].spelling & tape.SPELLING_DECODE == 0, true) {
				kt := doc.nodes[k_node]
				kh = hash_bytes(string(doc.src[kt.lo:][:kt.n]), d.opts.seed)
			} else {
				pushed, abort: bool
				kh, pushed, abort = hash_member_slow(d, side, f, k_node, grouped, base_depth, stack, &v_node)
				if abort {
					return 1
				}
				if pushed {
					continue
				}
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

@(private = "file", cold, require_results)
hash_text_slow :: #force_no_inline proc(d: ^Differ, doc: ^tape.Document, t: tape.Token) -> u64 {
	buf: [256]u8 = ---
	s, _, ok := read_token_text(doc, t, buf[:], d.scratch)
	if !ok {
		return 1
	}
	h := hash_bytes(s, d.opts.seed)
	return spell.mix64(h ~ 0x9E3779B97F4A7C15) if t.kind == .Bytes else h
}

// Invariant: `at` is a valid index in `doc.nodes`.
@(private = "file")
hash_scalar :: #force_no_inline proc(d: ^Differ, doc: ^tape.Document, at: tape.Node_Index) -> u64 #no_bounds_check {
	t := doc.nodes[at]
	#partial switch t.kind {
	case .Null:
		return spell.mix64(1 ~ d.opts.seed)
	case .False:
		return spell.mix64(2 ~ d.opts.seed)
	case .True:
		return spell.mix64(3 ~ d.opts.seed)
	case .Number:
		return hash_number(d, doc, at)
	case .String, .Plain:
		if intrinsics.expect(t.spelling & tape.SPELLING_DECODE == 0 && .Held not_in doc.flags, true) {
			return hash_bytes(string(doc.src[t.lo:][:t.n]), d.opts.seed)
		}
		return hash_text_slow(d, doc, t)
	case .Bytes:
		return hash_text_slow(d, doc, t)
	}
	return spell.mix64(1 ~ d.opts.seed)
}

@(private, require_results)
member_key_hash :: #force_inline proc(
	d: ^Differ,
	side: int,
	c: tape.Children,
	k_node: tape.Node_Index,
	grouped, plain_doc: bool,
) -> (kh: u64, ok: bool) #no_bounds_check {
	doc := d.docs[side]
	if intrinsics.expect(plain_doc && (!grouped || c.once) && k_node != tape.NO_NODE, true) &&
		intrinsics.expect(u8(doc.nodes[k_node].kind) - u8(tape.Kind.String) <= 1 && doc.nodes[k_node].spelling & tape.SPELLING_DECODE == 0, true) {
		kt := doc.nodes[k_node]
		return hash_bytes(string(doc.src[kt.lo:][:kt.n]), d.opts.seed), true
	}
	buf: [256]u8 = ---
	ks, _, kk, read_ok := read_member_key(d, side, c, k_node, buf[:])
	if !read_ok {
		return 1, false
	}
	return hash_member_key(kk, ks, d.opts.seed), true
}

@(private = "file")
hash_member_key :: #force_inline proc "contextless" (kind: Class, ks: string, seed: u64 = 0) -> u64 {
	h := hash_bytes(ks, seed)
	if intrinsics.expect(kind == .String, true) {
		return h
	}
	return spell.mix64(h ~ (u64(kind) * 0x9E3779B97F4A7C15 + 0x517CC1B727220A95))
}
