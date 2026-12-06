package spell

// Trie of the 2,231 WHATWG HTML5 named character references (9,854 nodes, root at 0).
// The `entities/*.bin` tables are generated from WHATWG `entities.json` by `tools/generators/html_entities.py`.
// `ENTITY_ROOT[c]` is the root's child for character `c`, 0 for none. `ENTITY_NODES[i]` packs `ch | count << 7 | first << 13`, `ENTITY_TERMINALS[i]` is 0 or `1 + value_index`,
// and value `v`'s UTF-8 bytes are `ENTITY_TEXT[ENTITY_OFFSETS[v]:ENTITY_OFFSETS[v + 1]]`.

@(private = "file", rodata)
ENTITY_NODES := #load("entities/nodes.bin", []u32le)
@(private = "file", rodata)
ENTITY_ROOT := #load("entities/root.bin", []u8)
@(private = "file", rodata)
ENTITY_TERMINALS := #load("entities/terminals.bin", []u16le)
@(private = "file", rodata)
ENTITY_OFFSETS := #load("entities/offsets.bin", []u16le)
@(private = "file", rodata)
ENTITY_TEXT := #load("entities/text.bin")

// Advances from a non-root trie node whose packed word is `w` on ASCII byte `c` (`c < 0x80`).
// Returns `(child_node, child_word)` or `(0, 0)` when no child matches. Children are sorted by character.
@(private = "file", require_results)
entity_step :: #force_inline proc "contextless" (w: u32, c: u8) -> (node, nw: u32) #no_bounds_check {
	count := (w >> 7) & 63
	if count == 0 { return 0, 0 }
	lo := w >> 13
	if count == 1 {
		cw := u32(ENTITY_NODES[lo])
		if u8(cw & 127) == c { return lo, cw }
		return 0, 0
	}
	hi := lo + count
	for lo < hi {
		mid := (lo + hi) >> 1
		cw := u32(ENTITY_NODES[mid])
		ch := u8(cw & 127)
		if ch == c { return mid, cw }
		if ch < c { lo = mid + 1 } else { hi = mid }
	}
	return 0, 0
}

// The UTF-8 text of the reference whose name ends at trie node `node`, its `;` included when it has one, and false
// for a node no name ends at.
// Caller guarantees `node` is 0 or a non-zero node index returned by `entity_step` (`node < len(ENTITY_TERMINALS)`).
@(private = "file", require_results)
entity_value :: #force_inline proc "contextless" (node: u32) -> (text: []u8, ok: bool) #no_bounds_check {
	v := u32(ENTITY_TERMINALS[node])
	if v == 0 { return nil, false }
	return ENTITY_TEXT[ENTITY_OFFSETS[v - 1]:ENTITY_OFFSETS[v]], true
}

// The UTF-8 text and end of the longest HTML5 named character reference starting at `p` (past `&`), trailing `;`
// included when present, or `(nil, p)` when none matches. Caller guarantees `p <= end` with `[p, end)` readable.
@(require_results)
entity_prefix :: proc "contextless" (p, end: [^]u8) -> (text: []u8, best_q: [^]u8) #no_bounds_check {
	if p >= end || p[0] >= 0x80 { return nil, p }
	node := u32(ENTITY_ROOT[p[0]])
	if node == 0 { return nil, p }
	w := u32(ENTITY_NODES[node])
	best: u32
	q := p[1:]
	best_q = p
	if ENTITY_TERMINALS[node] != 0 { best, best_q = node, q }
	for q < end {
		c := q[0]
		if c >= 0x80 { break }
		if node, w = entity_step(w, c); node == 0 { break }
		q = q[1:]
		if ENTITY_TERMINALS[node] != 0 { best, best_q = node, q }
	}
	if best == 0 { return nil, p }
	text, _ = entity_value(best)
	return text, best_q
}

// The UTF-8 text of the reference `name;`, the name written with its semicolon left off, and false for a name the
// standard does not list.
@(require_results)
entity_named :: proc "contextless" (name: []u8) -> (text: []u8, ok: bool) #no_bounds_check {
	if len(name) == 0 || name[0] >= 0x80 { return nil, false }
	node := u32(ENTITY_ROOT[name[0]])
	if node == 0 { return nil, false }
	w := u32(ENTITY_NODES[node])
	for c in name[1:] {
		if c >= 0x80 { return nil, false }
		if node, w = entity_step(w, c); node == 0 { return nil, false }
	}
	if node, _ = entity_step(w, ';'); node == 0 { return nil, false }
	return entity_value(node)
}
