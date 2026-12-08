package tape

import "base:intrinsics"
import "base:runtime"

// Readers for `Tabular_Ext` (CSV/TSV) tables and their header-named rows.

// Returns the table whose subtree `[t.node, t.node + n)` contains `at`, or false if `at` is outside every table.
@(private)
row_of :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> (Table, bool) {
	if doc.ext == nil {
		return {}, false
	}
	ext, tabular := &doc.ext.format.(Tabular_Ext)
	if !tabular {
		return {}, false
	}
	return table_around(ext, doc, at)
}

// Returns the duplicate-header policy baked into the table at build time (`.First`, `.Last`, or `.All`).
// Invariant: `doc.ext != nil` and `doc.ext.format` holds `Tabular_Ext`.
@(private = "file")
table_kept :: #force_inline proc "contextless" (doc: ^Document) -> Duplicates #no_type_assert {
	d := doc.ext.format.(Tabular_Ext).dups
	return d if d == .First || d == .Last else .All
}

// Effective duplicate-key policy for a row lookup, using an already-extracted `Tabular_Ext`.
@(private = "file")
row_policy_ext :: #force_inline proc "contextless" (doc: ^Document, ext: ^Tabular_Ext, dups: Duplicates) -> Duplicates {
	d := ext.dups
	if d == .First || d == .Last {
		return d
	}
	return read_dups(doc.format, dups)
}

// Effective duplicate-key policy for a row lookup. Tables built under `.First` or `.Last` lock in that policy;
// tables that kept every column defer to the caller's `dups`.
// Invariant: `doc.ext != nil` and `doc.ext.format` holds `Tabular_Ext`.
@(private)
row_policy :: #force_inline proc "contextless" (doc: ^Document, dups: Duplicates) -> Duplicates #no_type_assert {
	return row_policy_ext(doc, &doc.ext.format.(Tabular_Ext), dups)
}

// Reports whether column `j` of a `cells`-wide row was dropped by the table's build-time duplicate-header policy.
@(require_results)
column_dropped :: #force_inline proc "contextless" (doc: ^Document, keys: []Node, j, cells: int) -> bool {
	if doc.ext == nil {
		return false
	}
	ext, tabular := &doc.ext.format.(Tabular_Ext)
	if intrinsics.expect(!tabular || (ext.dups != .First && ext.dups != .Last), true) {
		return false
	}
	return column_dropped_slow(doc, ext, keys, j, cells)
}

@(private = "file")
column_dropped_slow :: #force_no_inline proc "contextless" (doc: ^Document, ext: ^Tabular_Ext, keys: []Node, j, cells: int) -> bool {
	if intrinsics.expect(len(ext.tables) == 1 && bool(ext.tables[0].unique_keys), true) {
		return false
	}
	if j < 0 || j >= len(keys) || j >= cells {
		return false
	}
	return cell_dropped(doc, keys, j, min(cells, len(keys)), ext.dups)
}

// Reports whether column `j` is shadowed by another occurrence of the same header key under `kept`
// (an earlier column under `.First`, or a later column under `.Last`).
// Invariant: `0 <= j < len(keys)` and `0 <= cells <= len(keys)`.
@(private = "file")
cell_dropped :: proc "contextless" (doc: ^Document, keys: []Node, j, cells: int, kept: Duplicates) -> bool #no_bounds_check {
	k := keys[j]
	lo, hi := 0, j
	if kept == .Last {
		lo, hi = j + 1, cells
	}
	for o in lo ..< hi {
		if doc_same_keys(doc, keys[o], k) {
			return true
		}
	}
	return false
}

// Returns the table whose root array node is `at`, or false if `at` is not a table root.
@(private)
table_of :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> (Table, bool) {
	t, inside := row_of(doc, at)
	return t, inside && t.node == at
}

// Finds the table whose subtree contains `at` (tables are sorted by node and never nest).
// Invariant: every `t` in `ext.tables` has `t.node < Node_Index(len(doc.nodes))`.
@(private = "file")
table_around :: proc "contextless" (ext: ^Tabular_Ext, doc: ^Document, at: Node_Index) -> (Table, bool) #no_bounds_check {
	lo, hi := 0, len(ext.tables)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if ext.tables[mid].node <= at {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo == 0 {
		return {}, false
	}
	t := ext.tables[lo - 1]
	return t, at < t.node + Node_Index(doc.nodes[t.node].n)
}

// Slices a table's header key tokens out of `Tabular_Ext.keys`.
// Invariant: `doc.ext != nil`, `doc.ext.format` holds `Tabular_Ext`, and `keys_lo + keys_n <= len(keys)`.
@(private = "file")
table_keys_at :: #force_inline proc "contextless" (doc: ^Document, keys_lo, keys_n: u32) -> []Node #no_type_assert #no_bounds_check {
	return doc.ext.format.(Tabular_Ext).keys[keys_lo:][:keys_n]
}

// Returns the header key tokens of the table rooted at `at` (empty if headerless), and whether `at` is a table.
@(require_results)
table_keys :: proc "contextless" (doc: ^Document, at: Node_Index) -> (keys: []Node, table: bool) {
	t := table_of(doc, at) or_return
	return table_keys_at(doc, t.keys_lo, t.keys_n), true
}

// Returns the header key tokens of the table whose row is `at`, or false if `at` is not a table row.
// Invariant: when `row_of` returns `inside`, `t.node <= at < t.node + doc.nodes[t.node].n <= len(doc.nodes)`.
@(require_results)
row_table_keys :: proc "contextless" (doc: ^Document, at: Node_Index) -> (keys: []Node, ok: bool) #no_bounds_check {
	t, inside := row_of(doc, at)
	if !inside || at == t.node || doc.nodes[at].kind < .Array {
		return nil, false
	}
	return table_keys_at(doc, t.keys_lo, t.keys_n), true
}

// Reports whether `doc` is a tabular document built under `.Last` when `kept < total`.
@(require_results)
tabular_dups_last :: #force_inline proc "contextless" (doc: ^Document, kept, total: int) -> bool {
	if doc.ext == nil || kept >= total {
		return false
	}
	ext, ok := &doc.ext.format.(Tabular_Ext)
	return ok && ext.dups == .Last
}

// Number of cells in row `at` covered by the table's `keys` header columns.
// Invariant: `at` is a valid row node index in `doc.nodes`.
@(private = "file")
row_cells :: #force_inline proc "contextless" (doc: ^Document, keys: u32, at: Node_Index) -> int #no_bounds_check {
	return min(int(doc.nodes[at].n) - 1, int(keys))
}

// Fast leaf lookup of a header-named cell in row `at` of table `t`, given the already-extracted `Tabular_Ext`.
// Skips `row_policy` when `t.unique_keys` is set, defers `row_cells` until a match to keep register pressure low and
// avoid loading `doc.nodes[at]` on misses, and tail-calls `row_member_linear` (unslotted) or `row_member_slow`.
// Invariant: `t.slots_len` is 0 or a power of two with an empty slot, and slot entries `1..=t.keys_n` index `ext.keys[t.keys_lo:]`.
@(private)
row_member_ext :: #force_inline proc "contextless" (doc: ^Document, ext: ^Tabular_Ext, t: ^Table, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	if intrinsics.expect(.Held not_in doc.flags && len(name) <= 16, true) {
		if intrinsics.expect(bool(t.unique_keys), true) || row_policy_ext(doc, ext, dups) != .Last {
			if intrinsics.expect(t.slots_len == 0, false) {
				return row_member_linear(doc, t, at, name, dups)
			}
			h := text_hash_short(raw_data(name), len(name))
			slots := raw_data(ext.slots)[uint(t.slots_lo):]
			keys := raw_data(ext.keys)[uint(t.keys_lo):]
			src := raw_data(doc.src)
			name_len := len(name)
			name_p := raw_data(name)
			mask := t.slots_len - 1
			for i := h & mask; ; i = (i + 1) & mask {
				slot := slots[i]
				if slot == 0 {
					return NO_NODE, .Missing
				}
				col := Node_Index(slot) - 1
				kp := &keys[col]
				key_n, plain := plain_key_len(kp)
				if intrinsics.expect(!plain, false) {
					return row_member_slow(doc, t, at, name, dups)
				}
				if int(key_n) == name_len && raw_key_eq_short(src[kp.lo:], name_p, name_len) {
					if int(col) < row_cells(doc, t.keys_n, at) {
						return at + 1 + col, .Found
					}
					return NO_NODE, .Missing
				}
			}
		}
	}
	return row_member_slow(doc, t, at, name, dups)
}

// Fast leaf linear scan for small unslotted tables (`t.slots_len == 0`) with unescaped short keys.
// Kept out of line with 6 register args so it tail-calls cleanly without adding register pressure to the slotted loop.
// Invariant: `doc.ext.format` holds `Tabular_Ext`, `t.keys_lo + t.keys_n <= len(ext.keys)`, and unescaped spans lie in `doc.src`.
@(private = "file")
row_member_linear :: #force_no_inline proc "contextless" (doc: ^Document, t: ^Table, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_type_assert #no_bounds_check {
	keys := raw_data(doc.ext.format.(Tabular_Ext).keys)[uint(t.keys_lo):]
	src := raw_data(doc.src)
	name_len := len(name)
	name_p := raw_data(name)
	n := int(t.keys_n)
	for col in 0 ..< n {
		kp := &keys[col]
		key_n, plain := plain_key_len(kp)
		if intrinsics.expect(!plain, false) {
			return row_member_slow(doc, t, at, name, dups)
		}
		if int(key_n) == name_len && raw_key_eq_short(src[kp.lo:], name_p, name_len) {
			if col < row_cells(doc, t.keys_n, at) {
				return at + 1 + Node_Index(col), .Found
			}
			return NO_NODE, .Missing
		}
	}
	return NO_NODE, .Missing
}

// Invariant: `doc.ext.format` holds `Tabular_Ext` and `at` is a valid row node index in `doc.nodes`.
@(private = "file", cold)
row_member_slow :: #force_no_inline proc "contextless" (doc: ^Document, t: ^Table, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	return row_member(doc, t^, at, name, row_policy(doc, dups))
}

// Looks up header `name` in row `at` of table `t` under `dups`, using the table's hash slots when they are sufficient.
// Invariant: `doc.ext.format` holds `Tabular_Ext`, `t.slots_len` is 0 or a power of two with an empty slot, and `cells <= t.keys_n`.
@(private)
row_member :: proc "contextless" (doc: ^Document, t: Table, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_type_assert #no_bounds_check {
	cells := row_cells(doc, t.keys_n, at)
	keys := table_keys_at(doc, t.keys_lo, t.keys_n)
	// Hash slots map each key to its first column, which is authoritative whenever keys are unique or policy != .Last.
	if t.slots_len != 0 && (t.unique_keys || dups != .Last) {
		slots := doc.ext.format.(Tabular_Ext).slots[t.slots_lo:][:t.slots_len]
		mask := t.slots_len - 1
		for i := text_hash(transmute([]u8)name) & mask; slots[i] != 0; i = (i + 1) & mask {
			col := Node_Index(slots[i]) - 1
			if doc_names(doc, keys[col], name) {
				if int(col) < cells {
					return at + 1 + col, .Found
				}
				break
			}
		}
		return NO_NODE, .Missing
	}
	found := NO_NODE
	for j in 0 ..< cells {
		if doc_names(doc, keys[j], name) {
			found = at + 1 + Node_Index(j)
			if dups != .Last || t.unique_keys {
				break
			}
		}
	}
	return found, .Found if found != NO_NODE else .Missing
}

// Counts the distinct keys visible in row `at` of table `t`. Invariant: `at` is a valid row of `t` in `doc.nodes`.
@(private)
row_length :: proc "contextless" (doc: ^Document, t: Table, at: Node_Index) -> int #no_bounds_check {
	cells := row_cells(doc, t.keys_n, at)
	if t.unique_keys {
		return cells
	}
	c := Children{container = at, next = at + 1, keys_lo = t.keys_lo, keys_n = t.keys_n}
	policy := row_policy(doc, .Default)
	for {
		if _, p := next_cell(doc, &c, policy); p != .Found {
			return int(c.place)
		}
	}
}

// Advances a `Children` cursor over a tabular row, yielding each cell directly when headers are unique and unnamed,
// and delegating duplicate-header or `named` filtering to `next_cell_slow`. Keys live in the table header (`cell_key`).
// Invariant: `c.container` is a valid tabular row node in `doc.nodes` with `c.keys_n` matching its table.
@(private)
next_cell :: #force_inline proc "contextless" (doc: ^Document, c: ^Children, dups: Duplicates) -> (value: Node_Index, p: Presence) #no_bounds_check {
	if intrinsics.expect(c.once && !c.named, true) {
		cells := Node_Index(row_cells(doc, c.keys_n, c.container))
		if c.next >= c.container + 1 + cells {
			return NO_NODE, .Missing
		}
		value = c.next
		c.next += 1
		c.place += 1
		return value, .Found
	}
	return next_cell_slow(doc, c, dups)
}

// Invariant: `c.container` is a valid tabular row node and `0 <= j < cells <= len(keys)` for every loop iteration.
@(private = "file")
next_cell_slow :: #force_no_inline proc "contextless" (doc: ^Document, c: ^Children, dups: Duplicates) -> (value: Node_Index, p: Presence) #no_bounds_check {
	if c.named && c.once {
		if c.place != 0 {
			return NO_NODE, .Missing
		}
		value = c.next
		c.next += 1
		c.place = 1
		return value, .Found
	}
	keys := table_keys_at(doc, c.keys_lo, c.keys_n)
	cells := Node_Index(row_cells(doc, c.keys_n, c.container))
	kept := table_kept(doc)
	for c.next < c.container + 1 + cells {
		j := c.next - c.container - 1
		value = c.next
		k := keys[j]
		c.next += 1
		if c.named {
			if !doc_names(doc, k, c.name) || !c.once && kept != .All && cell_dropped(doc, keys, int(j), int(cells), kept) {
				continue
			}
		} else if !c.once && kept == .Last {
			if cell_dropped(doc, keys, int(j), int(cells), kept) {
				continue
			}
		} else if !c.once && dups != .Group {
			if cell_dropped(doc, keys, int(j), int(cells), .First) {
				continue
			}
			if dups != .First {
				for o in j + 1 ..< cells {
					if doc_same_keys(doc, keys[o], k) {
						value = c.container + 1 + o
					}
				}
			}
		}
		c.place += 1
		return value, .Found
	}
	return NO_NODE, .Missing
}

// Returns the header key token for the cell most recently yielded by `next_child` on a tabular row cursor.
// Invariant: `c.keys_n != 0` and `c.next >= c.container + 2` (called only after a `.Found` yield).
@(require_results)
cell_key :: proc "contextless" (r: Reader, c: Children) -> Token #no_bounds_check {
	return table_keys_at(r.doc, c.keys_lo, c.keys_n)[c.next - c.container - 2]
}

@(private = "file")
Tabular_Text_Run :: struct {
	src:     []u8,
	pos:     u64,
	end:     u64,
	lax:     bool,
	scratch: [4]u8,
}

@(private = "file")
tabular_text_run :: proc "contextless" (src: []u8, t: Token) -> Tabular_Text_Run {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {}
	}
	return Tabular_Text_Run{
		src = src,
		pos = t.lo,
		end = t.lo + u64(t.n),
		lax = t.spelling & SPELLING_LAX != 0,
	}
}

@(private = "file")
tabular_text_next :: proc "contextless" (r: ^Tabular_Text_Run) -> ([]u8, bool) #no_bounds_check {
	if r.pos >= r.end {
		return nil, false
	}
	if r.lax {
		return lax_utf8_piece(r.src, &r.pos, r.end, r.scratch[:]), true
	}
	piece := r.src[r.pos:r.end]
	r.pos = r.end
	return piece, true
}

@(private = "file")
tabular_key_hash :: proc "contextless" (backing: []u8, k: Node) -> u32 {
	if k.spelling & SPELLING_LAX == 0 {
		return text_hash(backing[k.lo:][:k.n])
	}
	return stream_key_hash(backing, k, tabular_text_run, tabular_text_next)
}

@(private = "file")
tabular_key_same :: proc "contextless" (backing: []u8, a, b: Node) -> bool {
	if (a.spelling | b.spelling) & SPELLING_LAX == 0 {
		return string(backing[a.lo:][:a.n]) == string(backing[b.lo:][:b.n])
	}
	return stream_same_text(backing, a, backing, b, tabular_text_run, tabular_text_next)
}

// Builds a single-table `Tabular_Ext` (with an optional linear-probing hash table for >= 8 columns)
// from pre-built header `keys` whose byte spans lie in `backing`.
@(require_results)
make_tabular_ext :: proc(
	backing: []u8,
	keys: []Node,
	dups: Duplicates,
	nrows: int,
	allocator: runtime.Allocator,
) -> (ext: ^Doc_Ext, err: runtime.Allocator_Error) {
	ncols := len(keys)
	if u64(ncols) > u64(max(u32)) {
		return nil, .Out_Of_Memory
	}
	slots_len := 0
	if ncols >= 8 {
		slots_len = table_size(ncols)
		if slots_len == 0 || u64(slots_len) > u64(max(u32)) {
			return nil, .Out_Of_Memory
		}
	}
	slots: []u32
	if slots_len > 0 {
		slots = alloc_slice(u32, slots_len, allocator) or_return
	}
	defer delete(slots, allocator)

	unique := true
	if slots_len > 0 {
		mask := u32(slots_len - 1)
		next_k: for k, ci in keys {
			h := tabular_key_hash(backing, k) & mask
			for ; slots[h] != 0; h = (h + 1) & mask {
				other := keys[slots[h] - 1]
				if tabular_key_same(backing, k, other) {
					unique = false
					continue next_k
				}
			}
			slots[h] = u32(ci + 1)
		}
	} else {
		outer: for i in 0 ..< ncols {
			for j in 0 ..< i {
				if tabular_key_same(backing, keys[i], keys[j]) {
					unique = false
					break outer
				}
			}
		}
	}

	tbl := [1]Table{{
		node        = ROOT,
		keys_lo     = 0,
		keys_n      = u32(ncols),
		first_row   = 1,
		width       = u32(ncols) if nrows > 0 else 0,
		slots_lo    = 0,
		slots_len   = u32(slots_len),
		unique_keys = b32(ncols > 0 && unique),
	}}
	return ext_make({
		format = Tabular_Ext{
			tables = tbl[:],
			keys   = keys,
			slots  = slots,
			dups   = dups,
		},
	}, allocator)
}
