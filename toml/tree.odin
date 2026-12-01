package toml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// The tables of a text, in the order the text defines them. A TOML text names a member where it is written, and a
// table's members may be written apart (`[a.b]` before `[a]`), so the walk reads statements into this tree and gives
// the hook its nodes in document order. Node 0 is the root table.

@(private)
NIL :: u32(max(u32))

// A text of keyed lines holds a node for about `NODE_BYTES` bytes. The tree reserves nodes for that many, and grows
// past the cap or in a denser text as it fills.
@(private)
NODE_BYTES :: 24
@(private)
MAX_RESERVED_NODES :: 1 << 20
// Small initial node reservation for early-stopping walks (`Finder`/`Scanner`) and reclaiming `validate`.
@(private)
SMALL_INIT_NODES :: 128
@(private)
VALIDATE_INIT_NODES :: 256

// The most members a table holds before its members join `Table_Tree.index`. A smaller table finds a member along its
// list.
@(private)
INDEXED_AFTER :: 16

// The slots the index holds once a table outgrows its list, a power of two. It doubles from there.
@(private)
INDEX_SLOTS :: 64

// How a container is written, in its token's `tape.CONTAINER_STYLE` bits: a table in braces or an array in brackets,
// a table a dotted key made, and on its `End` a table only other headers' paths made. A table a header made and an
// array of tables have none.
@(private)
STYLE_INLINE :: u16(1) << 13
@(private)
STYLE_DOTTED :: u16(2) << 13
@(private)
STYLE_IMPLICIT :: u16(3) << 13

#assert(STYLE_IMPLICIT == tape.CONTAINER_STYLE)

@(private)
Node_Kind :: enum u8 {
	Table  = 0,
	Array  = 1,
	Scalar = 2,
}

@(private)
Node_Meta :: bit_field u8 {
	kind:       Node_Kind | 2,
	header:     bool      | 1, // a table a `[header]` or `[[header]]` defines
	dotted:     bool      | 1, // a table a dotted key created
	inline:     bool      | 1, // a table written in braces, closed to later keys
	tables:     bool      | 1, // an array a `[[header]]` created, which more headers extend
	given:      bool      | 1, // a table other headers made, whose key a walk gave before a header defined the table
	owned_name: bool      | 1, // key name lives in `Table_Tree.owned` (escaped quoted key or `Parser.own`)
}
#assert(size_of(Node_Meta) == 1)

@(private)
Comment :: struct {
	lo: u64,
	n:  u32,
}

// One key of a path, its token and its decoded text.
@(private)
Part :: struct {
	tok:   tape.Token,
	name:  string,
	owned: bool,
}

// A 64-byte (single cache line) node of the tree. Key text is sliced directly from `Table_Tree.src` via `key_lo`/`key_n`
// unless `meta.owned_name` is set. `bloom` holds a 2-bit-per-key Bloom filter for `.Table` child lookups.
@(private)
Table_Node :: struct {
	value:        tape.Token, // 16 B: value token (role `.Value`)
	key_lo:       u64,        //  8 B: key token span offset (0 for array elements)
	bloom:        u64,        //  8 B: 2-bit per-key Bloom filter on `.Table` nodes
	key_n:        u32,        //  4 B: key token byte length
	parent:       u32,        //  4 B
	first:        u32,        //  4 B
	last:         u32,        //  4 B
	next:         u32,        //  4 B
	depth:        u32,        //  4 B: full u32 (supports 100k+ nesting depth)
	notes:        u32,        //  4 B: its comments, 1 past their index in `Table_Tree.notes`, 0 for none
	key_spelling: u16,        //  2 B: key token spelling
	count:        u8,         //  1 B: child count, saturating at `INDEXED_AFTER + 2`
	meta:         Node_Meta,  //  1 B: `Node_Kind` (2 bits) + flags (6 bits)
}
#assert(size_of(Table_Node) == 64)

// Reconstructs the `.Key` token for a keyed member node `n`.
@(private)
key_token :: #force_inline proc "contextless" (n: ^Table_Node) -> tape.Token {
	return {lo = n.key_lo, n = n.key_n, kind = .String, role = .Key, spelling = n.key_spelling}
}

// Open-addressing entry for nodes with `meta.owned_name == true` (`id_plus1 == 0` means empty slot).
@(private)
Owned_Slot :: struct {
	id_plus1: u32,
	name:     string,
}

// Reclaimable AoT element root tracked during `$VALIDATE` parsing.
// Invariant: while on the stack, every node at index `>= node` is `node` or a descendant of `node`.
@(private)
Reclaim_Mark :: struct {
	node:      u32,
	side_used: int, // `t.indexed + t.owned_len` at element creation
}

// The comments of a node that has any.
@(private)
Notes :: struct {
	head, heads: u32,     // the comments above, a range of `Table_Tree.comments`
	foot, foots: u32,     // the comments before the close
	inline:      Comment, // the comment on the line where the value ends
}

@(private)
Table_Tree :: struct {
	allocator:   runtime.Allocator,
	src:         []u8,
	nodes:       [dynamic]Table_Node,
	comments:    [dynamic]Comment,
	notes:       [dynamic]Notes,
	index:       []u64,        // open addressing: a slot is 0 or a member's name hash's high half over its id plus 1
	indexed:     int,          // the slots in use
	owned:       []Owned_Slot, // open addressing for escaped / owned key names (nil on clean TOML)
	owned_len:   int,
	names:       runtime.Arena,
	keyed:       int,          // the nodes with a key
	inlines:     int,          // the comments set on a value's line, which may replace one another
	max_depth:   u32,
	deepest:     u32,          // the depth of the deepest container node, 0 for the root alone
	extended:    u32,          // the array of tables a header last added an element to, `NIL` once the walk took it
	last_aot:    u32,          // 1-entry cache of the last root-level `[[header]]` array node (`NIL` if none)
	has_date:    bool,         // whether any date-time value was parsed into the tree
	reclaim:     [8]Reclaim_Mark,
	reclaim_len: int,
}

// Why an insertion refused.
@(private)
Tree_Refusal :: enum u8 {
	None,
	Redefined, // a table written twice, or a header over a dotted table
	Duplicate, // a key written twice
	Inline,    // a key or header into an inline table
	Static,    // a header into an array no header created
	Not_Table, // a header through a value that is no table
	Too_Deep,
	No_Memory,
}

@(private)
tree_init :: proc(t: ^Table_Tree, src: []u8, max_depth: u32, init_cap: int, allocator: runtime.Allocator) -> bool {
	t.allocator = allocator
	t.src = src
	t.max_depth = max_depth
	t.extended = NIL
	t.last_aot = NIL
	cap_nodes := init_cap if init_cap > 0 else min(len(src) / NODE_BYTES, MAX_RESERVED_NODES) + 16
	// A node is written whole when it is appended, so the reservation is not zeroed.
	err: runtime.Allocator_Error
	t.nodes, err = runtime.non_zero_make_dynamic_array_len_cap([dynamic]Table_Node, 0, cap_nodes, allocator)
	if err != nil {
		return false
	}
	t.comments.allocator = allocator
	t.notes.allocator = allocator
	t.names = {backing_allocator = allocator, minimum_block_size = 4096}
	append(&t.nodes, Table_Node{meta = {kind = .Table, header = true}, parent = NIL, first = NIL, last = NIL, next = NIL, value = {kind = .Object}})
	return true
}

@(private)
tree_destroy :: proc(t: ^Table_Tree) {
	delete(t.nodes)
	delete(t.comments)
	delete(t.notes)
	delete(t.index, t.allocator)
	delete(t.owned, t.allocator)
	runtime.arena_destroy(&t.names)
}

// Returns the decoded key name of node `id`: a zero-copy slice of `t.src` unless `meta.owned_name` is set.
@(private)
node_name :: #force_inline proc "contextless" (t: ^Table_Tree, id: u32) -> string #no_bounds_check {
	n := &t.nodes[id]
	if intrinsics.expect(!n.meta.owned_name, true) {
		return string(t.src[n.key_lo:][:n.key_n])
	}
	return owned_name_get(t, id)
}

@(private, cold)
owned_name_get :: #force_no_inline proc "contextless" (t: ^Table_Tree, id: u32) -> string #no_bounds_check {
	key := id + 1
	mask := len(t.owned) - 1
	for i := int(id * 0x9e3779b1) & mask;; i = (i + 1) & mask {
		s := t.owned[i]
		if s.id_plus1 == key {
			return s.name
		}
		if s.id_plus1 == 0 {
			return ""
		}
	}
}

@(private, cold)
owned_name_put :: #force_no_inline proc(t: ^Table_Tree, id: u32, name: string) -> bool #no_bounds_check {
	if 4 * (t.owned_len + 1) > 3 * len(t.owned) {
		old := t.owned
		size := 2 * len(old) if len(old) > 0 else 32
		grown, err := make([]Owned_Slot, size, t.allocator)
		if err != nil {
			return false
		}
		mask := size - 1
		for s in old {
			if s.id_plus1 != 0 {
				i := int((s.id_plus1 - 1) * 0x9e3779b1) & mask
				for grown[i].id_plus1 != 0 {
					i = (i + 1) & mask
				}
				grown[i] = s
			}
		}
		delete(old, t.allocator)
		t.owned = grown
	}
	mask := len(t.owned) - 1
	i := int(id * 0x9e3779b1) & mask
	for t.owned[i].id_plus1 != 0 {
		i = (i + 1) & mask
	}
	t.owned[i] = {id_plus1 = id + 1, name = name}
	t.owned_len += 1
	return true
}

// 2-bit per-key Bloom mask for fast negative child-lookup filtering on small and medium tables.
@(private)
bloom_bits :: #force_inline proc "contextless" (name: string) -> u64 #no_bounds_check {
	n := len(name)
	p := raw_data(name)
	h: u64
	if n >= 4 {
		h = u64(intrinsics.unaligned_load((^u32)(p))) | (u64(intrinsics.unaligned_load((^u32)(p[n - 4:]))) << 32)
	} else if n > 0 {
		h = u64(p[0]) | (u64(p[n >> 1]) << 8) | (u64(p[n - 1]) << 16)
	}
	h = (h ~ u64(n)) * 0x9e3779b97f4a7c15
	return (u64(1) << (h >> 58)) | (u64(1) << ((h >> 52) & 63))
}

// The hash of member `name` of table `parent`: the name read as up to two overlapping words a call, or sixteen bytes a
// round for a longer one, folded by a full multiply.
@(private)
name_hash :: #force_inline proc "contextless" (parent: u32, name: string) -> u64 #no_bounds_check {
	fold :: #force_inline proc "contextless" (x, y: u64) -> u64 {
		product := u128(x) * u128(y)
		return u64(product) ~ u64(product >> 64)
	}
	word :: #force_inline proc "contextless" (p: [^]u8, $T: typeid) -> u64 {
		return u64(intrinsics.unaligned_load((^T)(p)))
	}
	n := len(name)
	p := raw_data(name)
	h := u64(parent) * 0x9e3779b97f4a7c15 + u64(n)
	a, b: u64
	switch {
	case n > 16:
		i := 0
		for ; n - i > 16; i += 16 {
			h = fold(word(p[i:], u64) ~ 0xa0761d6478bd642f, word(p[i + 8:], u64) ~ h)
		}
		a, b = word(p[n - 16:], u64), word(p[n - 8:], u64)
	case n >= 8:
		a, b = word(p, u64), word(p[n - 8:], u64)
	case n >= 4:
		a, b = word(p, u32), word(p[n - 4:], u32)
	case n > 0:
		a = u64(p[0]) << 16 | u64(p[n >> 1]) << 8 | u64(p[n - 1])
	}
	return fold(a ~ 0xe7037ed1a0b428db, b ~ h ~ 0x8ebc6af09c88c6e3)
}

@(private)
find_child :: proc "contextless" (t: ^Table_Tree, parent: u32, name: string) -> u32 #no_bounds_check {
	p := &t.nodes[parent]
	bits := bloom_bits(name)
	if (p.bloom & bits) != bits {
		return NIL
	}
	return find_child_hit(t, parent, name)
}

// Scans `parent`'s child list or index after a Bloom filter hit.
@(private)
find_child_hit :: proc "contextless" (t: ^Table_Tree, parent: u32, name: string) -> u32 #no_bounds_check {
	if t.nodes[parent].count <= INDEXED_AFTER {
		for id := t.nodes[parent].first; id != NIL; id = t.nodes[id].next {
			// The length and the first byte part most names without a call.
			m := node_name(t, id)
			if len(m) == len(name) && (len(m) == 0 || m[0] == name[0]) && m == name {
				return id
			}
		}
		return NIL
	}
	return index_find(t, parent, name)
}

// The member `name` of `parent` in the index, or NIL.
@(private)
index_find :: proc "contextless" (t: ^Table_Tree, parent: u32, name: string) -> u32 #no_bounds_check {
	tag := u32(name_hash(parent, name) >> 32)
	mask := len(t.index) - 1
	for i := int(tag) & mask;; i = (i + 1) & mask {
		slot := t.index[i]
		if slot == 0 {
			return NIL
		}
		if u32(slot >> 32) == tag {
			id := u32(slot) - 1
			if t.nodes[id].parent == parent && node_name(t, id) == name {
				return id
			}
		}
	}
}

// Adds member `id` of `parent` to the index, which doubles when three slots in four are in use.
@(private)
index_insert :: proc(t: ^Table_Tree, parent, id: u32) -> bool #no_bounds_check {
	if 4 * (t.indexed + 1) > 3 * len(t.index) && !index_grow(t) {
		return false
	}
	tag := u32(name_hash(parent, node_name(t, id)) >> 32)
	mask := len(t.index) - 1
	i := int(tag) & mask
	for t.index[i] != 0 {
		i = (i + 1) & mask
	}
	t.index[i] = u64(tag) << 32 | u64(id + 1)
	t.indexed += 1
	return true
}

// Makes the index twice as large, or `INDEX_SLOTS` when it is the first.
@(private)
index_grow :: #force_no_inline proc(t: ^Table_Tree) -> bool #no_bounds_check {
	old := t.index
	size := 2 * len(old) if len(old) > 0 else INDEX_SLOTS
	grown, err := make([]u64, size, t.allocator)
	if err != nil {
		return false
	}
	mask := size - 1
	for slot in old {
		if slot != 0 {
			i := int(u32(slot >> 32)) & mask
			for grown[i] != 0 {
				i = (i + 1) & mask
			}
			grown[i] = slot
		}
	}
	delete(old, t.allocator)
	t.index = grown
	return true
}

// Appends a node with `meta` under `parent`, its value token `value`, keyed by `part` (with precomputed `bits` when
// non-zero) or nil for an array element. A keyed node joins the parent's Bloom filter and lookup, the index once the
// parent holds more than `INDEXED_AFTER` members. A container node is refused past the depth limit.
@(private)
add_node :: proc(t: ^Table_Tree, parent: u32, part: ^Part, value: tape.Token, meta: Node_Meta, pre_bits: u64 = 0) -> (id: u32, r: Tree_Refusal) #no_bounds_check {
	depth := t.nodes[parent].depth + 1
	if meta.kind != .Scalar && depth + 1 > t.max_depth {
		return NIL, .Too_Deep
	}
	// Pop any reclaim marks whose subtree does not contain `parent`.
	for t.reclaim_len > 0 && parent < t.reclaim[t.reclaim_len - 1].node {
		t.reclaim_len -= 1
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
	p.bloom |= pre_bits if pre_bits != 0 else bloom_bits(part.name)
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

@(private, cold)
grow_nodes :: proc(t: ^Table_Tree) -> bool {
	return non_zero_reserve(&t.nodes, 2 * cap(t.nodes)) == nil
}

// The member a dotted key's part `part` names in table `cur`, which the key creates when it is new, with its token at
// `lo`, the key part after it. An existing one is reached only when a dotted key made it.
@(private)
dotted_step :: proc(t: ^Table_Tree, cur: u32, part: ^Part, lo: u64) -> (id: u32, first: bool, r: Tree_Refusal) #no_bounds_check {
	bits := bloom_bits(part.name)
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
	id, r = add_node(t, cur, part, {lo = lo, kind = .Object, spelling = STYLE_DOTTED}, {kind = .Table, dotted = true}, bits)
	return id, true, r
}

// The scalar slot a key's last part names in table `cur`. The value is set once it has been read.
// 2-bit Bloom check filters negative lookups before scanning children.
@(private)
leaf_key :: proc(t: ^Table_Tree, cur: u32, part: ^Part) -> (id: u32, r: Tree_Refusal) #no_bounds_check {
	bits := bloom_bits(part.name)
	if intrinsics.expect((t.nodes[cur].bloom & bits) == bits, false) {
		if find_child_hit(t, cur, part.name) != NIL {
			return NIL, .Duplicate
		}
	}
	return add_node(t, cur, part, {}, {kind = .Scalar}, bits)
}

// A table or array element a header's path passes through, a new table's token at `lo`, the key part after it. An
// array of tables continues in its last element.
@(private)
header_step :: proc(t: ^Table_Tree, cur: u32, part: ^Part, lo: u64) -> (id: u32, r: Tree_Refusal) #no_bounds_check {
	bits := bloom_bits(part.name)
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
	return add_node(t, cur, part, {lo = lo, kind = .Object}, {kind = .Table}, bits)
}

// The table a `[header]` ends in, which is new, with its token at `body`, the byte past the header, or a table only
// other headers' paths made, which keeps its token as a walk may have given it. `heads` says whether the comments
// above the header are the table's: false once a walk gave its key, as they would come after it.
@(private)
header_leaf :: proc(t: ^Table_Tree, cur: u32, part: ^Part, body: u64) -> (id: u32, heads: bool, r: Tree_Refusal) #no_bounds_check {
	bits := bloom_bits(part.name)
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
	id, r = add_node(t, cur, part, {lo = body, kind = .Object}, {kind = .Table, header = true}, bits)
	return id, true, r
}

// Appends (or under `VALIDATE`, reclaims in-place) the next element table of known AoT node `array`.
@(private)
array_leaf_known :: #force_inline proc(t: ^Table_Tree, array: u32, body: u64, $VALIDATE: bool) -> (id: u32, r: Tree_Refusal) #no_bounds_check {
	t.extended = array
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
		id, r = add_node(t, array, nil, {lo = body, kind = .Object}, {kind = .Table, header = true})
		if r == .None && t.reclaim_len < len(t.reclaim) {
			t.reclaim[t.reclaim_len] = {node = id, side_used = t.indexed + t.owned_len}
			t.reclaim_len += 1
		}
		return id, r
	} else {
		return add_node(t, array, nil, {lo = body, kind = .Object}, {kind = .Table, header = true})
	}
}

// The new element table of the array of tables a `[[header]]` at `start` ends in, its token at `body`, the byte past
// the header.
@(private)
array_leaf :: proc(t: ^Table_Tree, cur: u32, part: ^Part, start, body: u64, $VALIDATE: bool) -> (id: u32, r: Tree_Refusal) #no_bounds_check {
	bits := bloom_bits(part.name)
	array := NIL
	if (t.nodes[cur].bloom & bits) == bits {
		array = find_child_hit(t, cur, part.name)
	}
	if array == NIL {
		array, r = add_node(t, cur, part, {lo = start, kind = .Array}, {kind = .Array, tables = true}, bits)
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
	_, err := append(&t.comments, c)
	return err == nil && reserve_notes(t)
}

// Makes room for the notes of one more node. A node's notes are made by a comment, so a tree holds no more of them than
// comments and inline comments, and `notes_for` never allocates past this.
@(private)
reserve_notes :: proc(t: ^Table_Tree) -> bool {
	need := len(t.comments) + t.inlines + 1
	return need <= cap(t.notes) || reserve(&t.notes, max(need, 2 * cap(t.notes))) == nil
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
end_of :: proc "contextless" (t: ^Table_Tree, src: []u8, id: u32) -> u64 {
	x := id
	for {
		n := &t.nodes[x]
		switch {
		case n.meta.kind == .Scalar:
			_, tail := bounds(src, n.value)
			return n.value.lo + u64(n.value.n) + u64(tail)
		case n.value.spelling == STYLE_INLINE:
			return n.value.lo + u64(n.value.n) + 1
		case n.last == NIL:
			return n.value.lo
		}
		x = n.last
	}
}

// The notes of node `id`, empty for a node with no comment.
@(private)
notes_of :: #force_inline proc "contextless" (t: ^Table_Tree, id: u32) -> Notes #no_bounds_check {
	n := t.nodes[id].notes
	return t.notes[n - 1] if n != 0 else {}
}
