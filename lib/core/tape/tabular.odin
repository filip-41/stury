package tape

import "base:intrinsics"

// Readers for `Tabular_Ext` (CSV/TSV) tables and their header-named rows.

// Returns the table containing row node `at`, or false if `at` is not inside any table.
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
@(private = "file")
table_kept :: #force_inline proc "contextless" (doc: ^Document) -> Duplicates {
	d := doc.ext.format.(Tabular_Ext).dups
	return d if d == .First || d == .Last else .All
}

// Effective duplicate-key policy for a row lookup, using an already-extracted `Tabular_Ext`.
@(private)
row_policy_ext :: #force_inline proc "contextless" (doc: ^Document, ext: ^Tabular_Ext, dups: Duplicates) -> Duplicates {
	d := ext.dups
	if d == .First || d == .Last {
		return d
	}
	return read_dups(doc.format, dups)
}

// Effective duplicate-key policy for a row lookup. Tables built under `.First` or `.Last` lock in that policy;
// tables that kept every column defer to the caller's `dups`.
@(private)
row_policy :: #force_inline proc "contextless" (doc: ^Document, dups: Duplicates) -> Duplicates {
	if kept := table_kept(doc); kept != .All {
		return kept
	}
	return read_dups(doc.format, dups)
}

// Reports whether column `j` of a `cells`-wide row was dropped by the table's build-time duplicate-header policy.
column_dropped :: proc "contextless" (doc: ^Document, keys: []Node, j, cells: int) -> bool {
	kept := table_kept(doc)
	return kept != .All && cell_dropped(doc, keys, j, cells, kept)
}

// Reports whether column `j` is shadowed by another occurrence of the same header key under `kept`
// (an earlier column under `.First`, or a later column under `.Last`).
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
@(private = "file")
table_keys_at :: #force_inline proc "contextless" (doc: ^Document, keys_lo, keys_n: u32) -> []Node #no_type_assert #no_bounds_check {
	return doc.ext.format.(Tabular_Ext).keys[keys_lo:][:keys_n]
}

// Returns the header key tokens of the table rooted at `at` (empty if headerless), and whether `at` is a table.
table_keys :: proc "contextless" (doc: ^Document, at: Node_Index) -> (keys: []Node, table: bool) {
	t := table_of(doc, at) or_return
	return table_keys_at(doc, t.keys_lo, t.keys_n), true
}

// Number of cells in row `at` covered by the table's `keys` header columns.
@(private = "file")
row_cells :: #force_inline proc "contextless" (doc: ^Document, keys: u32, at: Node_Index) -> int #no_bounds_check {
	return min(int(doc.nodes[at].n) - 1, int(keys))
}

// Fast leaf lookup of a header-named cell in row `at` of table `t`, given the already-extracted `Tabular_Ext`.
// Skips `row_policy` when `t.unique_keys` is set, defers `row_cells` until a match to keep register pressure low and
// avoid loading `doc.nodes[at]` on misses, and tail-calls `row_member_slow` on rare cases.
@(private)
row_member_ext :: #force_inline proc "contextless" (doc: ^Document, ext: ^Tabular_Ext, t: ^Table, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	if intrinsics.expect(t.slots_len != 0 && .Held not_in doc.flags && len(name) <= 16, true) {
		if intrinsics.expect(bool(t.unique_keys), true) || row_policy_ext(doc, ext, dups) != .Last {
			h := text_hash(transmute([]u8)name)
			slots := raw_data(ext.slots)[t.slots_lo:]
			keys := raw_data(ext.keys)[t.keys_lo:]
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
				when ODIN_ENDIAN == .Little {
					#assert(u8(Kind.Plain) - u8(Kind.String) == 1)
					hdr := (^u64)(uintptr(kp) + 8)^
					if intrinsics.expect(((u32(hdr >> 32) - u32(Kind.String)) & 0x0001_00FE) != 0, false) {
						return row_member_slow(doc, ext, t, at, name, dups)
					}
					if int(u32(hdr)) == name_len && raw_key_eq_short(src[kp.lo:], name_p, name_len) {
						if int(col) < row_cells(doc, t.keys_n, at) {
							return at + 1 + col, .Found
						}
						return NO_NODE, .Missing
					}
				} else {
					k := kp^
					if intrinsics.expect(u8(k.kind) - u8(Kind.String) <= 1 && k.spelling & SPELLING_DECODE == 0, true) {
						if int(k.n) == name_len && raw_key_eq_short(src[k.lo:], name_p, name_len) {
							if int(col) < row_cells(doc, t.keys_n, at) {
								return at + 1 + col, .Found
							}
							return NO_NODE, .Missing
						}
					} else {
						return row_member_slow(doc, ext, t, at, name, dups)
					}
				}
			}
		}
	}
	return row_member_slow(doc, ext, t, at, name, dups)
}

@(private = "file", cold)
row_member_slow :: #force_no_inline proc "contextless" (doc: ^Document, ext: ^Tabular_Ext, t: ^Table, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	return row_member(doc, t^, at, name, row_policy_ext(doc, ext, dups))
}

// Looks up header `name` in row `at` of table `t` under `dups`, using the table's hash slots when they are sufficient.
@(private)
row_member :: proc "contextless" (doc: ^Document, t: Table, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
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

// Counts the distinct keys visible in row `at` of table `t`.
@(private)
row_length :: proc "contextless" (doc: ^Document, t: Table, at: Node_Index) -> int #no_bounds_check {
	cells := row_cells(doc, t.keys_n, at)
	if t.unique_keys {
		return cells
	}
	c := Children{container = at, next = at + 1, keys_lo = t.keys_lo, keys_n = t.keys_n}
	for {
		if _, p := next_cell(doc, &c, row_policy(doc, .Default)); p != .Found {
			return int(c.place)
		}
	}
}

// Advances a `Children` cursor over a tabular row, yielding each cell as written under `.Group`, `named`, or unique
// headers, and deduplicating repeated headers under `dups` otherwise. Keys live in the table header (`cell_key`).
@(private)
next_cell :: proc "contextless" (doc: ^Document, c: ^Children, dups: Duplicates) -> (value: Node_Index, p: Presence) #no_bounds_check {
	keys := table_keys_at(doc, c.keys_lo, c.keys_n)
	cells := Node_Index(row_cells(doc, c.keys_n, c.container))
	kept := table_kept(doc)
	next: for c.next < c.container + 1 + cells {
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
			for o in 0 ..< j {
				if doc_same_keys(doc, keys[o], k) {
					continue next
				}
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

// Returns the header key token for the cell most recently yielded by `next_child` on a tabular row cursor (`c.keys_n != 0`).
@(require_results)
cell_key :: proc "contextless" (r: Reader, c: Children) -> Token #no_bounds_check {
	return table_keys_at(r.doc, c.keys_lo, c.keys_n)[c.next - c.container - 2]
}
