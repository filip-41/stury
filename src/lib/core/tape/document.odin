package tape

import "base:runtime"
import "stury:lib/base/spell"

// A `Document` is stury's parsed representation of an input text. Queries, writers, editors, and format
// converters all read from it; path scans produce a partial document holding only the nodes they reached.

// Flat preorder tape of nodes and metadata facts over source bytes. Immutable after build, so threads can share it lock-free.
Document :: struct {
	src:        []u8, // borrowed unless `.Owns_Src` is set
	// Preorder node tape for the root value (`nodes[0].n == len(nodes)`), so iterating `nodes` walks the whole root.
	// Side tables outside the value tree (e.g. tabular headers, XML DTDs) live in `ext`.
	nodes:      []Node,
	format:     ^Format,
	partial:    ^Partial, // path-scan metadata (answers, kept indices, missing names); nil for full builds
	ext:        ^Doc_Ext, // optional per-format side tables, held spans, and origin; nil when unused
	present:    Facts, // bitset of fact kinds present in `facts` (plus `.Namespace` when names are namespaced)
	flags:      Doc_Flags,
	facts:      []Fact, // sorted by node, then source order
	counts:     []Child_Count, // sorted by node; only for containers whose inline `spelling` count saturated
	root_close: u64, // byte offset past the root value's closing delimiter, avoiding a scan on write
	allocator:  runtime.Allocator,
}

// 120 B on 64-bit targets, with hot read fields in cache line 0 (0..63) and `facts` starting cache line 1.
#assert(size_of(rawptr) != 8 || size_of(Document) == 120)
#assert(size_of(rawptr) != 8 || offset_of(Document, facts) == 64)

destroy :: proc {
	destroy_document,
	destroy_demand,
	destroy_index,
	destroy_line_index,
	destroy_children,
	destroy_pieces,
	destroy_records,
	destroy_node_path,
}

// Frees all memory owned by `doc` and resets it to zero.
// Frees `src` only when `.Owns_Src` is set, and under `.Borrowed` frees only `partial`.
destroy_document :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	a := doc.allocator
	if .Borrowed in doc.flags {
		if doc.partial != nil {
			free(doc.partial, a)
		}
		doc^ = {}
		return
	}
	if p := raw_data(doc.nodes); p != nil {
		if .Mapped_Nodes in doc.flags {
			nodes_unmap(doc.nodes)
		} else {
			free(p, a)
		}
	}
	if p := raw_data(doc.facts); p != nil {
		free(p, a)
	}
	if p := raw_data(doc.counts); p != nil {
		free(p, a)
	}
	if doc.ext != nil {
		if doc.ext.sheet.archive_mode == .Heap && raw_data(doc.ext.sheet.archive) != nil {
			delete(doc.ext.sheet.archive, a)
		}
		free(doc.ext, a)
	}
	if .Owns_Src in doc.flags && raw_data(doc.src) != nil {
		free(raw_data(doc.src), a)
	}
	if doc.partial != nil {
		free(doc.partial, a)
	}
	doc^ = {}
}

// Deep-copies `doc` into `allocator` (including `src` when `.Owns_Src` is set). A `.Borrowed` query document
// continues borrowing its backing nodes and clones only its `partial` answers. Leaves nothing allocated on error.
@(require_results)
clone_document :: proc(doc: ^Document, allocator := context.allocator) -> (c: Document, err: runtime.Allocator_Error) {
	if doc == nil {
		return {}, nil
	}
	out := doc^
	out.allocator, out.partial = allocator, nil
	if .Borrowed not_in doc.flags {
		out.flags -= {.Mapped_Nodes}
		out.nodes, out.facts, out.counts, out.ext = nil, nil, nil, nil
		if .Owns_Src in doc.flags {
			out.src = nil
		}
	}
	defer if err != nil {
		destroy_document(&out)
	}
	if .Borrowed not_in doc.flags {
		out.nodes = clone_list(doc.nodes, allocator) or_return
		out.facts = clone_list(doc.facts, allocator) or_return
		out.counts = clone_list(doc.counts, allocator) or_return
		if .Owns_Src in doc.flags {
			out.src = clone_list(doc.src, allocator) or_return
		}
		if doc.ext != nil {
			cloned_ext := doc.ext^
			if len(cloned_ext.sheet.archive) > 0 && (cloned_ext.sheet.archive_mode == .Inline || cloned_ext.sheet.archive_mode == .Heap) {
				cloned_ext.sheet.archive_mode = .Inline
			} else {
				cloned_ext.sheet.archive_mode = .Borrowed
			}
			out.ext = ext_make(cloned_ext, allocator) or_return
		}
	}
	if x := doc.partial; x != nil {
		owned := .Borrowed not_in doc.flags
		y := partial_block(max(len(x.starts) - 1, 0), len(x.answers), len(x.kept) if owned else 0, len(x.missing) if owned else 0, len(x.names) if owned else 0, x.dups, allocator) or_return
		y.facts = x.facts
		copy(y.answers, x.answers)
		copy(y.starts, x.starts)
		if owned {
			copy(y.kept, x.kept)
			copy(y.missing, x.missing)
			copy(y.names, x.names)
		} else {
			y.kept, y.missing, y.names = x.kept, x.missing, x.names
		}
		out.partial = y
	}
	return out, nil
}

// Allocates a `Partial` and all of its backing slices in one contiguous block (freed whole by `destroy_document`).
// Zeroes `starts`; leaves the other slices uninitialized for the caller to fill.
@(require_results)
partial_block :: proc(paths, answers, kept, missing, names: int, dups: Duplicates, allocator: runtime.Allocator) -> (x: ^Partial, err: runtime.Allocator_Error) {
	#assert(align_of(Partial) >= 4 && size_of(Partial) % 4 == 0)
	#assert(align_of(Answer) == 4 && size_of(Answer) % 4 == 0)
	#assert(align_of(Kept_Child) == 4 && size_of(Kept_Child) % 4 == 0)
	#assert(align_of(Missing_Name) == 4 && size_of(Missing_Name) % 4 == 0)
	if paths < 0 || answers < 0 || kept < 0 || missing < 0 || names < 0 {
		return nil, .Invalid_Argument
	}
	if answers > max(int) / size_of(Answer) ||
	   paths >= max(int) / size_of(u32) ||
	   kept > max(int) / size_of(Kept_Child) ||
	   missing > max(int) / size_of(Missing_Name) {
		return nil, .Out_Of_Memory
	}
	starts_at := u64(size_of(Partial)) + u64(answers) * size_of(Answer)
	kept_at := starts_at + (u64(paths) + 1) * size_of(u32)
	missing_at := kept_at + u64(kept) * size_of(Kept_Child)
	names_at := missing_at + u64(missing) * size_of(Missing_Name)
	total := names_at + u64(names)
	if total > u64(max(int)) || total < names_at || names_at < missing_at || missing_at < kept_at || kept_at < starts_at {
		return nil, .Out_Of_Memory
	}
	block := alloc_exact(int(total), align_of(Partial), allocator) or_return
	x = (^Partial)(raw_data(block))
	x^ = {
		answers = ([^]Answer)(raw_data(block[size_of(Partial):]))[:answers],
		starts  = ([^]u32)(raw_data(block[starts_at:]))[:paths + 1],
		kept    = ([^]Kept_Child)(raw_data(block[kept_at:]))[:kept],
		missing = ([^]Missing_Name)(raw_data(block[missing_at:]))[:missing],
		names   = block[names_at:][:names],
		dups    = dups,
	}
	runtime.mem_zero(raw_data(x.starts), len(x.starts) * size_of(u32))
	return
}

@(private = "file")
clone_list :: proc(list: []$T, allocator: runtime.Allocator) -> (out: []T, err: runtime.Allocator_Error) {
	if len(list) == 0 {
		return nil, nil
	}
	when size_of(T) > 1 {
		if len(list) > max(int) / size_of(T) {
			return nil, .Out_Of_Memory
		}
	}
	need := len(list) * size_of(T)
	data := alloc_exact(need, align_of(T), allocator) or_return
	out = ([^]T)(raw_data(data))[:len(list)]
	copy(out, list)
	return
}

// Allocates a copy of `from` and of all the lists it holds in one contiguous block (freed whole by `destroy_document`).
@(require_results)
ext_make :: proc(from: Doc_Ext, allocator: runtime.Allocator) -> (ext: ^Doc_Ext, err: runtime.Allocator_Error) {
	sized := from
	size := ext_lists(nil, &sized)
	if size < 0 {
		return nil, .Out_Of_Memory
	}
	raw := alloc_exact(size, align_of(Doc_Ext), allocator) or_return
	ext = (^Doc_Ext)(raw_data(raw))
	ext^ = from
	ext_lists(raw_data(raw), ext)
	return
}

// Places the lists of `ext` in `base` and points `ext` at them, or only sizes them when `base == nil` (negative on
// overflow).
@(private = "file")
ext_lists :: proc "contextless" (base: [^]u8, ext: ^Doc_Ext) -> int {
	size := size_of(Doc_Ext)
	ext.held = ext_list(&size, base, ext.held)
	ext.tag_numbers = ext_list(&size, base, ext.tag_numbers)
	ext.origin_spans = ext_list(&size, base, ext.origin_spans)
	switch &f in ext.format {
	case Tabular_Ext:
		f.tables, f.keys, f.slots = ext_list(&size, base, f.tables), ext_list(&size, base, f.keys), ext_list(&size, base, f.slots)
	case Markup_Ext:
		f.scopes, f.uris, f.uri_text = ext_list(&size, base, f.scopes), ext_list(&size, base, f.uris), ext_list(&size, base, f.uri_text)
		f.dtd.entities, f.dtd.attrs = ext_list(&size, base, f.dtd.entities), ext_list(&size, base, f.dtd.attrs)
		f.dtd.slots, f.dtd.bytes = ext_list(&size, base, f.dtd.slots), ext_list(&size, base, f.dtd.bytes)
	case Html_Ext:
		f.ends, f.texts, f.pieces = ext_list(&size, base, f.ends), ext_list(&size, base, f.texts), ext_list(&size, base, f.pieces)
	case nil:
	}
	ext_sheet_lists(&size, base, &ext.sheet)
	return size
}

// Places a `Sheet_Map`'s packed `meta` slice (and `archive` when `.Inline`) inside `base`, or only advances `size^` when `base == nil`.
@(private)
ext_sheet_lists :: proc "contextless" (size: ^int, base: [^]u8, sm: ^Sheet_Map) {
	if sm == nil {
		return
	}
	if base == nil {
		_ = ext_list(size, nil, sm.meta)
		if sm.archive_mode == .Inline {
			_ = ext_list(size, nil, sm.archive)
		}
		return
	}
	sm.meta = ext_list(size, base, sm.meta)
	if sm.archive_mode == .Inline {
		sm.archive = ext_list(size, base, sm.archive)
	}
}

// Transfers ownership of heap-allocated `buf` (allocated with `doc.allocator`) to `doc` when
// `doc.src` or `doc.ext.sheet.archive` borrows `buf`. Returns true if ownership was transferred.
adopt_src :: proc "contextless" (doc: ^Document, buf: []u8) -> bool {
	if doc == nil || len(buf) == 0 {
		return false
	}
	if .Owns_Src not_in doc.flags && raw_data(doc.src) == raw_data(buf) && len(doc.src) == len(buf) {
		doc.flags -= {.Borrowed}
		doc.flags += {.Owns_Src}
		return true
	}
	if doc.ext != nil {
		sm := &doc.ext.sheet
		if sm.archive_mode == .Borrowed && raw_data(sm.archive) == raw_data(buf) && len(sm.archive) == len(buf) {
			sm.archive_mode = .Heap
			return true
		}
	}
	return false
}

// Reverses a prior `adopt_src(doc, buf)` call on error rollback before destroying `doc`.
unadopt_src :: proc "contextless" (doc: ^Document, buf: []u8) {
	if doc == nil || len(buf) == 0 {
		return
	}
	if .Owns_Src in doc.flags && raw_data(doc.src) == raw_data(buf) && len(doc.src) == len(buf) {
		doc.flags -= {.Owns_Src}
		return
	}
	if doc.ext != nil {
		sm := &doc.ext.sheet
		if sm.archive_mode == .Heap && raw_data(sm.archive) == raw_data(buf) && len(sm.archive) == len(buf) {
			sm.archive_mode = .Borrowed
		}
	}
}

// Clears a borrowed `Sheet_Map.archive` slice when it aliases `buf` (or unconditionally when `buf == nil`),
// preventing a dangling pointer when the caller frees `buf` instead of adopting it.
clear_borrowed_archive :: proc "contextless" (doc: ^Document, buf: []u8 = nil) {
	if doc == nil || doc.ext == nil {
		return
	}
	sm := &doc.ext.sheet
	if sm.archive_mode != .Borrowed {
		return
	}
	if buf == nil || raw_data(sm.archive) == raw_data(buf) {
		sm.archive = nil
	}
}

// Packs `view` into a 4-byte-aligned `[]u32` metadata blob suitable for `Sheet_Map.meta`.
@(require_results)
sheet_map_pack :: proc(view: Sheet_Map_View, allocator: runtime.Allocator) -> (meta: []u32, err: runtime.Allocator_Error) {
	#assert(size_of(Sheet_Map_Header) % 4 == 0 && align_of(Sheet_Map_Header) == 4)
	#assert(size_of(Sheet_Map_Entry) % 4 == 0 && align_of(Sheet_Map_Entry) == 4)
	#assert(size_of(Sheet_Formula) % 4 == 0 && align_of(Sheet_Formula) == 4)
	#assert(size_of(Sheet_Merge) % 4 == 0 && align_of(Sheet_Merge) == 4)
	#assert(size_of(Sheet_Header) % 4 == 0 && align_of(Sheet_Header) == 4)

	words := u64(size_of(Sheet_Map_Header) / 4)
	w_sheets := u64(len(view.sheets)) * (size_of(Sheet_Map_Entry) / 4)
	w_rows := u64(len(view.row_nums))
	w_cols := u64(len(view.col_map))
	w_forms := u64(len(view.formulas)) * (size_of(Sheet_Formula) / 4)
	w_merges := u64(len(view.merges)) * (size_of(Sheet_Merge) / 4)
	w_hdrs := u64(len(view.headers)) * (size_of(Sheet_Header) / 4)
	w_bytes := (u64(len(view.bytes)) + 3) / 4
	total := words + w_sheets + w_rows + w_cols + w_forms + w_merges + w_hdrs + w_bytes
	if total > u64(max(int) / 4) {
		return nil, .Out_Of_Memory
	}
	meta = make([]u32, int(total), allocator) or_return

	hdr := (^Sheet_Map_Header)(raw_data(meta))
	hdr^ = {
		sheets_n    = u32(len(view.sheets)),
		row_nums_n  = u32(len(view.row_nums)),
		col_map_n   = u32(len(view.col_map)),
		formulas_n  = u32(len(view.formulas)),
		merges_n    = u32(len(view.merges)),
		headers_n   = u32(len(view.headers)),
		bytes_n     = u32(len(view.bytes)),
		selector_lo = view.selector_lo,
		selector_n  = view.selector_n,
		header_row  = view.header_row,
		selector    = view.selector,
		flags       = view.flags,
	}
	pos := size_of(Sheet_Map_Header) / 4
	if len(view.sheets) > 0 {
		dst := ([^]Sheet_Map_Entry)(raw_data(meta[pos:]))[:len(view.sheets)]
		copy(dst, view.sheets)
		pos += int(w_sheets)
	}
	if len(view.row_nums) > 0 {
		copy(meta[pos:][:len(view.row_nums)], view.row_nums)
		pos += int(w_rows)
	}
	if len(view.col_map) > 0 {
		copy(meta[pos:][:len(view.col_map)], view.col_map)
		pos += int(w_cols)
	}
	if len(view.formulas) > 0 {
		dst := ([^]Sheet_Formula)(raw_data(meta[pos:]))[:len(view.formulas)]
		copy(dst, view.formulas)
		pos += int(w_forms)
	}
	if len(view.merges) > 0 {
		dst := ([^]Sheet_Merge)(raw_data(meta[pos:]))[:len(view.merges)]
		copy(dst, view.merges)
		pos += int(w_merges)
	}
	if len(view.headers) > 0 {
		dst := ([^]Sheet_Header)(raw_data(meta[pos:]))[:len(view.headers)]
		copy(dst, view.headers)
		pos += int(w_hdrs)
	}
	if len(view.bytes) > 0 {
		dst := ([^]u8)(raw_data(meta[pos:]))[:len(view.bytes)]
		copy(dst, view.bytes)
	}
	return meta, nil
}

// Decodes zero-copy typed views out of `sm.meta`.
sheet_map_view :: proc "contextless" (sm: ^Sheet_Map) -> (v: Sheet_Map_View, ok: bool) {
	if sm == nil || len(sm.meta) < size_of(Sheet_Map_Header) / 4 {
		return {}, false
	}
	hdr := (^Sheet_Map_Header)(raw_data(sm.meta))^
	pos := size_of(Sheet_Map_Header) / 4
	w_sheets := int(hdr.sheets_n) * (size_of(Sheet_Map_Entry) / 4)
	w_rows := int(hdr.row_nums_n)
	w_cols := int(hdr.col_map_n)
	w_forms := int(hdr.formulas_n) * (size_of(Sheet_Formula) / 4)
	w_merges := int(hdr.merges_n) * (size_of(Sheet_Merge) / 4)
	w_hdrs := int(hdr.headers_n) * (size_of(Sheet_Header) / 4)
	w_bytes := (int(hdr.bytes_n) + 3) / 4
	if pos + w_sheets + w_rows + w_cols + w_forms + w_merges + w_hdrs + w_bytes > len(sm.meta) {
		return {}, false
	}
	if hdr.sheets_n > 0 {
		v.sheets = ([^]Sheet_Map_Entry)(raw_data(sm.meta[pos:]))[:hdr.sheets_n]
		pos += w_sheets
	}
	if hdr.row_nums_n > 0 {
		v.row_nums = sm.meta[pos:][:hdr.row_nums_n]
		pos += w_rows
	}
	if hdr.col_map_n > 0 {
		v.col_map = sm.meta[pos:][:hdr.col_map_n]
		pos += w_cols
	}
	if hdr.formulas_n > 0 {
		v.formulas = ([^]Sheet_Formula)(raw_data(sm.meta[pos:]))[:hdr.formulas_n]
		pos += w_forms
	}
	if hdr.merges_n > 0 {
		v.merges = ([^]Sheet_Merge)(raw_data(sm.meta[pos:]))[:hdr.merges_n]
		pos += w_merges
	}
	if hdr.headers_n > 0 {
		v.headers = ([^]Sheet_Header)(raw_data(sm.meta[pos:]))[:hdr.headers_n]
		pos += w_hdrs
	}
	if hdr.bytes_n > 0 {
		v.bytes = ([^]u8)(raw_data(sm.meta[pos:]))[:hdr.bytes_n]
	}
	v.selector_lo = hdr.selector_lo
	v.selector_n = hdr.selector_n
	v.selector = hdr.selector
	v.header_row = hdr.header_row
	v.flags = hdr.flags
	return v, true
}

// Places a copy of `list` in `base`, aligned for its entries, or only advances `size^` when `base == nil`.
@(private = "file")
ext_list :: proc "contextless" (size: ^int, base: [^]u8, list: []$T) -> []T {
	#assert(align_of(T) <= align_of(Doc_Ext))
	if len(list) == 0 || size^ < 0 {
		return nil
	}
	pad := (-size^) & (align_of(T) - 1)
	if pad > max(int) - size^ || len(list) > (max(int) - size^ - pad) / size_of(T) {
		size^ = -1
		return nil
	}
	at := size^ + pad
	size^ = at + len(list) * size_of(T)
	if base == nil {
		return list
	}
	placed := ([^]T)(base[at:])[:len(list)]
	copy(placed, list)
	return placed
}

// Build and ownership flags describing how a `Document` was produced.
Doc_Flag :: enum u8 {
	Owns_Src,
	Stopped,   // stopped early; bytes past the stop point were not validated
	Tolerated, // input broke a rule allowed by `Options.tolerate`
	// Streaming input ended inside the root value; open containers listed in `Pieces.open` were closed at the cut,
	// dropping any truncated scalar or key without a value.
	Cut,
	// Token spans were copied into `Document.src` as reading progressed (so original input may be freed).
	// Offsets remain original-input offsets mapped through `Doc_Ext.held`; inter-token bytes are not retained.
	Held,
	Dropped, // duplicate-key policy dropped at least one object member during build
	// Query result borrowing its backing `src`, `nodes`, `facts`, `counts`, and `ext` from a longer-lived document;
	// owns only `partial`.
	Borrowed,
	// `nodes` was reserved directly from OS virtual memory (`nodes_reserve`) and is freed via `nodes_unmap`.
	Mapped_Nodes,
	Styles,    // each node's spelling holds its `Style` (see `style`)
	Dates,     // a string value's spelling holds the `Date_Kind` it is (see `date_kind`)
	Templates, // a string value's spelling holds `SPELLING_TEMPLATE` (see `template_syntax`)
	// The next flags record workbook extras a spreadsheet read kept as values only, so a
	// spreadsheet write can report them as dropped (`Formula`, `Merge`, `Style`, `Hidden`,
	// `Table`, `Defined_Name`, `Auto_Filter` facts).
	Formulas,                // source spreadsheet cells carried formulas; only cached values survive
	Missing_Cached_Formulas, // at least one read formula cell had no cached value and was read as null
	Merged_Cells,            // source spreadsheet had merged cell ranges
	Styled_Cells,            // source spreadsheet cells carried non-date styles (fonts, fills, number formats)
	Hidden_Content,          // source spreadsheet had hidden sheets, rows, or columns that were read in
	Tables,                  // source spreadsheet had Excel Tables (`<tableParts>`)
	Defined_Names,           // source spreadsheet had workbook defined names / named expressions
	Auto_Filter,             // source spreadsheet had autoFilter / filter-button database ranges
}

Doc_Flags :: bit_set[Doc_Flag; u32]

// Optional side data attached to a `Document`, allocated in one block with all nested slices and freed whole by `destroy`.
Doc_Ext :: struct {
	// Under `.Held`, maps original input offsets to packed offsets in `Document.src`, sorted by `lo`.
	held:         []Held_Span,
	// The numbers of the `.Tag_Number` facts marked `.Wide`, each at its fact's `value_at`.
	tag_numbers:  []spell.Number,
	origin:       Origin,
	// Optional decoded-offset -> source-`Place` projection table for sub-documents parsed from decoded strings
	// (e.g. escaped JSON/TOML strings, YAML block/folded scalars, XML/HTML entities & CDATA); nil when unused.
	origin_spans: []Origin_Span,
	format:       Format_Ext,
	// Compact spreadsheet archive & packed OOXML coordinate map (XLSX/XLSM surgical editing); zero for other formats.
	sheet:        Sheet_Map,
}

Sheet_Archive_Mode :: enum u8 {
	Borrowed, // borrows caller's input bytes
	Inline,   // copied inside the `Doc_Ext` allocation block
	Heap,     // separate heap slice freed by `destroy_document`
}

Sheet_Map_Flag :: enum u8 {
	All_Sheets,
	No_Header,
	Date_1904,
	Skip_Hidden_Sheets,
	Skip_Hidden_Rows,
	Skip_Hidden_Cols,
	Single_Row, // streamed single-row document whose `ROOT` is row 0 of `sheets[0]`
}

Sheet_Map_Flags :: bit_set[Sheet_Map_Flag; u8]

Sheet_Header :: struct {
	lo, n: u32,
}

Sheet_Formula_Flag :: enum u8 {
	Shared_Master,
	Shared_Slave,
	Array_Master,
	Array_Slave,
}

Sheet_Formula_Flags :: bit_set[Sheet_Formula_Flag; u8]

Sheet_Formula :: struct {
	row_num: u32,
	col:     u32,
	flags:   Sheet_Formula_Flags,
}

Sheet_Merge :: struct {
	row_lo: u32,
	row_hi: u32,
	col_lo: u32,
	col_hi: u32,
}

Sheet_Map_Entry :: struct {
	name_lo, name_n:                 u32, // into `Sheet_Map.bytes`
	target_lo, target_n:             u32, // ZIP path e.g. `"xl/worksheets/sheet1.xml"`
	table_target_lo, table_target_n: u32, // ZIP path e.g. `"xl/tables/table1.xml"` (0 if none)
	row_lo, row_n:                   u32, // slice into `Sheet_Map.row_nums` (tape data row idx -> 1-based OOXML row)
	col_lo, col_n:                   u32, // slice into `Sheet_Map.col_map` (logical col idx -> 0-based OOXML col)
	formula_lo, formula_n:           u32, // slice into `Sheet_Map.formulas` (sorted by `(row_num, col)`)
	merge_lo, merge_n:               u32, // slice into `Sheet_Map.merges`
	header_lo, header_n:             u32, // slice into `Sheet_Map.headers` (resolved column header names)
	header_row_num:                  u32, // 1-based physical row of header (0 if virtual/no_header)
	col_offset:                      u32, // 0-based physical col offset (from `--table` / `--range`)
	col_limit:                       u32, // 0 = unbounded, else width of slice
	row_lo_bound:                    u32, // 0 = unbounded, else 1-based physical row floor
	row_hi_bound:                    u32, // 0 = unbounded, else 1-based physical row ceiling
	table_totals_rows:               u16,
}

// Resolves a 0-based logical column index `ci` inside `entry` to its 0-based physical spreadsheet column.
sheet_entry_phys_col :: #force_inline proc "contextless" (sm: ^Sheet_Map_View, entry: ^Sheet_Map_Entry, ci: int) -> u32 #no_bounds_check {
	if ci >= 0 && u32(ci) < entry.col_n {
		return sm.col_map[entry.col_lo + u32(ci)]
	}
	return entry.col_offset + u32(ci)
}

// Compact 40-byte handle stored on `Doc_Ext` with only POD slices (`archive` + packed 4-byte-aligned `meta`).
Sheet_Map :: struct {
	archive:      []u8,
	meta:         []u32,
	archive_mode: Sheet_Archive_Mode,
}

@(private)
Sheet_Map_Header :: struct {
	sheets_n:    u32,
	row_nums_n:  u32,
	col_map_n:   u32,
	formulas_n:  u32,
	merges_n:    u32,
	headers_n:   u32,
	bytes_n:     u32,
	selector_lo: u32,
	selector_n:  u32,
	header_row:  u16,
	selector:    Sheet_Selector,
	flags:       Sheet_Map_Flags,
}

Sheet_Map_View :: struct {
	sheets:      []Sheet_Map_Entry,
	row_nums:    []u32,
	col_map:     []u32,
	formulas:    []Sheet_Formula,
	merges:      []Sheet_Merge,
	headers:     []Sheet_Header,
	bytes:       []u8,
	selector_lo: u32,
	selector_n:  u32,
	selector:    Sheet_Selector,
	header_row:  u16,
	flags:       Sheet_Map_Flags,
}

// Per-format data beside the nodes, nil for formats that store none.
Format_Ext :: union {
	Tabular_Ext,
	Markup_Ext,
	Html_Ext,
}

// Per-document state of an HTML5 document: element closing offsets, multi-piece text spans (merged across comments or
// foster-parented runs), and whether scalar type inference was enabled.
Html_Ext :: struct {
	ends:   []Html_End, // sorted by node
	texts:  []Html_Text, // sorted by lo
	pieces: []Html_Span,
	infer:  bool,
}

// An HTML element container's closing offset in the document's source: `node` is its `.Object` node index, and `end`
// is the byte offset past its closing tag (or implied close).
Html_End :: struct {
	node: Node_Index,
	end:  u64,
}

#assert(size_of(Html_End) == 16)

// A multi-piece HTML text value's slice of `Html_Ext.pieces`: `lo` is the text node's start offset, and its spans are
// `Html_Ext.pieces[first:][:count]`.
Html_Text :: struct {
	lo:    u64,
	first: u32,
	count: u32,
}

#assert(size_of(Html_Text) == 16)

// One source span of a multi-piece HTML text value, with its HTML tokenizer mode and decode flags.
Html_Span :: struct {
	lo:    u64,
	n:     u32,
	mode:  u8,
	flags: u8,
}

#assert(size_of(Html_Span) == 16)

// A markup document's elements that declare a namespace, by which its format resolves the prefix of a name, and the
// DTD its text declares, by which its texts' entity references decode.
Markup_Ext :: struct {
	scopes:   []Markup_Scope, // sorted by node
	uris:     []Markup_Uri, // sorted by fact
	uri_text: []u8, // the bytes `uris` name
	dtd:      Markup_Dtd,
	// The scopes of a partial document hold every declaration around the nodes it kept, as a scan that keeps facts
	// holds them. A document of every value holds them all.
	whole:  bool,
}

// The internal subset of a markup text: its entities and attribute-list declarations, a table of their names, and the
// bytes they name beside the text's. A record names bytes by offset and length, into `bytes` or into the text. Zero
// for a text with no DTD.
Markup_Dtd :: struct {
	entities: []Markup_Entity,
	attrs:    []Markup_Attribute,
	// A power of two of slots or none, each 0 or a record's index plus one, its kind in the top two bits, by its name's
	// hash.
	slots:    []u32,
	bytes:    []u8,
	flags:    Markup_Dtd_Flags,
	seed:     u32,
}

Markup_Dtd_Flag :: enum u32 {
	Complete, // no external subset and no parameter-entity reference: a reference to an undeclared entity is not well-formed
	Standalone, // the XML declaration says `standalone="yes"`
	Html, // the public identifier is one the HTML standard lists, so its named references read
	Defaults, // an attribute-list declaration gives a default
	Tokenized, // an attribute-list declaration gives a type other than `CDATA`
	In_Place, // a reference was walked over its literal, so some nodes lie in the internal subset
	Stopped, // a parameter entity that was not read was referenced: later entity and attribute-list declarations are not processed
}

Markup_Dtd_Flags :: bit_set[Markup_Dtd_Flag; u32]

// An entity's replacement text is `text_n` bytes at `text_lo`, in the DTD's bytes when `.Stored` and in the text
// otherwise, and its literal is `lit_n` bytes at `lit_lo`, past the opening quote. `size` bounds the bytes its
// expansion decodes to, saturating. A document's entities are all `.Stored`.
Markup_Entity :: struct {
	text_lo: u64,
	lit_lo:  u64,
	size:    u64,
	name_lo: u32,
	text_n:  u32,
	lit_n:   u32,
	name_n:  u16,
	flags:   Markup_Entity_Flags,
}

#assert(size_of(Markup_Entity) == 40)

Markup_Entity_Flag :: enum u16 {
	Parameter, // `%name;`
	External, // a `SYSTEM` or `PUBLIC` entity, never read
	Unparsed, // an external entity with an `NDATA` notation
	Stored, // the replacement text is in the bytes, since it differs from the literal
	Lit_Stored, // the literal is in the bytes, from a parameter entity's stored replacement text
	Measured, // `size` and the flags from `Markup` on are set
	Measuring, // being measured: a reference to it now is a recursion
	Markup, // the replacement text, with the entities it refers to, holds a `<`
	Element, // the replacement text, with the entities it refers to, holds a start tag
	Respelled, // the replacement text holds markup the literal does not spell, so it cannot be walked over the literal
	Cdata_End, // the replacement text holds `]]>`
	External_Ref, // the replacement text refers to an external entity
	Unparsed_Ref, // the replacement text refers to an unparsed entity
	Undeclared_Ref, // the replacement text refers to an entity no declaration names
}

Markup_Entity_Flags :: bit_set[Markup_Entity_Flag; u16]

Markup_Attr_Flag :: enum u8 {
	Tokenized, // a type other than `CDATA`, whose value collapses its spaces
	Defaulted,
	Qualified, // the name has a prefix, so a tag it is a default of has its names judged again
	Decodes,   // default value needs entity decoding or tokenized whitespace collapsing
	Id,        // declared with DTD attribute type `ID`
}

Markup_Attr_Flags :: bit_set[Markup_Attr_Flag; u8]

// An attribute an attribute-list declaration names. A default's fact spans the text from the attribute's name through
// the default's closing quote, as an attribute in a tag spans its name through its value; `.Decodes` reports whether
// the default's value needs entity decoding or tokenized whitespace collapsing. `size` bounds the decoded byte length.
Markup_Attribute :: struct {
	fact_lo:    u64,
	size:       u64,
	element_lo: u32,
	name_lo:    u32,
	fact_n:     u32,
	next:       u32, // the element's next declaration, `max(u32)` for none
	element_n:  u16,
	name_n:     u16,
	flags:      Markup_Attr_Flags,
}

#assert(size_of(Markup_Attribute) == 40)

// An element that declares a namespace: the node of its value, the node past its subtree, and the index in
// `Markup_Ext.scopes` of the nearest element around it that declares one, `NO_SCOPE` for none.
Markup_Scope :: struct {
	node, end: Node_Index,
	parent:    u32,
}

NO_SCOPE :: max(u32)

// The decode of a namespace declaration whose value is not as written: the index of its fact in `Document.facts`, and
// where in `Markup_Ext.uri_text` the decode lies.
Markup_Uri :: struct {
	fact, n: u32,
	lo:      u64,
}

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

// Side metadata attached to a partial (path-scanned) document, allocated in one block with its slices.
Partial :: struct {
	answers: []Answer, // grouped by path, each path's answers in document order
	starts:  []u32, // path `i` spans `answers[starts[i]:starts[i + 1]]`
	kept:    []Kept_Child, // sorted by node
	missing: []Missing_Name, // sorted by node
	names:   []u8, // backing bytes for `missing`
	dups:    Duplicates, // resolved duplicate-key policy used during the scan (never `.Default`)
	facts:   bool, // whether facts were retained (`Demand.facts`)
}

// Maps a held token's original input offset `lo` to its copied offset `at` inside `Document.src`.
Held_Span :: struct {
	lo, at: u64,
}

// Outcome of navigating a step or resolving a path answer.
Presence :: enum u8 {
	Found,
	Missing,
	Wrong_Kind, // step cannot enter a value of this kind
	Not_Loaded, // partial document did not retain enough data to decide
}

// Single path result: the matched node, the deepest container reached (`.Missing`), or the incompatible value (`.Wrong_Kind`).
@(private = "file")
Answer :: struct {
	node:    Node_Index,
	outcome: Presence,
}

// A kept child's position in its original container.
@(private)
Kept_Child :: struct {
	node:  Node_Index,
	index: u32,
}

// A name looked up in `node` and not found.
@(private = "file")
Missing_Name :: struct {
	node: Node_Index,
	lo:   u32, // the name is `Partial.names[lo:][:n]`
	n:    u32,
}

// Rounds non-negative `n` up to a multiple of power-of-two `page`, returning false on invalid input or overflow.
@(private, require_results)
align_up :: #force_inline proc "contextless" (n, page: int) -> (aligned: int, ok: bool) {
	if page <= 0 || n < 0 {
		return 0, false
	}
	mask := page - 1
	if (page & mask) != 0 || n > max(int) - mask {
		return 0, false
	}
	return (n + mask) &~ mask, true
}

// Page-aligned byte length backing `n` nodes, or 0 on targets without OS reservation or for invalid/overflowing counts.
@(require_results)
nodes_mapped_bytes :: proc "contextless" (n: int) -> int {
	page := nodes_page_size()
	if page <= 0 || n <= 0 || n > max(int) / size_of(Node) {
		return 0
	}
	aligned, ok := align_up(n * size_of(Node), page)
	return aligned if ok else 0
}

// Builds a parent-index table over `doc.nodes`, mapping each node to its enclosing container (or `NO_NODE` for the root).
// Returns `nil, nil` when `doc == nil` or `len(doc.nodes) == 0`.
@(require_results)
build_parents :: proc(doc: ^Document, allocator := context.allocator) -> (parents: []Node_Index, err: runtime.Allocator_Error) {
	if doc == nil || len(doc.nodes) == 0 {
		return nil, nil
	}
	n := len(doc.nodes)
	parents = make([]Node_Index, n, allocator) or_return
	if len(parents) < n {
		return nil, .Out_Of_Memory
	}
	defer if err != nil {
		delete(parents, allocator)
		parents = nil
	}
	for i in 0 ..< n {
		parents[i] = NO_NODE
	}
	Frame :: struct {
		container, end: Node_Index,
	}
	stack_buf: [64]Frame = ---
	stack_len := 0
	stack_dyn: [dynamic]Frame
	stack_dyn.allocator = allocator
	defer delete(stack_dyn)
	for t, i in doc.nodes {
		idx := Node_Index(i)
		if len(stack_dyn) > 0 {
			for len(stack_dyn) > 0 && idx >= stack_dyn[len(stack_dyn) - 1].end {
				pop(&stack_dyn)
			}
			if len(stack_dyn) > 0 {
				parents[i] = stack_dyn[len(stack_dyn) - 1].container
			} else {
				stack_len = 0
			}
		} else {
			for stack_len > 0 && idx >= stack_buf[stack_len - 1].end {
				stack_len -= 1
			}
			if stack_len > 0 {
				parents[i] = stack_buf[stack_len - 1].container
			}
		}
		if t.kind >= .Array && t.n > 1 {
			fr := Frame{idx, idx + Node_Index(t.n)}
			if len(stack_dyn) > 0 {
				append(&stack_dyn, fr) or_return
			} else if stack_len < len(stack_buf) {
				stack_buf[stack_len] = fr
				stack_len += 1
			} else {
				reserve(&stack_dyn, len(stack_buf) * 2) or_return
				append(&stack_dyn, ..stack_buf[:]) or_return
				append(&stack_dyn, fr) or_return
			}
		}
	}
	return parents, nil
}

// Byte offset immediately past the closing delimiter (or last leaf) of node `at` in `doc`.
@(require_results)
node_end :: proc "contextless" (doc: ^Document, at: Node_Index) -> u64 {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return 0
	}
	t := doc.nodes[at]
	if t.kind < .Array {
		return t.lo + u64(t.n)
	}
	if doc.format != nil && doc.format.close_end != nil {
		if ce, cok := doc.format.close_end(doc, at); cok {
			return ce if ce >= t.lo else t.lo
		}
	}
	end := u64(len(doc.src))
	if at == ROOT && doc.root_close > t.lo && doc.root_close <= end {
		end = doc.root_close
	} else if end_idx := int(at) + int(t.n); end_idx > 0 && end_idx <= len(doc.nodes) {
		if last := doc.nodes[end_idx - 1]; last.kind < .Array {
			end = last.lo + u64(last.n)
		} else if end_idx < len(doc.nodes) {
			end = doc.nodes[end_idx].lo
		}
	}
	return end if end >= t.lo else t.lo
}

// Authored byte span `[lo, hi)` of node `at` in `doc.src` (including scalar delimiters/quotes or
// format-specific markup open/close tags). Returns `ok = false` when `doc == nil` or `at` is out of range.
@(require_results)
node_raw_span :: proc "contextless" (doc: ^Document, at: Node_Index) -> (lo, hi: u64, ok: bool) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return 0, 0, false
	}
	src := doc.src
	n_src := u64(len(src))
	if doc.format != nil && doc.format.raw_span != nil && (at != ROOT || doc.format.id == 0) {
		if rlo, rhi, rok := doc.format.raw_span(doc, at); rok {
			return rlo, rhi, true
		}
	}
	if at == ROOT {
		return 0, n_src, true
	}
	t := doc.nodes[at]
	if t.kind >= .Array {
		lo = t.lo
		hi = node_end(doc, at)
		if lo <= hi && hi <= n_src {
			return lo, hi, true
		}
		return 0, n_src, true
	}
	head, tail: u8
	if doc.format != nil && doc.format.bounds != nil {
		head, tail = doc.format.bounds(src, t)
	}
	lo = t.lo - u64(head) if t.lo >= u64(head) else 0
	hi = min(t.lo + u64(t.n) + u64(tail), n_src)
	return lo, hi, hi >= lo
}
