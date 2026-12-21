package tape

import "base:intrinsics"
import "base:runtime"

// Readers and builder (`make_tabular_ext`) for `Tabular_Ext` tables (DSV, Arrow, Parquet, Sheet) and their header-named rows.

// Tables and key-lookup slots for header-named tabular formats (CSV, TSV).
// Rows store scalar cells without per-row key nodes; header keys live here and `navigate`/`tabular` expose each row
// as an object without calling back into the format.
Tabular_Ext :: struct {
	tables:  []Table, // sorted by node
	keys:    []Node, // concatenated header keys across all tables, indexed by `Table.keys_lo`
	slots:   []u32,
	// Build-time duplicate-header policy governing which columns of a repeated header name remain visible.
	dups:    Duplicates,
	// Effective DSV options used to parse the document (with `delimiter` resolved to the concrete byte).
	options: Dsv_Options,
	seed:    u64,
}

// A tabular array whose child objects are rows of scalar cells named positionally by `Tabular_Ext.keys`.
// Cell `j` corresponds to header key `j`; shorter rows omit trailing keys. Headerless tables (`keys_n == 0`) read
// as arrays of arrays. Tables are sorted by `node` and never nest.
Table :: struct {
	node:        Node_Index,
	keys_lo:     u32, // header slice is `Tabular_Ext.keys[keys_lo:][:keys_n]`
	keys_n:      u32,
	first_row:   Node_Index, // row `k` sits at `first_row + k * (width + 1)` when `width != 0`
	width:       u32, // fixed column count, or 0 for ragged rows
	// Open-addressing hash table in `Tabular_Ext.slots[slots_lo:][:slots_len]` (power-of-two length or 0):
	// stores 1-based column indices (0 = empty) hashed by `Format.key_hash`.
	slots_lo:    u32,
	slots_len:   u32,
	unique_keys: b32, // true when all header keys decode distinctly, allowing O(1) first-match lookups
}

#assert(size_of(Table) == 32)

// Allocates saturated `Child_Count` side-table entries for a flat `nrows × ncols` tabular document
// (root array at `ROOT`, row objects at `1 + r * (1 + ncols)`). Returns `(nil, nil)` when neither saturates.
@(require_results)
alloc_flat_counts :: proc(nrows, ncols: int, allocator: runtime.Allocator) -> (counts: []Child_Count, err: runtime.Allocator_Error) {
	if nrows < 0 || ncols < 0 || u64(nrows) > u64(max(u32)) || u64(ncols) > u64(max(u32)) {
		return nil, .Out_Of_Memory
	}
	need := 1 if nrows >= int(MAX_CHILDREN) else 0
	if ncols >= int(MAX_CHILDREN) && nrows > 0 {
		if nrows > max(int) - need || u64(nrows) > (u64(max(u32)) - 1) / (1 + u64(ncols)) {
			return nil, .Out_Of_Memory
		}
		need += nrows
	}
	if need == 0 {
		return nil, nil
	}
	if need > max(int) / size_of(Child_Count) {
		return nil, .Out_Of_Memory
	}
	craw := alloc_exact(need * size_of(Child_Count), align_of(Child_Count), allocator) or_return
	counts = ([^]Child_Count)(raw_data(craw))[:need]
	ci := 0
	if nrows >= int(MAX_CHILDREN) {
		counts[ci] = {node = ROOT, count = u32(nrows)}
		ci += 1
	}
	if ncols >= int(MAX_CHILDREN) && nrows > 0 {
		stride := u32(1 + ncols)
		idx := u32(1)
		for _ in 0 ..< nrows {
			counts[ci] = {node = Node_Index(idx), count = u32(ncols)}
			idx += stride
			ci += 1
		}
	}
	return counts, nil
}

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
table_of :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> (Table, bool) {
	t, inside := row_of(doc, at)
	return t, inside && t.node == at
}

// Returns the unique-key `Tabular_Ext` table rooted at `root` and its header key slice, if present and valid.
@(require_results)
find_unique_table :: proc "contextless" (doc: ^Document, root: Node_Index) -> (tbl: Table, keys: []Node, ok: bool) {
	t, found := table_of(doc, root)
	if !found || t.width == 0 || t.keys_n != t.width || !bool(t.unique_keys) {
		return {}, nil, false
	}
	ext := &doc.ext.format.(Tabular_Ext)
	if u64(t.keys_lo) + u64(t.keys_n) > u64(len(ext.keys)) {
		return {}, nil, false
	}
	return t, ext.keys[t.keys_lo:][:t.keys_n], true
}

// Finds the table whose subtree contains `at` (tables are sorted by node and never nest).
// Invariant: every `t` in `ext.tables` has `t.node < Node_Index(len(doc.nodes))`.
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
// Skips `row_policy` when `t.unique_keys` is set, defers `doc.nodes[at].n` until a match to keep register pressure
// low and avoid loading `doc.nodes[at]` on misses, and tail-calls `row_member_linear` (unslotted) or `row_member_slow`.
// Invariant: `t.slots_len` is 0 or a power of two with an empty slot, and slot entries `1..=t.keys_n` index `ext.keys[t.keys_lo:]`.
@(private)
row_member_ext :: #force_inline proc "contextless" (doc: ^Document, ext: ^Tabular_Ext, t: ^Table, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	if intrinsics.expect(.Held not_in doc.flags && len(name) <= 16, true) {
		if intrinsics.expect(bool(t.unique_keys), true) || row_policy_ext(doc, ext, dups) != .Last {
			if intrinsics.expect(t.slots_len == 0, false) {
				return row_member_linear(doc, t, at, name, dups)
			}
			h := text_hash_short(raw_data(name), len(name), ext.seed)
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
					if slot < doc.nodes[at].n {
						return at + Node_Index(slot), .Found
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
			if u32(col) + 1 < doc.nodes[at].n {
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

// Looks up header `name` in row `at` of table `t` under `dups`, using the table's hash slots when present.
// Invariant: `doc.ext.format` holds `Tabular_Ext`, `t.slots_len` is 0 or a power of two with an empty slot, and `cells <= t.keys_n`.
@(private)
row_member :: proc "contextless" (doc: ^Document, t: Table, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_type_assert #no_bounds_check {
	cells := row_cells(doc, t.keys_n, at)
	keys := table_keys_at(doc, t.keys_lo, t.keys_n)
	// Hash slots map each distinct key to its first column; under `.Last` on duplicate headers, a hit bounds the reverse scan.
	if t.slots_len != 0 {
		ext := &doc.ext.format.(Tabular_Ext)
		slots := ext.slots[t.slots_lo:][:t.slots_len]
		mask := t.slots_len - 1
		for i := text_hash(transmute([]u8)name, ext.seed) & mask; slots[i] != 0; i = (i + 1) & mask {
			col := Node_Index(slots[i]) - 1
			if doc_names(doc, keys[col], name) {
				if int(col) >= cells {
					return NO_NODE, .Missing
				}
				if t.unique_keys || dups != .Last {
					return at + 1 + col, .Found
				}
				for j := cells - 1; j > int(col); j -= 1 {
					if doc_names(doc, keys[j], name) {
						return at + 1 + Node_Index(j), .Found
					}
				}
				return at + 1 + col, .Found
			}
		}
		return NO_NODE, .Missing
	}
	if dups == .Last && !t.unique_keys {
		for j := cells - 1; j >= 0; j -= 1 {
			if doc_names(doc, keys[j], name) {
				return at + 1 + Node_Index(j), .Found
			}
		}
		return NO_NODE, .Missing
	}
	for j in 0 ..< cells {
		if doc_names(doc, keys[j], name) {
			return at + 1 + Node_Index(j), .Found
		}
	}
	return NO_NODE, .Missing
}

// Counts the distinct keys visible in row `at` of table `t`. Invariant: `at` is a valid row of `t` in `doc.nodes`.
@(private)
row_length :: proc "contextless" (doc: ^Document, t: Table, at: Node_Index) -> int #no_type_assert #no_bounds_check {
	cells := row_cells(doc, t.keys_n, at)
	if t.unique_keys || row_policy(doc, .Default) == .Group {
		return cells
	}
	if t.slots_len != 0 {
		slots := doc.ext.format.(Tabular_Ext).slots[t.slots_lo:][:t.slots_len]
		count := 0
		for slot in slots {
			if slot != 0 && int(slot - 1) < cells {
				count += 1
			}
		}
		return count
	}
	keys := table_keys_at(doc, t.keys_lo, t.keys_n)
	count := 0
	for j in 0 ..< cells {
		if !cell_dropped(doc, keys, j, cells, .First) {
			count += 1
		}
	}
	return count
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
next_cell_slow :: #force_no_inline proc "contextless" (doc: ^Document, c: ^Children, dups: Duplicates) -> (value: Node_Index, p: Presence) #no_type_assert #no_bounds_check {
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
	kept := doc.ext.format.(Tabular_Ext).dups
	policy := kept
	if kept != .First && kept != .Last {
		kept = .All
		policy = read_dups(doc.format, dups)
	}
	for c.next < c.container + 1 + cells {
		j := c.next - c.container - 1
		value = c.next
		k := keys[j]
		c.next += 1
		if c.named {
			if !doc_names(doc, k, c.name) || kept != .All && cell_dropped(doc, keys, int(j), int(cells), kept) {
				continue
			}
		} else if kept == .Last {
			if cell_dropped(doc, keys, int(j), int(cells), kept) {
				continue
			}
		} else if policy != .Group {
			if cell_dropped(doc, keys, int(j), int(cells), .First) {
				continue
			}
			if policy != .First {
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

// Allocates a single-table `Doc_Ext` sized for `ncols` header keys (with overflow, alignment, and `u32` guards)
// and an optional inline `sheet` map. Callers populate `ext.format.(Tabular_Ext).keys`, call `fill_tabular_slots`,
// and finalize `tables[0]` / `dups` / `seed`.
// Exact byte size of a single-table `Tabular_Ext` allocation for `ncols` columns.
@(require_results)
tabular_ext_bytes :: proc "contextless" (ncols: int) -> (bytes: u64, ok: bool) {
	if ncols < 0 || u64(ncols) > u64(max(u32)) {
		return 0, false
	}
	slots_len, sok := tabular_slots_len(ncols)
	if !sok {
		return 0, false
	}
	#assert(align_of(Node) >= align_of(Table) && align_of(Table) >= align_of(u32))
	#assert(size_of(Node) % align_of(Table) == 0 && size_of(Table) % align_of(u32) == 0)
	keys_at := (size_of(Doc_Ext) + align_of(Node) - 1) & ~int(align_of(Node) - 1)
	if ncols > (max(int) - keys_at - size_of(Table)) / size_of(Node) {
		return 0, false
	}
	slots_at := keys_at + ncols * size_of(Node) + size_of(Table)
	if slots_len > (max(int) - slots_at) / size_of(u32) {
		return 0, false
	}
	return u64(slots_at + slots_len * size_of(u32)), true
}

@(require_results)
alloc_tabular_ext :: proc(
	ncols: int,
	allocator: runtime.Allocator,
	sheet: ^Sheet_Map = nil,
) -> (ext: ^Doc_Ext, err: runtime.Allocator_Error) {
	ext_bytes, eok := tabular_ext_bytes(ncols)
	if !eok {
		return nil, .Out_Of_Memory
	}
	slots_len, _ := tabular_slots_len(ncols)
	align := max(align_of(Doc_Ext), align_of(Node))
	keys_at := (size_of(Doc_Ext) + align_of(Node) - 1) & ~int(align_of(Node) - 1)
	table_at := keys_at + ncols * size_of(Node)
	slots_at := table_at + size_of(Table)
	size := int(ext_bytes)
	sheet_start := size
	if sheet != nil {
		assert(sheet.archive_mode != .Heap)
		ext_sheet_lists(&size, nil, sheet)
		if size < 0 {
			return nil, .Out_Of_Memory
		}
	}
	raw := alloc_exact(size, align, allocator) or_return
	base := raw_data(raw)
	ext = (^Doc_Ext)(base)
	ext^ = {}
	if sheet != nil {
		ext.sheet = sheet^
		spos := sheet_start
		ext_sheet_lists(&spos, base, &ext.sheet)
	}
	placed_keys: []Node
	if ncols > 0 {
		placed_keys = ([^]Node)(base[keys_at:])[:ncols]
	}
	placed_slots: []u32
	if slots_len > 0 {
		placed_slots = ([^]u32)(base[slots_at:])[:slots_len]
		runtime.mem_zero(raw_data(placed_slots), slots_len * size_of(u32))
	}
	placed_tables := ([^]Table)(base[table_at:])[:1]
	placed_tables[0] = Table{
		node      = ROOT,
		keys_n    = u32(ncols),
		slots_len = u32(slots_len),
	}
	ext.format = Tabular_Ext{
		tables = placed_tables,
		keys   = placed_keys,
		slots  = placed_slots,
	}
	return ext, nil
}

// Builds a single-table `Tabular_Ext` (with a linear-probing hash table for >= `SMALL_OBJECT` columns)
// from pre-built header `keys` whose byte spans lie in `backing`.
// Preconditions: `keys` are raw byte spans or `SPELLING_DECODE | SPELLING_LAX` (tolerated UTF-8; format-escaped
// keys are not decoded here); `sheet.archive_mode` must not be `.Heap` when `sheet != nil`. Records `dups` and `unique_keys`, but does not enforce `.Refuse` (callers check beforehand).
@(require_results)
make_tabular_ext :: proc(
	backing: []u8,
	keys: []Node,
	dups: Duplicates,
	nrows: int,
	allocator: runtime.Allocator,
	sheet: ^Sheet_Map = nil,
	seed: u64 = 0,
) -> (ext: ^Doc_Ext, err: runtime.Allocator_Error) {
	ncols := len(keys)
	ext = alloc_tabular_ext(ncols, allocator, sheet) or_return
	te := &ext.format.(Tabular_Ext)
	if ncols > 0 {
		copy(te.keys, keys)
	}
	@(static, rodata) lax_fmt := Format{same_text = lax_same_text, key_hash = lax_key_hash}
	unique := fill_tabular_slots(backing, &lax_fmt, te.keys, te.slots, seed) < 0
	te.tables[0].first_row = 1
	te.tables[0].width = u32(ncols) if nrows > 0 else 0
	te.tables[0].unique_keys = b32(ncols > 0 && unique)
	te.dups = dups
	te.seed = seed
	return ext, nil
}

// Slot count for a table of `keys_n` header keys: 0 below `SMALL_OBJECT`, else the power-of-two size from `table_size`.
@(require_results)
tabular_slots_len :: proc "contextless" (keys_n: int) -> (n: int, ok: bool) {
	if keys_n < 0 {
		return 0, false
	}
	if keys_n < SMALL_OBJECT {
		return 0, true
	}
	n = table_size(keys_n)
	return n, n != 0 && u64(n) <= u64(max(u32))
}

// Fills `slots` for one table's header `keys` using `token_key_hash` and `same_keys`.
// Returns the first repeated column index, or -1 when all keys are distinct.
@(require_results)
fill_tabular_slots :: proc "contextless" (src: []u8, format: ^Format, keys: []Token, slots: []u32, seed: u64 = 0) -> (repeat: int) {
	if len(slots) == 0 {
		for k, i in keys {
			for o in keys[:i] {
				if same_keys(format, src, k, src, o) {
					return i
				}
			}
		}
		return -1
	}
	repeat = -1
	mask := u32(len(slots) - 1)
	next_key: for k, col in keys {
		h := token_key_hash(src, format, k, seed) & mask
		for ; slots[h] != 0; h = (h + 1) & mask {
			if same_keys(format, src, k, src, keys[int(slots[h]) - 1]) {
				if repeat < 0 {
					repeat = col
				}
				continue next_key
			}
		}
		slots[h] = u32(col + 1)
	}
	return repeat
}
