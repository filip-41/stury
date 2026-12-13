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
@(private = "file")
NODE_BYTES :: 24
@(private = "file")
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
@(private = "file")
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
	max_nodes:   u64,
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
	Too_Many_Nodes,
	No_Memory,
}

@(private)
tree_init :: proc(t: ^Table_Tree, src: []u8, max_depth: u32, max_nodes: u64, init_cap: int, allocator: runtime.Allocator) -> bool {
	t.allocator = allocator
	t.src = src
	t.max_depth = max_depth
	t.max_nodes = max_nodes
	t.extended = NIL
	t.last_aot = NIL
	cap_nodes := init_cap if init_cap > 0 else min(len(src) / NODE_BYTES, MAX_RESERVED_NODES) + 16
	// A finite node budget also bounds the initial reservation: without this a small --max-nodes on a large
	// input still reserves up to MAX_RESERVED_NODES nodes (tens of MiB) before the limit is ever checked.
	if max_nodes > 0 {
		cap_nodes = min(cap_nodes, int(max_nodes) + 16 if max_nodes <= u64(max(int)) - 16 else cap_nodes)
	}
	// A node is written whole when it is appended, so the reservation is not zeroed.
	err: runtime.Allocator_Error
	t.nodes, err = runtime.non_zero_make_dynamic_array_len_cap([dynamic]Table_Node, 0, cap_nodes, allocator)
	if err != nil || cap(t.nodes) == 0 {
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

@(private = "file", cold)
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
		if err != nil || len(grown) < size {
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
@(private = "file")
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
@(private = "file")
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
@(private = "file")
index_grow :: #force_no_inline proc(t: ^Table_Tree) -> bool #no_bounds_check {
	old := t.index
	size := 2 * len(old) if len(old) > 0 else INDEX_SLOTS
	grown, err := make([]u64, size, t.allocator)
	if err != nil || len(grown) < size {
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
