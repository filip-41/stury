package toml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/config"
import "stury:lib/core/tape"

// Node insertion, TOML table/dotted/AoT membership rules, comment notes, and span endpoints for `Table_Tree`.

// Appends a node with `meta` under `parent`, its value token `value`, keyed by `part` (with precomputed `bits` when
// non-zero) or nil for an array element. A keyed node joins the parent's Bloom filter and lookup, the index once the
// parent holds more than `INDEXED_AFTER` members. A container node is refused past the depth limit.
@(private)
add_node :: proc(t: ^Table_Tree, parent: u32, part: ^Part, value: tape.Token, meta: Node_Meta, $VALIDATE: bool, pre_bits: u64) -> (id: u32, r: Tree_Refusal) #no_bounds_check {
	depth := t.nodes[parent].depth + 1
	if meta.kind != .Scalar && (t.nodes[parent].depth >= t.max_depth || depth >= t.max_depth) {
		return NIL, .Too_Deep
	}
	when VALIDATE {
		// Pop any reclaim marks whose subtree does not contain `parent`.
		for t.reclaim_len > 0 && parent < t.reclaim[t.reclaim_len - 1].node {
			t.reclaim_len -= 1
		}
	}
	when !VALIDATE {
		if intrinsics.expect(t.max_nodes != 0, false) {
			need := u64(2 if part != nil else 1)
			if u64(len(t.nodes)) + u64(t.keyed) + need > t.max_nodes {
				return NIL, .Too_Many_Nodes
			}
		}
	}
	id = u32(len(t.nodes))
	if len(t.nodes) == cap(t.nodes) && !grow_nodes(t) {
		return NIL, .No_Memory
	}
	// The node is written in its slot, which the reservation left unwritten.
	(^runtime.Raw_Dynamic_Array)(&t.nodes).len += 1
	if meta.kind != .Scalar {
		t.deepest = max(t.deepest, depth)
	}
	m := meta
	if part != nil && part.owned {
		m.owned_name = true
	}
	n := &t.nodes[id]
	n^ = Table_Node{value = value, parent = parent, first = NIL, last = NIL, next = NIL, depth = depth, meta = m}
	if part != nil {
		n.key_lo, n.key_n, n.key_spelling = part.tok.lo, part.tok.n, part.tok.spelling
		t.keyed += 1
		if intrinsics.expect(part.owned, false) {
			if !owned_name_put(t, id, part.name) {
				(^runtime.Raw_Dynamic_Array)(&t.nodes).len -= 1
				t.keyed -= 1
				return NIL, .No_Memory
			}
		}
	}
	p := &t.nodes[parent]
	if p.last == NIL {
		p.first = id
	} else {
		t.nodes[p.last].next = id
	}
	p.last = id
	if p.count <= INDEXED_AFTER + 1 {
		p.count += 1
	}
	if part == nil {
		return id, .None
	}
	p.bloom |= pre_bits
	if p.count <= INDEXED_AFTER {
		return id, .None
	}
	if p.count == INDEXED_AFTER + 1 {
		// The member that crossed the limit takes the earlier ones along.
		for child := p.first; child != NIL; child = t.nodes[child].next {
			if !index_insert(t, parent, child) {
				return NIL, .No_Memory
			}
		}
	} else if !index_insert(t, parent, id) {
		return NIL, .No_Memory
	}
	return id, .None
}

@(private = "file", cold)
grow_nodes :: proc(t: ^Table_Tree) -> bool {
	next_cap := 2 * cap(t.nodes)
	if t.max_nodes > 0 && t.max_nodes <= u64(max(int)) - 16 {
		next_cap = max(len(t.nodes) + 1, min(next_cap, int(t.max_nodes) + 16))
	}
	return non_zero_reserve(&t.nodes, next_cap) == nil && cap(t.nodes) > len(t.nodes)
}

// The member a dotted key's part `part` names in table `cur`, which the key creates when it is new, with its token at
// `lo`, the key part after it. An existing one is reached only when a dotted key made it.
@(private)
dotted_step :: proc(t: ^Table_Tree, cur: u32, part: ^Part, lo: u64, $VALIDATE: bool) -> (id: u32, first: bool, r: Tree_Refusal) #no_bounds_check {
	bits := config.bloom_bits(part.name)
	if (t.nodes[cur].bloom & bits) == bits {
		id = find_child_hit(t, cur, part.name)
		if id != NIL {
			n := &t.nodes[id]
			if n.meta.kind != .Table || !n.meta.dotted {
				return NIL, false, .Inline if n.meta.inline else .Duplicate
			}
			return id, false, .None
		}
	}
	id, r = add_node(t, cur, part, {lo = lo, kind = .Object, spelling = STYLE_DOTTED}, {kind = .Table, dotted = true}, VALIDATE, bits)
	return id, true, r
}

// The scalar slot a key's last part names in table `cur`. The value is set once it has been read.
@(private)
leaf_key :: proc(t: ^Table_Tree, cur: u32, part: ^Part, $VALIDATE: bool) -> (id: u32, r: Tree_Refusal) #no_bounds_check {
	bits := config.bloom_bits(part.name)
	if intrinsics.expect((t.nodes[cur].bloom & bits) == bits, false) {
		if find_child_hit(t, cur, part.name) != NIL {
			return NIL, .Duplicate
		}
	}
	return add_node(t, cur, part, {}, {kind = .Scalar}, VALIDATE, bits)
}

// A table or array element a header's path passes through, a new table's token at `lo`, the key part after it. An
// array of tables continues in its last element.
@(private)
header_step :: proc(t: ^Table_Tree, cur: u32, part: ^Part, lo: u64, $VALIDATE: bool) -> (id: u32, r: Tree_Refusal) #no_bounds_check {
	bits := config.bloom_bits(part.name)
	if (t.nodes[cur].bloom & bits) == bits {
		id = find_child_hit(t, cur, part.name)
		if id != NIL {
			n := &t.nodes[id]
			switch n.meta.kind {
			case .Table:
				if n.meta.inline {
					return NIL, .Inline
				}
				return id, .None
			case .Array:
				if !n.meta.tables {
					return NIL, .Static
				}
				return n.last, .None
			case .Scalar:
			}
			return NIL, .Not_Table
		}
	}
	return add_node(t, cur, part, {lo = lo, kind = .Object}, {kind = .Table}, VALIDATE, bits)
}

// The table a `[header]` ends in, which is new, with its token at `body`, the byte past the header, or a table only
// other headers' paths made, which keeps its token as a walk may have given it. `heads` says whether the comments
// above the header are the table's: false once a walk gave its key, as they would come after it.
@(private)
header_leaf :: proc(t: ^Table_Tree, cur: u32, part: ^Part, body: u64, $VALIDATE: bool) -> (id: u32, heads: bool, r: Tree_Refusal) #no_bounds_check {
	bits := config.bloom_bits(part.name)
	if (t.nodes[cur].bloom & bits) == bits {
		id = find_child_hit(t, cur, part.name)
		if id != NIL {
			n := &t.nodes[id]
			if n.meta.kind != .Table {
				return NIL, false, .Duplicate
			}
			if n.meta.header || n.meta.dotted || n.meta.inline || n.meta.tables {
				return NIL, false, .Inline if n.meta.inline else .Redefined
			}
			heads = !n.meta.given
			n.meta.header = true
			n.meta.given = false
			return id, heads, .None
		}
	}
	id, r = add_node(t, cur, part, {lo = body, kind = .Object}, {kind = .Table, header = true}, VALIDATE, bits)
	return id, true, r
}

// Appends (or under `VALIDATE`, reclaims in-place) the next element table of known AoT node `array`.
@(private)
array_leaf_known :: #force_inline proc(t: ^Table_Tree, array: u32, body: u64, $VALIDATE: bool) -> (id: u32, r: Tree_Refusal) #no_bounds_check {
	when VALIDATE {
		last := t.nodes[array].last
		if last != NIL {
			side := t.indexed + t.owned_len
			for k := t.reclaim_len - 1; k >= 0; k -= 1 {
				mark := t.reclaim[k]
				if mark.node == last {
					if mark.side_used == side {
						// Every node in `t.nodes[last:]` belongs to `last`'s sealed subtree with no index/owned entries.
						t.reclaim_len = k + 1
						(^runtime.Raw_Dynamic_Array)(&t.nodes).len = int(last + 1)
						n := &t.nodes[last]
						n.value = {lo = body, kind = .Object}
						n.bloom = 0
						n.first = NIL
						n.last = NIL
						n.count = 0
						n.meta = {kind = .Table, header = true}
						return last, .None
					}
					break
				}
				if mark.node < last {
					break
				}
			}
		}
		id, r = add_node(t, array, nil, {lo = body, kind = .Object}, {kind = .Table, header = true}, true, 0)
		if r == .None && t.reclaim_len < len(t.reclaim) {
			t.reclaim[t.reclaim_len] = {node = id, side_used = t.indexed + t.owned_len}
			t.reclaim_len += 1
		}
		return id, r
	} else {
		t.extended = array
		return add_node(t, array, nil, {lo = body, kind = .Object}, {kind = .Table, header = true}, false, 0)
	}
}

// The new element table of the array of tables a `[[header]]` at `start` ends in, its token at `body`, the byte past
// the header.
@(private)
array_leaf :: proc(t: ^Table_Tree, cur: u32, part: ^Part, start, body: u64, $VALIDATE: bool) -> (id: u32, r: Tree_Refusal) #no_bounds_check {
	bits := config.bloom_bits(part.name)
	array := NIL
	if (t.nodes[cur].bloom & bits) == bits {
		array = find_child_hit(t, cur, part.name)
	}
	if array == NIL {
		array, r = add_node(t, cur, part, {lo = start, kind = .Array}, {kind = .Array, tables = true}, VALIDATE, bits)
		if r != .None {
			return NIL, r
		}
	} else if n := &t.nodes[array]; n.meta.kind != .Array || !n.meta.tables {
		return NIL, .Static if n.meta.kind == .Array else .Duplicate
	}
	if cur == 0 {
		t.last_aot = array
	}
	return array_leaf_known(t, array, body, VALIDATE)
}

// A comment into the tree's list. Returns false when the list cannot grow.
@(private)
push_comment :: proc(t: ^Table_Tree, c: Comment) -> bool {
	n, err := append(&t.comments, c)
	return err == nil && n == 1 && reserve_notes(t)
}

// Makes room for the notes of one more node. A node's notes are made by a comment, so a tree holds no more of them than
// comments and inline comments, and `notes_for` never allocates past this.
@(private)
reserve_notes :: proc(t: ^Table_Tree) -> bool {
	need := len(t.comments) + t.inlines + 1
	return need <= cap(t.notes) || (reserve(&t.notes, max(need, 2 * cap(t.notes))) == nil && need <= cap(t.notes))
}

// The notes of node `id`, made on first use.
@(private)
notes_for :: proc(t: ^Table_Tree, id: u32) -> ^Notes #no_bounds_check {
	n := &t.nodes[id]
	if n.notes == 0 {
		append(&t.notes, Notes{})
		n.notes = u32(len(t.notes))
	}
	return &t.notes[n.notes - 1]
}

// Where the node `id` of `t`, a tree of `src`, ends: after a value's closing quote, at the close of a container in
// brackets or braces, and for any other table where its last member ends, or where its token is.
@(private)
end_of :: proc "contextless" (t: ^Table_Tree, src: []u8, id: u32) -> u64 #no_bounds_check {
	root := &t.nodes[id]
	if root.value.spelling == STYLE_INLINE {
		return root.value.lo + u64(root.value.n) + 1
	}
	if root.meta.kind == .Scalar {
		_, tail := bounds(src, root.value)
		return root.value.lo + u64(root.value.n) + u64(tail)
	}
	max_hi := root.value.lo
	cur := root.first
	for cur != NIL {
		n := &t.nodes[cur]
		if n.meta.kind == .Scalar {
			_, tail := bounds(src, n.value)
			max_hi = max(max_hi, n.value.lo + u64(n.value.n) + u64(tail))
		} else if n.value.spelling == STYLE_INLINE {
			max_hi = max(max_hi, n.value.lo + u64(n.value.n) + 1)
		} else {
			max_hi = max(max_hi, n.value.lo)
			if n.first != NIL {
				cur = n.first
				continue
			}
		}
		for cur != id && t.nodes[cur].next == NIL {
			cur = t.nodes[cur].parent
		}
		if cur == id {
			break
		}
		cur = t.nodes[cur].next
	}
	return max_hi
}

// The notes of node `id`, empty for a node with no comment.
@(private)
notes_of :: #force_inline proc "contextless" (t: ^Table_Tree, id: u32) -> Notes #no_bounds_check {
	n := t.nodes[id].notes
	return t.notes[n - 1] if n != 0 else {}
}
