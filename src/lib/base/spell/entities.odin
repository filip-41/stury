package spell

// Trie of the 2,231 WHATWG HTML5 named character references (9,854 nodes, root at 0),
// generated from WHATWG `entities.json` by `tools/generators/html_entities.py`.
// `ENTITY_NODES[i]` packs `ch | count << 7 | first << 13` (children sorted by ASCII `ch`);
// `ENTITY_TERMINALS[i]` is 0 or `1 + value_index` into `ENTITY_OFFSETS` / `ENTITY_TEXT`.

@(private = "file", rodata)
ENTITY_NODES := #load("entities/nodes.bin", []u32le)
@(private = "file", rodata)
ENTITY_ROOT := #load("entities/root.bin")
@(private = "file", rodata)
ENTITY_TERMINALS := #load("entities/terminals.bin", []u16le)
@(private = "file", rodata)
ENTITY_OFFSETS := #load("entities/offsets.bin", []u16le)
@(private = "file", rodata)
ENTITY_TEXT := #load("entities/text.bin")

// Steps from a non-root node word `w` on `c`. Stored keys are 7-bit ASCII, so `c >= 0x80` misses without a guard.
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

// Longest HTML5 named character reference starting at `p` (past `&`), trailing `;` included if present.
// Returns `(nil, p)` on no match. Caller guarantees `p <= end`.
@(require_results)
entity_prefix :: proc "contextless" (p, end: [^]u8) -> (text: []u8, best_q: [^]u8) #no_bounds_check {
	if p >= end || p[0] >= 0x80 { return nil, p }
	node := u32(ENTITY_ROOT[p[0]])
	if node == 0 { return nil, p }
	w := u32(ENTITY_NODES[node])
	best: u32
	q := p[1:]
	for q < end {
		if node, w = entity_step(w, q[0]); node == 0 { break }
		q = q[1:]
		if v := u32(ENTITY_TERMINALS[node]); v != 0 { best, best_q = v, q }
	}
	if best == 0 { return nil, p }
	return ENTITY_TEXT[ENTITY_OFFSETS[best - 1]:ENTITY_OFFSETS[best]], best_q
}

// UTF-8 text of HTML5 reference `name;` (`name` without its trailing semicolon).
@(require_results)
entity_named :: proc "contextless" (name: []u8) -> (text: []u8, ok: bool) #no_bounds_check {
	if len(name) == 0 || name[0] >= 0x80 { return nil, false }
	node := u32(ENTITY_ROOT[name[0]])
	if node == 0 { return nil, false }
	w := u32(ENTITY_NODES[node])
	for c in name[1:] {
		if node, w = entity_step(w, c); node == 0 { return nil, false }
	}
	if node, _ = entity_step(w, ';'); node == 0 { return nil, false }
	v := u32(ENTITY_TERMINALS[node])
	if v == 0 { return nil, false }
	return ENTITY_TEXT[ENTITY_OFFSETS[v - 1]:ENTITY_OFFSETS[v]], true
}
