package hcl

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/config"
import "stury:lib/core/tape"

// Adaptive indexed HCL2 JSON-spec tree (`<= 16` Bloom-filtered linear sibling scan, `> 16` single-hash tagged `[]u64`
// open-addressed slot table in `hook.scratch` with zero key string copies). Merges sibling labeled blocks
// (`resource "aws_instance" "web"` + `"db"`) in O(N) and promotes repeated identical `(type, labels...)` blocks
// in-place to `.Array` without re-parenting children.

@(private)
NIL :: u32(max(u32))

@(private = "file")
NODE_BYTES :: 20
@(private = "file")
MAX_RESERVED_NODES :: 1 << 20
@(private)
INDEXED_AFTER :: 16
@(private = "file")
INDEX_SLOTS :: 64

@(private)
Node_Kind :: enum u8 {
	Object = 0,
	Array  = 1,
	Scalar = 2,
}

@(private)
Node_Meta :: bit_field u8 {
	kind:           Node_Kind | 2,
	is_block:       bool      | 1,
	is_block_array: bool      | 1,
	is_label_map:   bool      | 1,
	indexed:        bool      | 1,
	_reserved:      u8        | 2,
}
#assert(size_of(Node_Meta) == 1)

@(private)
Comment :: struct {
	lo:       u64,
	n:        u32,
	spelling: u16, // `tape.fact_spelling(lead, tail)`: `#`=(1,0), `//`=(2,0), `/* */`=(2,2)
}

@(private)
Notes :: struct {
	head, heads: u32,
	foot, foots: u32,
	inline:      Comment,
}

// 64-byte (single cache line) tree node. Key text stays a zero-copy span `(key_lo, key_n, key_spelling)` into `src`.
// `bloom` holds a 2-bit-per-key Bloom filter on `.Object` nodes for fast negative child lookups.
// On `meta.is_label_map` wrappers (`STYLE_IMPLICIT`), `value.n` stores the remaining `label_arity` (never emitted on walk).
@(private)
Hcl_Node :: struct {
	value:        tape.Token, // 16 B
	key_lo:       u64,        //  8 B
	bloom:        u64,        //  8 B
	key_n:        u32,        //  4 B
	parent:       u32,        //  4 B
	first:        u32,        //  4 B
	last:         u32,        //  4 B
	next:         u32,        //  4 B
	notes:        u32,        //  4 B: 1-based index into `Hcl_Tree.notes`, 0 for none
	depth:        u32,        //  4 B: nesting depth in JSON-spec tree (0 = root)
	key_spelling: u16,        //  2 B
	count:        u8,         //  1 B: direct child count saturated at `INDEXED_AFTER + 2`
	meta:         Node_Meta,  //  1 B
}
#assert(size_of(Hcl_Node) == 64)

@(private)
Key_Span :: struct {
	lo:       u64,
	n:        u32,
	spelling: u16,
}

@(private)
key_token :: #force_inline proc "contextless" (n: ^Hcl_Node) -> tape.Token {
	return {lo = n.key_lo, n = n.key_n, kind = .String, role = .Key, spelling = n.key_spelling}
}

@(private)
Tree_Refusal :: enum u8 {
	None,
	Duplicate,
	Label_Arity,
	Too_Deep,
	Too_Many_Nodes,
	No_Memory,
}

@(private)
Hcl_Tree :: struct {
	allocator: runtime.Allocator,
	src:       []u8,
	nodes:     [dynamic]Hcl_Node,
	comments:  [dynamic]Comment,
	notes:     [dynamic]Notes,
	index:     []u64, // open-addressed `(u64(tag) << 32) | u64(child_id + 1)` slots (`0` = empty)
	indexed:   int,
	keyed:     int,
	max_depth: u64,
	max_nodes: u64,
	deepest:   u32,
}

@(private)
tree_init :: proc(t: ^Hcl_Tree, src: []u8, max_depth, max_nodes: u64, allocator: runtime.Allocator, pre_size := true) -> bool {
	t^ = {
		allocator = allocator,
		src       = src,
		max_depth = max_depth,
		max_nodes = max_nodes,
	}
	cap_nodes := (min(len(src) / NODE_BYTES, MAX_RESERVED_NODES) + 16) if pre_size else 16
	if max_nodes > 0 && u64(cap_nodes) > max_nodes + 16 {
		cap_nodes = int(min(max_nodes + 16, u64(MAX_RESERVED_NODES)))
	}
	err: runtime.Allocator_Error
	t.nodes, err = runtime.non_zero_make_dynamic_array_len_cap([dynamic]Hcl_Node, 0, cap_nodes, allocator)
	if err != nil || cap(t.nodes) == 0 {
		return false
	}
	t.comments.allocator = allocator
	t.notes.allocator = allocator
	append(&t.nodes, Hcl_Node{
		value  = {kind = .Object},
		parent = NIL,
		first  = NIL,
		last   = NIL,
		next   = NIL,
		meta   = {kind = .Object},
	})
	return true
}

@(private)
tree_destroy :: proc(t: ^Hcl_Tree) {
	delete(t.nodes)
	delete(t.comments)
	delete(t.notes)
	delete(t.index, t.allocator)
	t^ = {}
}

// 2-bit per-key Bloom mask for fast negative child-lookup filtering on small and medium objects.
@(private = "file")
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

// Word-at-a-time multiplicative hash of `(parent, name)` matching `toml/tree.odin`.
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

@(private = "file")
key_bloom_bits :: #force_inline proc "contextless" (t: ^Hcl_Tree, k: Key_Span) -> u64 #no_bounds_check {
	if intrinsics.expect((k.spelling & tape.SPELLING_DECODE) == 0, true) {
		return bloom_bits(string(t.src[k.lo:][:k.n]))
	}
	return key_bloom_bits_decoded(t, k)
}

@(private = "file", cold)
key_bloom_bits_decoded :: #force_no_inline proc "contextless" (t: ^Hcl_Tree, k: Key_Span) -> u64 #no_bounds_check {
	st := config.quoted_stream_init(t.src, {lo = k.lo, n = k.n, kind = .String, spelling = k.spelling}, .Hcl)
	first: [4]u8
	tail: [4]u8
	total := 0
	for {
		piece, ok := config.quoted_stream_next(&st)
		if !ok {
			break
		}
		for b in piece {
			if total < 4 {
				first[total] = b
				tail[total] = b
			} else {
				tail[0], tail[1], tail[2], tail[3] = tail[1], tail[2], tail[3], b
			}
			total += 1
		}
	}
	h: u64
	if total >= 4 {
		h = u64(intrinsics.unaligned_load((^u32)(&first[0]))) | (u64(intrinsics.unaligned_load((^u32)(&tail[0]))) << 32)
	} else if total > 0 {
		h = u64(first[0]) | (u64(first[total >> 1]) << 8) | (u64(first[total - 1]) << 16)
	}
	h = (h ~ u64(total)) * 0x9e3779b97f4a7c15
	return (u64(1) << (h >> 58)) | (u64(1) << ((h >> 52) & 63))
}

@(private = "file")
key_tag :: #force_inline proc "contextless" (t: ^Hcl_Tree, parent: u32, k: Key_Span) -> u32 #no_bounds_check {
	if intrinsics.expect((k.spelling & tape.SPELLING_DECODE) == 0, true) {
		return u32(name_hash(parent, string(t.src[k.lo:][:k.n])) >> 32)
	}
	return key_tag_decoded(t, parent, k)
}

// Zero-allocation streaming equivalent of `u32(name_hash(parent, decoded) >> 32)` over `config.Quoted_Stream`.
@(private = "file", cold)
key_tag_decoded :: #force_no_inline proc "contextless" (t: ^Hcl_Tree, parent: u32, k: Key_Span) -> u32 #no_bounds_check {
	fold :: #force_inline proc "contextless" (x, y: u64) -> u64 {
		product := u128(x) * u128(y)
		return u64(product) ~ u64(product >> 64)
	}
	word :: #force_inline proc "contextless" (p: [^]u8) -> u64 {
		return intrinsics.unaligned_load((^u64)(p))
	}
	tok := tape.Token{lo = k.lo, n = k.n, kind = .String, spelling = k.spelling}
	st := config.quoted_stream_init(t.src, tok, .Hcl)
	small: [16]u8 = ---
	total := 0
	for {
		piece, ok := config.quoted_stream_next(&st)
		if !ok {
			break
		}
		if total < 16 {
			take := min(len(piece), 16 - total)
			for i in 0 ..< take {
				small[total + i] = piece[i]
			}
		}
		total += len(piece)
	}
	if total <= 16 {
		return u32(name_hash(parent, string(small[:total])) >> 32)
	}
	h := u64(parent) * 0x9e3779b97f4a7c15 + u64(total)
	st2 := config.quoted_stream_init(t.src, tok, .Hcl)
	blk: [16]u8 = ---
	last16: [16]u8 = ---
	tail_start := total - 16
	pos := 0
	idx := 0
	for {
		piece, ok := config.quoted_stream_next(&st2)
		if !ok {
			break
		}
		for b in piece {
			blk[pos] = b
			pos += 1
			if idx >= tail_start {
				last16[idx - tail_start] = b
			}
			idx += 1
			if pos == 16 && idx < total {
				h = fold(word(&blk[0]) ~ 0xa0761d6478bd642f, word(&blk[8]) ~ h)
				pos = 0
			}
		}
	}
	a := word(&last16[0])
	b := word(&last16[8])
	return u32(fold(a ~ 0xe7037ed1a0b428db, b ~ h ~ 0x8ebc6af09c88c6e3) >> 32)
}

@(private = "file")
same_key_str :: #force_inline proc "contextless" (t: ^Hcl_Tree, k: Key_Span, name: string) -> bool #no_bounds_check {
	if intrinsics.expect((k.spelling & tape.SPELLING_DECODE) == 0, true) {
		return int(k.n) == len(name) && string(t.src[k.lo:][:k.n]) == name
	}
	st := config.quoted_stream_init(t.src, {lo = k.lo, n = k.n, kind = .String, spelling = k.spelling}, .Hcl)
	pos := 0
	for {
		piece, ok := config.quoted_stream_next(&st)
		if !ok {
			return pos == len(name)
		}
		if len(piece) > len(name) - pos || string(piece) != name[pos : pos + len(piece)] {
			return false
		}
		pos += len(piece)
	}
}

@(private)
same_key_span :: #force_inline proc "contextless" (t: ^Hcl_Tree, a, b: Key_Span) -> bool #no_bounds_check {
	if ((a.spelling ~ b.spelling) & SPELLING_EXPR_KEY) != 0 {
		return false
	}
	if intrinsics.expect(((a.spelling | b.spelling) & tape.SPELLING_DECODE) == 0, true) {
		if a.n != b.n {
			return false
		}
		sa := t.src[a.lo:][:a.n]
		sb := t.src[b.lo:][:b.n]
		return a.n == 0 || (sa[0] == sb[0] && string(sa) == string(sb))
	}
	return config.stream_quoted_same_text(
		t.src, {lo = a.lo, n = a.n, kind = .String, spelling = a.spelling},
		t.src, {lo = b.lo, n = b.n, kind = .String, spelling = b.spelling},
		.Hcl,
	)
}

@(private = "file", cold)
index_grow :: #force_no_inline proc(t: ^Hcl_Tree, need: int) -> bool #no_bounds_check {
	old := t.index
	target := max(len(old) * 2, INDEX_SLOTS)
	for 4 * (t.indexed + need) > 3 * target {
		target *= 2
	}
	grown, err := make([]u64, target, t.allocator)
	if err != nil || len(grown) < target {
		delete(grown, t.allocator)
		return false
	}
	mask := target - 1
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

@(private = "file")
index_put_tag :: #force_inline proc(t: ^Hcl_Tree, child_id, tag: u32) -> bool #no_bounds_check {
	if len(t.index) == 0 || 4 * (t.indexed + 1) > 3 * len(t.index) {
		if !index_grow(t, 1) {
			return false
		}
	}
	mask := len(t.index) - 1
	i := int(tag) & mask
	for t.index[i] != 0 {
		i = (i + 1) & mask
	}
	t.index[i] = (u64(tag) << 32) | u64(child_id + 1)
	t.indexed += 1
	return true
}

@(private = "file")
index_replace :: proc "contextless" (t: ^Hcl_Tree, old_id, new_id, tag: u32) #no_bounds_check {
	if len(t.index) == 0 {
		return
	}
	mask := len(t.index) - 1
	want := (u64(tag) << 32) | u64(old_id + 1)
	repl := (u64(tag) << 32) | u64(new_id + 1)
	i := int(tag) & mask
	for t.index[i] != 0 {
		if t.index[i] == want {
			t.index[i] = repl
			return
		}
		i = (i + 1) & mask
	}
}

@(private = "file", cold)
promote_parent_index :: #force_no_inline proc(t: ^Hcl_Tree, parent_id: u32) -> bool #no_bounds_check {
	p := &t.nodes[parent_id]
	if p.meta.indexed {
		return true
	}
	need := int(p.count)
	if len(t.index) == 0 || 4 * (t.indexed + need) > 3 * len(t.index) {
		if !index_grow(t, need) {
			return false
		}
	}
	mask := len(t.index) - 1
	cid := p.first
	for cid != NIL {
		nd := &t.nodes[cid]
		tag := key_tag(t, parent_id, {nd.key_lo, nd.key_n, nd.key_spelling})
		i := int(tag) & mask
		for t.index[i] != 0 {
			i = (i + 1) & mask
		}
		t.index[i] = (u64(tag) << 32) | u64(cid + 1)
		t.indexed += 1
		cid = nd.next
	}
	p.meta.indexed = true
	return true
}

// Looks up a direct keyed child of `parent_id` matching `k`, returning `(child_id, bits, tag, has_tag)`.
// Computes `bloom_bits` once and hashes at most once (only when `parent_id` is indexed and Bloom matches).
@(private)
find_child_for_insert :: proc(t: ^Hcl_Tree, parent_id: u32, k: Key_Span) -> (cid: u32, bits: u64, tag: u32, has_tag: bool) #no_bounds_check {
	bits = key_bloom_bits(t, k)
	p := &t.nodes[parent_id]
	if (p.bloom & bits) != bits {
		return NIL, bits, 0, false
	}
	if !p.meta.indexed {
		cur := p.first
		for cur != NIL {
			nd := &t.nodes[cur]
			if same_key_span(t, {nd.key_lo, nd.key_n, nd.key_spelling}, k) {
				return cur, bits, 0, false
			}
			cur = nd.next
		}
		return NIL, bits, 0, false
	}
	tag = key_tag(t, parent_id, k)
	mask := len(t.index) - 1
	for i := int(tag) & mask;; i = (i + 1) & mask {
		slot := t.index[i]
		if slot == 0 {
			return NIL, bits, tag, true
		}
		if u32(slot >> 32) == tag {
			id := u32(slot) - 1
			nd := &t.nodes[id]
			if nd.parent == parent_id && same_key_span(t, {nd.key_lo, nd.key_n, nd.key_spelling}, k) {
				return id, bits, tag, true
			}
		}
	}
}

// Looks up a direct keyed child of `parent_id` by decoded string `name` (used by `records` path lookup).
@(private)
find_child_str :: proc "contextless" (t: ^Hcl_Tree, parent_id: u32, name: string) -> u32 #no_bounds_check {
	p := &t.nodes[parent_id]
	bits := bloom_bits(name)
	if (p.bloom & bits) != bits {
		return NIL
	}
	if !p.meta.indexed {
		cid := p.first
		for cid != NIL {
			nd := &t.nodes[cid]
			if same_key_str(t, {nd.key_lo, nd.key_n, nd.key_spelling}, name) {
				return cid
			}
			cid = nd.next
		}
		return NIL
	}
	tag := u32(name_hash(parent_id, name) >> 32)
	mask := len(t.index) - 1
	for i := int(tag) & mask;; i = (i + 1) & mask {
		slot := t.index[i]
		if slot == 0 {
			return NIL
		}
		if u32(slot >> 32) == tag {
			cid := u32(slot) - 1
			nd := &t.nodes[cid]
			if nd.parent == parent_id && same_key_str(t, {nd.key_lo, nd.key_n, nd.key_spelling}, name) {
				return cid
			}
		}
	}
}

@(private)
alloc_node :: #force_inline proc(t: ^Hcl_Tree, nd: Hcl_Node, has_key: bool) -> (id: u32, ref: Tree_Refusal) #no_bounds_check {
	if intrinsics.expect(t.max_nodes != 0, false) {
		next_total := u64(len(t.nodes)) + 1 + u64(t.keyed) + (1 if has_key else 0)
		if next_total > t.max_nodes {
			return NIL, .Too_Many_Nodes
		}
	}
	if intrinsics.expect(u64(len(t.nodes)) >= u64(tape.NO_NODE) - 1, false) {
		return NIL, .No_Memory
	}
	if n, err := append(&t.nodes, nd); err != nil || n == 0 {
		return NIL, .No_Memory
	}
	if has_key {
		t.keyed += 1
	}
	if nd.meta.kind != .Scalar && nd.depth > t.deepest {
		t.deepest = nd.depth
	}
	return u32(len(t.nodes) - 1), .None
}

// Appends child `child_id` (already allocated) to `parent_id`'s singly-linked child list and updates Bloom + adaptive index.
@(private)
link_child :: #force_inline proc(t: ^Hcl_Tree, parent_id, child_id: u32, keyed: bool, bits: u64 = 0, tag: u32 = 0, has_tag := false) -> Tree_Refusal #no_bounds_check {
	p := &t.nodes[parent_id]
	c := &t.nodes[child_id]
	c.parent = parent_id
	c.next = NIL
	if p.last != NIL {
		t.nodes[p.last].next = child_id
	} else {
		p.first = child_id
	}
	p.last = child_id
	if p.count < INDEXED_AFTER + 2 {
		p.count += 1
	}
	if keyed {
		p.bloom |= bits
		if p.meta.indexed {
			use_tag := tag if has_tag else key_tag(t, parent_id, {c.key_lo, c.key_n, c.key_spelling})
			if !index_put_tag(t, child_id, use_tag) {
				return .No_Memory
			}
		} else if p.count > INDEXED_AFTER {
			if !promote_parent_index(t, parent_id) {
				return .No_Memory
			}
		}
	}
	return .None
}

// Inserts a new keyed member (attribute or object entry) into object `parent_id`, refusing duplicates.
@(private)
insert_member :: proc(t: ^Hcl_Tree, parent_id: u32, key: Key_Span, val: tape.Token, kind: Node_Kind) -> (id: u32, ref: Tree_Refusal) #no_bounds_check {
	existing, bits, tag, has_tag := find_child_for_insert(t, parent_id, key)
	if existing != NIL {
		return NIL, .Duplicate
	}
	p_depth := t.nodes[parent_id].depth
	c_depth := p_depth + 1
	if kind != .Scalar && u64(c_depth) > t.max_depth {
		return NIL, .Too_Deep
	}
	id, ref = alloc_node(t, Hcl_Node{
		value        = val,
		key_lo       = key.lo,
		key_n        = key.n,
		key_spelling = key.spelling,
		parent       = parent_id,
		first        = NIL,
		last         = NIL,
		next         = NIL,
		depth        = c_depth,
		meta         = {kind = kind},
	}, true)
	if ref != .None {
		return NIL, ref
	}
	if lref := link_child(t, parent_id, id, true, bits, tag, has_tag); lref != .None {
		return NIL, lref
	}
	return id, .None
}

// Inserts an unkeyed element into array `parent_id`.
@(private)
insert_element :: proc(t: ^Hcl_Tree, parent_id: u32, val: tape.Token, kind: Node_Kind) -> (id: u32, ref: Tree_Refusal) #no_bounds_check {
	p_depth := t.nodes[parent_id].depth
	c_depth := p_depth + 1
	if kind != .Scalar && u64(c_depth) > t.max_depth {
		return NIL, .Too_Deep
	}
	id, ref = alloc_node(t, Hcl_Node{
		value  = val,
		parent = parent_id,
		first  = NIL,
		last   = NIL,
		next   = NIL,
		depth  = c_depth,
		meta   = {kind = kind},
	}, false)
	if ref != .None {
		return NIL, ref
	}
	if lref := link_child(t, parent_id, id, false); lref != .None {
		return NIL, lref
	}
	return id, .None
}

// Walks subtree rooted at `root_id` to verify that incrementing every node's depth by 1 stays within `t.max_depth`,
// then applies the +1 depth increment. Called at most once per promoted block array.
@(private = "file")
bump_subtree_depth :: proc(t: ^Hcl_Tree, root_id: u32) -> Tree_Refusal #no_bounds_check {
	cur := root_id
	for {
		nd := &t.nodes[cur]
		if nd.meta.kind != .Scalar && u64(nd.depth) + 1 > t.max_depth {
			return .Too_Deep
		}
		if nd.first != NIL {
			cur = nd.first
			continue
		}
		for cur != root_id && t.nodes[cur].next == NIL {
			cur = t.nodes[cur].parent
		}
		if cur == root_id {
			break
		}
		cur = t.nodes[cur].next
	}
	cur = root_id
	for {
		nd := &t.nodes[cur]
		nd.depth += 1
		if nd.meta.kind != .Scalar && nd.depth > t.deepest {
			t.deepest = nd.depth
		}
		if nd.first != NIL {
			cur = nd.first
			continue
		}
		for cur != root_id && t.nodes[cur].next == NIL {
			cur = t.nodes[cur].parent
		}
		if cur == root_id {
			break
		}
		cur = t.nodes[cur].next
	}
	return .None
}

// Inserts a block `type [labels...] { ... }` into `body_id` according to the canonical HCL2 JSON-spec tree:
// - 0 labels: single block -> `body[type] = block_obj`; repeated -> `body[type] = [block_obj1, block_obj2, ...]`.
// - k >= 1 labels: nested wrapper objects `body[type][L0]...[L_{k-1}] = block_obj`, merging siblings and promoting
//   repeated identical `(type, labels...)` to `.Array`.
// - Refuses collisions with attributes (`.Duplicate`) and mismatched label counts (`.Label_Arity`).
@(private)
insert_block :: proc(t: ^Hcl_Tree, body_id: u32, type_key: Key_Span, labels: []Key_Span, open_brace_lo: u64) -> (block_id: u32, ref: Tree_Refusal) #no_bounds_check {
	arity := len(labels)
	if arity > int(max(u16)) {
		return NIL, .Too_Deep
	}
	body_depth := u64(t.nodes[body_id].depth)
	leaf_depth := body_depth + 1 + u64(arity)
	if leaf_depth > t.max_depth {
		return NIL, .Too_Deep
	}

	cur_parent := body_id
	cur_key := type_key

	// Walk/create intermediate label-map wrapper objects for `type` and `labels[0 ..< arity-1]`.
	for step in 0 ..< arity {
		rem := u32(arity - step)
		existing, bits, tag, has_tag := find_child_for_insert(t, cur_parent, cur_key)
		if existing == NIL {
			wrapper_depth := t.nodes[cur_parent].depth + 1
			wid, wref := alloc_node(t, Hcl_Node{
				value        = {lo = cur_key.lo, n = rem, kind = .Object, spelling = STYLE_IMPLICIT},
				key_lo       = cur_key.lo,
				key_n        = cur_key.n,
				key_spelling = cur_key.spelling,
				parent       = cur_parent,
				first        = NIL,
				last         = NIL,
				next         = NIL,
				depth        = wrapper_depth,
				meta         = {kind = .Object, is_block = true, is_label_map = true},
			}, true)
			if wref != .None {
				return NIL, wref
			}
			if lref := link_child(t, cur_parent, wid, true, bits, tag, has_tag); lref != .None {
				return NIL, lref
			}
			cur_parent = wid
		} else {
			ex := &t.nodes[existing]
			if !ex.meta.is_block {
				return NIL, .Duplicate
			}
			if !ex.meta.is_label_map || ex.value.n != rem {
				return NIL, .Label_Arity
			}
			cur_parent = existing
		}
		cur_key = labels[step]
	}

	// Now insert or promote the leaf block under `(cur_parent, cur_key)`.
	existing, bits, tag, has_tag := find_child_for_insert(t, cur_parent, cur_key)
	if existing == NIL {
		bid, bref := alloc_node(t, Hcl_Node{
			value        = {lo = open_brace_lo, kind = .Object, spelling = STYLE_BLOCK},
			key_lo       = cur_key.lo,
			key_n        = cur_key.n,
			key_spelling = cur_key.spelling,
			parent       = cur_parent,
			first        = NIL,
			last         = NIL,
			next         = NIL,
			depth        = t.nodes[cur_parent].depth + 1,
			meta         = {kind = .Object, is_block = true},
		}, true)
		if bref != .None {
			return NIL, bref
		}
		if lref := link_child(t, cur_parent, bid, true, bits, tag, has_tag); lref != .None {
			return NIL, lref
		}
		return bid, .None
	}

	ex := &t.nodes[existing]
	if !ex.meta.is_block {
		return NIL, .Duplicate
	}
	if ex.meta.is_label_map {
		return NIL, .Label_Arity
	}

	// Already promoted to a block array -> append new block body as unkeyed array element.
	if ex.meta.is_block_array {
		new_depth := u64(ex.depth) + 1
		if new_depth > t.max_depth {
			return NIL, .Too_Deep
		}
		bid, bref := alloc_node(t, Hcl_Node{
			value  = {lo = open_brace_lo, kind = .Object, spelling = STYLE_BLOCK},
			parent = existing,
			first  = NIL,
			last   = NIL,
			next   = NIL,
			depth  = u32(new_depth),
			meta   = {kind = .Object, is_block = true},
		}, false)
		if bref != .None {
			return NIL, bref
		}
		if lref := link_child(t, existing, bid, false); lref != .None {
			return NIL, lref
		}
		return bid, .None
	}

	// First repeat of a single block: promote `existing` in-place to an `.Array` node `arr_id`
	// WITHOUT changing `existing`'s ID so all of `existing`'s children & index entries remain valid!
	if u64(ex.depth) + 1 > t.max_depth {
		return NIL, .Too_Deep
	}
	if dref := bump_subtree_depth(t, existing); dref != .None {
		return NIL, dref
	}

	arr_depth := t.nodes[cur_parent].depth + 1
	ex_key := Key_Span{t.nodes[existing].key_lo, t.nodes[existing].key_n, t.nodes[existing].key_spelling}
	ex_next := t.nodes[existing].next
	ex_lo := t.nodes[existing].value.lo

	// Walk `cur_parent.first` on this rare promotion path to locate `existing`'s predecessor.
	ex_prev := NIL
	for cur := t.nodes[cur_parent].first; cur != NIL && cur != existing; cur = t.nodes[cur].next {
		ex_prev = cur
	}

	arr_id, aref := alloc_node(t, Hcl_Node{
		value        = {lo = ex_lo, kind = .Array, spelling = STYLE_IMPLICIT},
		key_lo       = ex_key.lo,
		key_n        = ex_key.n,
		key_spelling = ex_key.spelling,
		parent       = cur_parent,
		first        = existing,
		last         = existing,
		next         = ex_next,
		depth        = arr_depth,
		count        = 1,
		meta         = {kind = .Array, is_block = true, is_block_array = true},
	}, false)
	if aref != .None {
		return NIL, aref
	}

	// Splice `arr_id` in place of `existing` in `cur_parent`'s child list and hash index.
	if ex_prev != NIL {
		t.nodes[ex_prev].next = arr_id
	} else {
		t.nodes[cur_parent].first = arr_id
	}
	if ex_next == NIL {
		t.nodes[cur_parent].last = arr_id
	}
	if t.nodes[cur_parent].meta.indexed {
		use_tag := tag if has_tag else key_tag(t, cur_parent, ex_key)
		index_replace(t, existing, arr_id, use_tag)
	}

	// Detach key from `existing` (now element 0 of `arr_id`).
	t.nodes[existing].parent = arr_id
	t.nodes[existing].next = NIL
	t.nodes[existing].key_lo = 0
	t.nodes[existing].key_n = 0
	t.nodes[existing].key_spelling = 0

	// Allocate the second block body as element 1 of `arr_id`.
	bid, bref := alloc_node(t, Hcl_Node{
		value  = {lo = open_brace_lo, kind = .Object, spelling = STYLE_BLOCK},
		parent = arr_id,
		first  = NIL,
		last   = NIL,
		next   = NIL,
		depth  = arr_depth + 1,
		meta   = {kind = .Object, is_block = true},
	}, false)
	if bref != .None {
		return NIL, bref
	}
	if lref := link_child(t, arr_id, bid, false); lref != .None {
		return NIL, lref
	}
	return bid, .None
}

// Rebuilds `t.index` keeping only entries whose node id `< limit` (cold rollback path for expression literals).
@(private)
tree_rebuild_index_before :: proc(t: ^Hcl_Tree, limit: u32) #no_bounds_check {
	if len(t.index) == 0 {
		return
	}
	for i in 0 ..< len(t.index) {
		t.index[i] = 0
	}
	t.indexed = 0
	mask := len(t.index) - 1
	for id := u32(0); id < limit; id += 1 {
		nd := &t.nodes[id]
		if !nd.meta.indexed {
			continue
		}
		cid := nd.first
		for cid != NIL {
			if cid < limit {
				c := &t.nodes[cid]
				tag := key_tag(t, id, {c.key_lo, c.key_n, c.key_spelling})
				i := int(tag) & mask
				for t.index[i] != 0 {
					i = (i + 1) & mask
				}
				t.index[i] = (u64(tag) << 32) | u64(cid + 1)
				t.indexed += 1
			}
			cid = t.nodes[cid].next
		}
	}
}

@(private)
ensure_notes :: proc(t: ^Hcl_Tree, id: u32) -> (u32, bool) #no_bounds_check {
	if idx := t.nodes[id].notes; idx != 0 {
		return idx - 1, true
	}
	if n, err := append(&t.notes, Notes{}); err != nil || n == 0 {
		return 0, false
	}
	idx := u32(len(t.notes) - 1)
	t.nodes[id].notes = idx + 1
	return idx, true
}

@(private)
attach_heads :: proc(t: ^Hcl_Tree, id: u32, start, count: u32) -> bool #no_bounds_check {
	if count == 0 {
		return true
	}
	ni, ok := ensure_notes(t, id)
	if !ok {
		return false
	}
	if t.notes[ni].heads == 0 {
		t.notes[ni].head = start
		t.notes[ni].heads = count
	}
	return true
}

@(private)
attach_foots :: proc(t: ^Hcl_Tree, id: u32, start, count: u32) -> bool #no_bounds_check {
	if count == 0 {
		return true
	}
	ni, ok := ensure_notes(t, id)
	if !ok {
		return false
	}
	if t.notes[ni].foots == 0 {
		t.notes[ni].foot = start
		t.notes[ni].foots = count
	}
	return true
}

@(private)
attach_inline :: proc(t: ^Hcl_Tree, id: u32, c: Comment) -> bool #no_bounds_check {
	if c.n == 0 {
		return true
	}
	ni, ok := ensure_notes(t, id)
	if !ok {
		return false
	}
	t.notes[ni].inline = c
	return true
}

@(private)
notes_of :: #force_inline proc "contextless" (t: ^Hcl_Tree, id: u32) -> Notes #no_bounds_check {
	if idx := t.nodes[id].notes; idx != 0 {
		return t.notes[idx - 1]
	}
	return {}
}
